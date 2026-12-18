-- GC acotado solapado con la espera de present (2026-12-13
-- Celeste: cuadro 19,9-21,3 ms, trabajo ~14,5, present 5,1-6,0,
-- basura 1,06-1,30 MB/f, GC visible 25-47 ms en 8-11 f/5 s).
-- Tras present el periodo siguiente ya corre: cada ms de GC
-- retrasa la fase, y la holgura estimada era ~0,2 ms justo en
-- el régimen pesado, así que la deuda caía en el colector
-- automático dentro del trabajo. Aquí el GC corre tras dibujar
-- (flushBatch hecho) y antes de present, dentro de la espera
-- que present hará de todos modos, acotado a lo que falta al
-- vencimiento con guarda. Sin hueco real, presupuesto cero.
-- Presupuesto (puro, gc_solape_test.lua): restante al próximo
-- vencimiento de rejilla; espera sin probar o último present
-- >8,3 ms en un periodo = 0. Multiperiodo acotado [resto-153]:
-- fase ya pasada con espera probada (EMA >= 4) y restante <=
-- medio periodo extiende al vencimiento siguiente (si no, en
-- régimen de dos periodos la ventana era cero siempre); fase
-- 20 ms con restante 13,3 sigue dando cero. Techo 0,6 ms (1,2
-- con deuda o ventana ancha: restante >= 4,5 y EMA >= 4;
-- techos mayores gastaban 3-4 ms y empujaban la fase, log
-- 054940). budget = min(techo, (restante-0,8)*0,7, EMA*0,6);
-- <0,15 -> 0. La guarda de paso atómico (ver
-- ejecutarPresupuesto) exige que el peor paso reciente quepa.
-- La misma ventana paga el bombeo GPU (GpuUpload): main.lua
-- hace flush, bombeo con presupuestoPump() y GC después
-- recalculando el restante. El bombeo no hereda las guardas
-- del GC, comparte solo el hueco real.
-- POKEPORT_GC_SOLAPE=0 lo apaga; POKEPORT_GC_BUDGET_MS fuerza
-- presupuesto (bisect); POKEPORT_PUMP_SOLAPE=0 devuelve el
-- bombeo tras present. Sin reloj/GC degrada a no-op.
local GcSolape = {}

local TECHO_MS = 0.6
local TECHO_DEUDA_MS = 1.2
local GUARDA_MS = 0.8
local FRACCION_RESTANTE = 0.7
local FRACCION_PRESENT = 0.6
local MINIMO_MS = 0.15
local TROZO_KB = 2 -- paso del colector; se mira el reloj entre pasos
-- Ventana ancha: solo con restante y espera de present probados.
local ANCHA_RESTANTE_MS = 4.5
local ANCHA_PRESENT_MS = 4.0
local TECHO_ANCHO_MS = 1.2
local PUMP_TECHO_MS = 2.0 -- bombeo GPU por fotograma en solape
local PUMP_MINIMO_MS = 0.8 -- por debajo un trozo no merece el riesgo

local estado = {
  frames = 0,      -- fotogramas con gasto en solape
  msTotal = 0,
  msPeor = 0,      -- peor gasto total en un fotograma
  pasoPeorMs = 0,  -- peor paso atómico de la sesión (solo log)
  ultimoMs = 0,    -- gasto del último fotograma (para restar holgura)
  ciclos = 0,
  -- Paso adaptativo (dueño único, ver ejecutarPresupuesto):
  trozoKB = TROZO_KB, -- tamaño del próximo paso, según coste medido
  msPorKB = nil,       -- EMA del coste por KB del paso
  -- Ventana de log (la reinicia lineaLog, NO reset: reset tambien
  -- borra trozoKB/msPorKB/guardaMs, la adaptacion, y por eso el
  -- llamante no lo llamaba tras emitir: gasto/peor/ciclos eran de
  -- sesion en una linea de ventana y el peor nunca bajaba).
  vFrames = 0, vMsTotal = 0, vMsPeor = 0, vPasoPeorMs = 0,
  vCiclos = 0, vPasos = 0,
  vMotivosCero = {}, vErrores = 0,
  techoTrozoKB = 128,  -- techo vigente del trozo (baja tras
                       -- un paso atomico, ver ejecutarPresupuesto)
  pasosEnfriando = 0,  -- pasos que quedan con techo bajo
  vAtomicos = 0,       -- pasos >3 ms en la ventana de log
  guardaMs = 0,        -- guarda de admisión: peor paso reciente
                       -- acotado y con decaimiento (no el peor
                       -- de la sesión, que bloqueaba el solape
                       -- para siempre tras un pico de 5,4 ms)
  pasos = 0,
}

function GcSolape.reset()
  estado.frames, estado.msTotal, estado.msPeor = 0, 0, 0
  estado.pasoPeorMs, estado.ultimoMs, estado.ciclos = 0, 0, 0
  estado.trozoKB, estado.msPorKB = TROZO_KB, nil
  estado.guardaMs, estado.pasos = 0, 0
  estado.techoTrozoKB, estado.pasosEnfriando = 128, 0
  estado.vAtomicos = 0
  estado.vFrames, estado.vMsTotal, estado.vMsPeor = 0, 0, 0
  estado.vPasoPeorMs, estado.vCiclos, estado.vPasos = 0, 0, 0
  estado.vMotivosCero, estado.vErrores = {}, 0
  estado.errores, estado.ultimoError = 0, nil
end

function GcSolape.ultimoMs() return estado.ultimoMs end

function GcSolape.stats()
  return {
    frames = estado.frames, msTotal = estado.msTotal,
    msPeor = estado.msPeor, pasoPeorMs = estado.pasoPeorMs,
    ultimoMs = estado.ultimoMs, ciclos = estado.ciclos,
    trozoKB = estado.trozoKB, guardaMs = estado.guardaMs,
    techoTrozoKB = estado.techoTrozoKB,
    pasosEnfriando = estado.pasosEnfriando,
    pasos = estado.pasos,
  }
end

-- Ventana real compartida GC/bombeo en ms. opts: ahora,
-- ultimoPresentFin (segundos), periodoMs, presentEmaMs (nil si aún
-- no hay muestras), deuda (bool), presentUltimoMs, pasoPeorMs.
-- esPump: el bombeo no hereda las guardas del GC (peor paso
-- atómico ni present>8,3) ni su techo; comparte el hueco real.
-- Sin hueco real devuelve 0: sin rejilla, fase >= periodo (tarde:
-- no se envuelve al vencimiento siguiente), restante bajo la
-- guarda o espera de present sin probar (EMA ausente o ~0: el
-- suelo max(EMA*0,6, 0,6) anterior inventaba 0,6 ms).
local function ventanaRealMs(opts, esPump)
  local periodoMs = tonumber(opts.periodoMs)
  if not periodoMs or periodoMs <= 0 then periodoMs = 1000 / 60 end
  local ahora = tonumber(opts.ahora)
  local ultimoFin = tonumber(opts.ultimoPresentFin)
  if not ahora or not ultimoFin then return 0, "sin-reloj-o-present" end
  local faseMs = (ahora - ultimoFin) * 1000
  if faseMs < 0 then return 0, "fase-negativa" end
  local presentEmaMs = tonumber(opts.presentEmaMs)
  if not presentEmaMs or presentEmaMs <= 0 then return 0, "present-sin-probar" end
  -- [resto-153] Rejilla multiperiodo acotada (ver cabecera):
  -- periodos enteros ya perdidos, restante al vencimiento
  -- siguiente. Fuera de un periodo solo hay ventana con espera
  -- probada y restante <= medio periodo; un tirón de más de
  -- tres periodos no inventa ventana (la rejilla ya no describe
  -- nada tras una pausa así).
  local periodosPerdidos = math.floor(faseMs / periodoMs)
  if periodosPerdidos > 3 then return 0, "fase-perdida-mas-3-periodos" end
  local restanteMs = (periodosPerdidos + 1) * periodoMs - faseMs
  local multiperiodo = periodosPerdidos >= 1
  if multiperiodo and (presentEmaMs < ANCHA_PRESENT_MS
      or restanteMs > periodoMs * 0.5) then
    return 0, "multiperiodo-sin-espera-probada-o-restante-largo"
  end
  local techo
  if esPump then
    techo = math.huge -- lo acota presupuestoPump (techo/turnos)
  else
    -- GC cero tras un present largo (>8,3 ms: vblank perdido o
    -- cola GPU) en un periodo: el vencimiento siguiente está
    -- cerca y gastar aquí empuja la fase igual que tras
    -- present. En multiperiodo acotado esa espera larga es
    -- justo el hueco probado que se gasta (ver cabecera).
    -- [gc-122755] Present largo ya no anula el solape si la
    -- espera esta probada (EMA >= 4) y queda restante holgado
    -- (>= 2,5 ms): sesion 122755 present medio 7-10 ms y gasto
    -- GC solo 0,44 ms/f en el 36 % de fotogramas, con monton
    -- 320-430 MB y paso atomico de 90,4 ms pagado dentro del
    -- trabajo. El presupuesto sigue acotado por restante,
    -- guarda y EMA*0,6, asi que gastar 0,6-1,2 ms de una
    -- espera probada de >=4 ms no mueve el retorno de present.
    -- Sin espera probada o con restante justo, cero como antes.
    if not multiperiodo
        and (tonumber(opts.presentUltimoMs) or 0) > 8.3
        and not (presentEmaMs >= ANCHA_PRESENT_MS
          and restanteMs >= 2.5) then
      return 0, "present-largo-sin-espera-probada"
    end
    -- Guarda por peor paso atómico observado: un paso del
    -- colector no se puede acotar (peor 11,6 ms en el log
    -- 054940). Si no cabe antes del vencimiento con guarda, no
    -- se empieza; la deuda espera a más restante o a menús.
    local pasoPeor = tonumber(opts.pasoPeorMs) or 0
    if pasoPeor > 0 and restanteMs < pasoPeor + GUARDA_MS then
      return 0, "peor-paso-no-cabe"
    end
    techo = TECHO_MS
    if opts.deuda or (restanteMs >= ANCHA_RESTANTE_MS
        and presentEmaMs >= ANCHA_PRESENT_MS) then
      techo = math.max(TECHO_DEUDA_MS, TECHO_ANCHO_MS)
    end
  end
  local budget = math.min(techo,
    (restanteMs - GUARDA_MS) * FRACCION_RESTANTE,
    presentEmaMs * FRACCION_PRESENT)
  if budget < MINIMO_MS then return 0, "presupuesto-bajo-minimo" end
  return budget
end

-- Presupuesto GC en ms. Pura: sin reloj ni GC. forzadoMs (bisect
-- POKEPORT_GC_BUDGET_MS) manda sobre todo, como siempre.
function GcSolape.presupuesto(opts)
  opts = opts or {}
  local forzado = tonumber(opts.forzadoMs)
  if forzado then
    return math.max(0, forzado),
      forzado > 0 and nil or "forzado-cero"
  end
  return ventanaRealMs(opts, false)
end

-- Presupuesto del bombeo GPU en la misma ventana, ANTES del GC
-- (que recalcula el restante después). opts: los de presupuesto()
-- más hayPump (cola con trabajo) y turnoPump (este fotograma le
-- toca al bombeo cuando la ventana es estrecha: GC y bombeo se la
-- turnan en vez de que el bombeo no avance nunca). Con ventana
-- >= 1,33 ms el bombeo entra siempre con el 60 % y el GC se queda
-- el resto recalculado. Devuelve ms (0 = no bombear).
function GcSolape.presupuestoPump(opts)
  opts = opts or {}
  if not opts.hayPump then return 0, "sin-bombeo" end
  if tonumber(opts.forzadoMs) then
    return 0, "bisect-gc-manda"
  end
  local ventanaMs, motivoVentana = ventanaRealMs(opts, true)
  if ventanaMs < PUMP_MINIMO_MS then
    return 0, motivoVentana or "ventana-bajo-minimo-bombeo"
  end
  if ventanaMs >= PUMP_MINIMO_MS / 0.6 then
    return math.min(PUMP_TECHO_MS, ventanaMs * 0.6)
  end
  if opts.turnoPump then
    return math.min(PUMP_TECHO_MS, ventanaMs * 0.8)
  end
  return 0, "turno-de-gc"
end

-- Paso GC adaptativo, dueño único: lo usan el solape (aquí) y
-- el GC tras present (FramePacing.gcStep). Antes cada uno tenía
-- su bucle con trozo fijo (2 KB solape / 4 KB tras present) y
-- sin medir el paso: el coste atómico real (peor 3,2-7,0 ms en
-- la sesión 10:56) no lo acota el presupuesto, lo acota no
-- empezar un paso que no cabe. Aquí: trozo según coste medido
-- por KB (crece si el paso sale casi gratis, se parte si
-- duele), predicción del próximo paso y parada antes de
-- empezarlo si no cabe en lo que queda de presupuesto (salvo
-- el primer paso, con trozo mínimo: no pagar nunca deja la
-- deuda al colector automático dentro del trabajo, peor).
-- La guarda de admisión del solape usa el peor paso reciente
-- acotado y decayendo con pasos baratos, no el peor de la
-- sesión: con guarda monotónica de 5,42 ms el solape exigía
-- restante >= 6,22 ms y casi nunca entraba en régimen. Pero el
-- techo de 3 ms dejaba la guarda por debajo del paso atómico
-- real (9-12 ms en casi todas las ventanas de la sesión
-- 20261218_141922): tras un atómico, el solape volvía a
-- entrar con restante de 3,8 ms y el siguiente atómico
-- empujaba present un vblank entero. Techo 6 ms: tras un
-- atómico solo entra con restante >= 6,8 ms (ventana ancha o
-- dos periodos) y el decaimiento por paso barato lo reabre
-- en pocos fotogramas; en ventana estrecha la deuda espera,
-- que es justo para lo que la guarda existe.
local GUARDA_MAX_MS = 6.0 -- techo de la guarda de admisión
local ATOMICO_MS = 3.0 -- paso atómico: fuera de la EMA y enfriando
function GcSolape.ejecutarPresupuesto(budgetMs, gc, clock)
  if not budgetMs or budgetMs <= 0 then return 0, false, 0 end
  local inicio = clock()
  local limite = inicio + budgetMs / 1000
  local terminado, pasos = false, 0
  while true do
    local restanteMs = (limite - clock()) * 1000
    local prediccionMs = estado.msPorKB
      and estado.msPorKB * estado.trozoKB or 0.1
    if pasos > 0 and (restanteMs <= 0
        or prediccionMs > restanteMs + 0.1) then
      break
    end
    local trozo = math.min(estado.trozoKB,
      estado.techoTrozoKB)
    if pasos == 0 and prediccionMs > budgetMs then trozo = 1 end
    if pasos == 0 and estado.guardaMs > 1.5 and trozo > 8 then
      trozo = 8 -- paso reciente caro: no empezar grande
    end
    local pasoInicio = clock()
    local ok, fin = pcall(gc, "step", trozo)
    local pasoMs = (clock() - pasoInicio) * 1000
    pasos = pasos + 1
    estado.pasos = estado.pasos + 1
    estado.vPasos = estado.vPasos + 1
    if pasoMs > estado.pasoPeorMs then estado.pasoPeorMs = pasoMs end
    if pasoMs > estado.vPasoPeorMs then
      estado.vPasoPeorMs = pasoMs
    end
    estado.guardaMs = math.max(estado.guardaMs * 0.99,
      math.min(pasoMs, GUARDA_MAX_MS))
    -- [gc-122755] Un paso atomico (>3 ms, peor 90,4 ms en la
    -- sesion) no cuesta por KB: meterlo en la EMA de coste/KB
    -- dejaba la prediccion en decenas de ms y bloqueaba los
    -- pasos siguientes, justo cuando mas deuda hay. Fuera de
    -- la EMA, trozo a 1 y guarda acotada como siempre; la
    -- prediccion vuelve a mandar con el coste normal medido.
    if pasoMs > ATOMICO_MS then
      -- [picos-gc] Paso atomico: antes el trozo volvia a
      -- 128 KB en ~7 pasos baratos dentro del mismo
      -- fotograma y el siguiente tramo atomico se pagaba
      -- con trozo grande otra vez (peor paso alto con gasto
      -- medio ya ~0,82 ms/f). Ahora techo de 8 KB durante
      -- 240 pasos: el trabajo se reparte entre fotogramas
      -- en vez de concentrarse tras cada pico.
      estado.trozoKB = 1
      estado.techoTrozoKB = 8
      estado.pasosEnfriando = 240
      estado.vAtomicos = estado.vAtomicos + 1
    else
      local porKB = pasoMs / trozo
      estado.msPorKB = estado.msPorKB
        and estado.msPorKB + (porKB - estado.msPorKB) * 0.3 or porKB
      -- Techo de trozo 32 KB en regimen (128 dejaba pasos
      -- no atomicos de ese tamano enteros dentro de un
      -- presupuesto de 0,6-1,2 ms: la prediccion por EMA
      -- llega tarde cuando el coste/KB sube de golpe con
      -- monton ~245 MB). 32 KB sigue evitando el coste
      -- pcall+reloj por paso que motivo subir de 32 a 128
      -- en su dia solo si el paso sale casi gratis; con
      -- enfriamiento tras atomico el techo es 8 KB.
      if estado.pasosEnfriando > 0 then
        estado.pasosEnfriando = estado.pasosEnfriando - 1
        if estado.pasosEnfriando == 0 then
          estado.techoTrozoKB = 32
        end
      elseif estado.techoTrozoKB > 32 then
        estado.techoTrozoKB = 32
      end
      if pasoMs < 0.04
          and estado.trozoKB < estado.techoTrozoKB then
        estado.trozoKB = math.min(estado.techoTrozoKB,
          estado.trozoKB * 2)
      elseif pasoMs > 0.35 and estado.trozoKB > 1 then
        estado.trozoKB = math.max(1, math.floor(estado.trozoKB / 2))
      end
    end
    if not ok then
      -- [auditoria-vrequire] Error del colector contado y
      -- nombrado en la linea, no tragado en silencio.
      estado.errores = (estado.errores or 0) + 1
      estado.vErrores = estado.vErrores + 1
      estado.ultimoError = tostring(fin):gsub("%s+", "_")
        :sub(1, 120)
      break
    end
    if fin then terminado = true break end
    if clock() >= limite - 0.00001 then break end -- épsilon float
  end
  return (clock() - inicio) * 1000, terminado, pasos
end

-- Ejecuta el GC acotado en solape. opts: los de presupuesto() más
-- gc/clock inyectables y activo (false = apagado por entorno).
-- Devuelve ms gastados, cicloTerminado.
function GcSolape.ejecutar(opts)
  opts = opts or {}
  estado.ultimoMs = 0
  if opts.activo == false then
    estado.vMotivosCero.apagado =
      (estado.vMotivosCero.apagado or 0) + 1
    return 0, false, "apagado"
  end
  local gc = opts.gc or collectgarbage
  if type(gc) ~= "function" then
    estado.vMotivosCero["sin-gc"] =
      (estado.vMotivosCero["sin-gc"] or 0) + 1
    return 0, false, "sin-gc"
  end
  local clock = opts.clock
  if not clock then
    if love and love.timer and love.timer.getTime then
      clock = love.timer.getTime
    else
      clock = os.clock
    end
  end
  if opts.pasoPeorMs == nil then
    opts.pasoPeorMs = estado.guardaMs
  end
  local budgetMs, motivoCero = GcSolape.presupuesto(opts)
  if budgetMs <= 0 then
    local clave = motivoCero or "presupuesto-cero"
    estado.vMotivosCero[clave] =
      (estado.vMotivosCero[clave] or 0) + 1
    return 0, false, clave
  end
  local gastadoMs, terminado =
    GcSolape.ejecutarPresupuesto(budgetMs, gc, clock)
  if terminado then
    estado.ciclos = estado.ciclos + 1
    estado.vCiclos = estado.vCiclos + 1
  end
  estado.frames = estado.frames + 1
  estado.vFrames = estado.vFrames + 1
  estado.msTotal = estado.msTotal + gastadoMs
  estado.vMsTotal = estado.vMsTotal + gastadoMs
  estado.ultimoMs = gastadoMs
  if gastadoMs > estado.msPeor then estado.msPeor = gastadoMs end
  if gastadoMs > estado.vMsPeor then estado.vMsPeor = gastadoMs end
  return gastadoMs, terminado
end

--- Línea de log en español (ritmo.log): gasto de LA VENTANA desde
--- la linea anterior (contadores v*, reiniciados aqui, sin tocar
--- la adaptacion trozoKB/msPorKB/guardaMs) y totales de sesion
--- etiquetados. Antes gasto=msTotalSesion/fotogramasVentana
--- crecia sin techo y peor/ciclos nunca bajaban.
function GcSolape.lineaLog(fotogramas)
  local f = math.max(1, tonumber(fotogramas) or 1)
  local claves = {}
  for k in pairs(estado.vMotivosCero) do
    claves[#claves + 1] = k
  end
  table.sort(claves)
  for i = 1, #claves do
    claves[i] = claves[i] .. "="
      .. estado.vMotivosCero[claves[i]]
  end
  local motivosCero = #claves > 0
    and table.concat(claves, ",") or "-" 
  local linea = string.format(
    "[gc-solape] gastoVentana=%.3f ms/f"
    .. " fotogramasConPresupuestoVentana=%d"
    .. " peorFotogramaVentana=%.2f ms peorPasoVentana=%.2f ms"
    .. " ciclosVentana=%d pasosVentana=%d"
    .. " trozoKB=%d techoTrozoKB=%d atomicosVentana=%d"
    .. " guardaMs=%.2f"
    .. " gastoSesionMs=%.1f peorPasoSesion=%.2f ms ciclosSesion=%d"
    .. " motivosCeroVentana=[%s] erroresVentana=%d"
    .. " erroresSesion=%d%s",
    estado.vMsTotal / f, estado.vFrames, estado.vMsPeor,
    estado.vPasoPeorMs, estado.vCiclos, estado.vPasos,
    estado.trozoKB, estado.techoTrozoKB, estado.vAtomicos,
    estado.guardaMs,
    estado.msTotal, estado.pasoPeorMs, estado.ciclos,
    motivosCero, estado.vErrores, estado.errores or 0,
    estado.ultimoError
      and (" ultimoError=" .. estado.ultimoError) or "")
  estado.vFrames, estado.vMsTotal, estado.vMsPeor = 0, 0, 0
  estado.vPasoPeorMs, estado.vCiclos, estado.vPasos = 0, 0, 0
  estado.vMotivosCero, estado.vErrores = {}, 0
  estado.vAtomicos = 0
  return linea
end

return GcSolape
