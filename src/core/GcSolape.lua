-- GC acotado solapado con la espera de present (sesión 2026-12-13
-- 01:56, Celeste tras PR #131: cuadro 19,9-21,3 ms, trabajo medio
-- ~14,5 ms, present 5,1-6,0 ms de media y >4 ms en ~72 % de los
-- fotogramas, gcMotor tras present 0,2-1,0 ms, basura 1,06-1,30
-- MB/fotograma, recogidas mayores de 30-51 MB y GC visible de
-- 25-47 ms en 8-11 fotogramas por ventana de 5 s).
--
-- El problema no era dormir (modo panel, sleep 0, gated=true): era
-- DÓNDE corría el GC acotado. Tras present() el periodo siguiente
-- ya corre, así que cada milisegundo de GC retrasa update+dibujo y
-- la fase de present; y como la holgura estimada (periodo - trabajo
-- EMA - 2 ms) en Celeste es ~0,2 ms, el presupuesto salía casi cero
-- justo en el régimen pesado: la deuda la pagaba el colector
-- automático dentro del trabajo, a trompicones.
--
-- Aquí el GC corre DESPUÉS de dibujar y ANTES de present(): los
-- dibujos ya están enviados a la GPU (main.lua hace flushBatch
-- antes) y present() va a esperar de todos modos (vblank o cola
-- GPU, 5,35 ms de media en el log). Ese tiempo de espera es tiempo
-- muerto de CPU: gastarlo en GC no retrasa el retorno de present()
-- mientras el presupuesto quepa en lo que falta hasta el
-- vencimiento con guarda. Si el fotograma ya llegó tarde (fase >
-- periodo), el vencimiento que manda es el siguiente: el cuadro ya
-- es de dos periodos y el GC cabe igual sin empeorarlo.
--
-- Presupuesto (función pura, probada en gc_solape_test.lua):
--   restante = tiempo hasta el próximo vencimiento (rejilla desde
--              el retorno del present anterior; si ya pasó, el
--              siguiente, nunca negativo)
--   techo    = 1,2 ms (2,0 ms con deuda de montón)
--   budget   = min(techo, (restante - guarda 0,8 ms) * 0,7,
--                  max(esperaPresentEMA * 0,6, 0,6 ms))
--   si budget < 0,15 ms -> 0 (un paso atómico suelto no merece el
--   riesgo de empujar present tras el vblank)
-- La guarda + el factor 0,7 absorben que present() vuelva algo
-- después del vblank (la rejilla real va unos ms por detrás del
-- retorno medido) y el sobrepaso de un paso del colector.
--
-- Sin reloj/GC inyectados degrada a no-op: carga bajo luajit pelado
-- y en tests. POKEPORT_GC_SOLAPE=0 lo apaga (vuelve el GC tras
-- present de siempre); POKEPORT_GC_BUDGET_MS sigue forzando
-- presupuesto explícito para bisect en campo, también aquí.
--
-- Ventana compartida (frente present/slack, bases mod 295c5e10 /
-- fork 1446d3f2): la misma espera de present paga también el bombeo
-- de subidas GPU (GpuUpload), que antes corría EN SERIE tras
-- present empujando la fase siguiente 1:1 en modo panel (y en
-- Celeste pesado su holgura era ~0: la cola ni avanzaba). Orden en
-- main.lua: flush, bombeo con presupuestoPump(), y el GC después
-- recalculando el restante con el reloj ya avanzado, así el total
-- sigue acotado por la ventana sin repartos a ciegas. Y el techo
-- deja de ser fijo: con fase temprana y present esperando de
-- verdad (restante >= 4,5 ms y EMA >= 4 ms) la ventana ancha
-- permite hasta 4 ms de GC sin acercarse al vencimiento (envío a
-- >= ~2,8 ms del vblank); en el régimen pesado de Celeste
-- (restante ~2,2 ms) manda el restante como antes y nada cambia.
-- POKEPORT_PUMP_SOLAPE=0 devuelve el bombeo tras present.

local GcSolape = {}

local TECHO_MS = 1.2
local TECHO_DEUDA_MS = 2.0
local GUARDA_MS = 0.8
local FRACCION_RESTANTE = 0.7
local FRACCION_PRESENT = 0.6
local MINIMO_MS = 0.15
local TROZO_KB = 2 -- paso del colector; se mira el reloj entre pasos
-- Ventana ancha: solo con restante y espera de present probados.
local ANCHA_RESTANTE_MS = 4.5
local ANCHA_PRESENT_MS = 4.0
local TECHO_ANCHO_MS = 4.0
local PUMP_TECHO_MS = 2.0 -- bombeo GPU por fotograma en solape
local PUMP_MINIMO_MS = 0.8 -- por debajo un trozo no merece el riesgo

local estado = {
  frames = 0,      -- fotogramas con gasto en solape
  msTotal = 0,
  msPeor = 0,      -- peor gasto total en un fotograma
  pasoPeorMs = 0,  -- peor paso atómico suelto (lo no acotable)
  ultimoMs = 0,    -- gasto del último fotograma (para restar holgura)
  ciclos = 0,
}

function GcSolape.reset()
  estado.frames, estado.msTotal, estado.msPeor = 0, 0, 0
  estado.pasoPeorMs, estado.ultimoMs, estado.ciclos = 0, 0, 0
end

function GcSolape.ultimoMs() return estado.ultimoMs end

function GcSolape.stats()
  return {
    frames = estado.frames, msTotal = estado.msTotal,
    msPeor = estado.msPeor, pasoPeorMs = estado.pasoPeorMs,
    ultimoMs = estado.ultimoMs, ciclos = estado.ciclos,
  }
end

-- Presupuesto en ms. opts: ahora, ultimoPresentFin (segundos),
-- periodoMs, presentEmaMs (nil si aún no hay muestras), deuda
-- (bool), forzadoMs (nil o número). Pura: sin reloj ni GC.
function GcSolape.presupuesto(opts)
  opts = opts or {}
  local forzado = tonumber(opts.forzadoMs)
  if forzado then return math.max(0, forzado) end
  local periodoMs = tonumber(opts.periodoMs)
  if not periodoMs or periodoMs <= 0 then periodoMs = 1000 / 60 end
  local ahora = tonumber(opts.ahora)
  local ultimoFin = tonumber(opts.ultimoPresentFin)
  if not ahora or not ultimoFin then return 0 end
  local faseMs = (ahora - ultimoFin) * 1000
  if faseMs < 0 or faseMs > 250 then return 0 end -- pausa/carga
  -- Tiempo hasta el próximo vencimiento de la rejilla. Si la fase ya
  -- pasó uno (o varios), manda el siguiente: ese fotograma ya paga
  -- dos periodos y el GC no lo empeora si acaba antes del próximo.
  local restanteMs = periodoMs - (faseMs % periodoMs)
  local techo = opts.deuda and TECHO_DEUDA_MS or TECHO_MS
  -- [basura-0233] Guarda por peor paso atómico observado: un paso
  -- del colector no se puede acotar (fase atómica; peor 5,14 ms en
  -- el log 015658). Si el peor paso conocido no cabe antes del
  -- vencimiento con guarda, no se empieza: la deuda espera a un
  -- fotograma con más restante o a menús, nunca empuja present
  -- tras el vblank ni congela el cuadro en curso. Manda sobre la
  -- ventana ancha de present: sin hueco para el peor paso, cero.
  local pasoPeor = tonumber(opts.pasoPeorMs) or 0
  if pasoPeor > 0 and restanteMs < pasoPeor + GUARDA_MS then
    return 0
  end
  local presentEmaPrevia = tonumber(opts.presentEmaMs)
  if restanteMs >= ANCHA_RESTANTE_MS and presentEmaPrevia
      and presentEmaPrevia >= ANCHA_PRESENT_MS then
    -- Fase temprana + present esperando: gastar más aquí es gratis
    -- (el envío sigue lejos del vencimiento) y paga deuda que si no
    -- cobra el colector automático dentro del trabajo pesado.
    techo = math.min(TECHO_ANCHO_MS,
      math.max(techo, restanteMs * 0.45))
  end
  local porRestante = (restanteMs - GUARDA_MS) * FRACCION_RESTANTE
  local presentEmaMs = tonumber(opts.presentEmaMs)
  local porPresent = presentEmaMs
    and math.max(presentEmaMs * FRACCION_PRESENT, 0.6) or techo
  local budget = math.min(techo, porRestante, porPresent)
  if budget < MINIMO_MS then return 0 end
  return budget
end

-- Presupuesto del bombeo GPU en la misma ventana, ANTES del GC
-- (que recalcula el restante después). opts: los de presupuesto()
-- más hayPump (cola con trabajo) y turnoPump (este fotograma le
-- toca al bombeo cuando la ventana es estrecha: en Celeste pesado
-- la ventana es ~1 ms y GC y bombeo se la turnan en vez de que el
-- bombeo no avance nunca o el GC no pague deuda nunca). Con
-- ventana >= 1,33 ms el bombeo entra siempre con el 60 % y el GC
-- se queda el resto recalculado. Devuelve ms (0 = no bombear).
function GcSolape.presupuestoPump(opts)
  opts = opts or {}
  if not opts.hayPump then return 0 end
  if tonumber(opts.forzadoMs) then return 0 end -- bisect GC manda
  local ventanaMs = GcSolape.presupuesto(opts)
  if ventanaMs < PUMP_MINIMO_MS then return 0 end
  if ventanaMs >= PUMP_MINIMO_MS / 0.6 then
    return math.min(PUMP_TECHO_MS, ventanaMs * 0.6)
  end
  if opts.turnoPump then
    return math.min(PUMP_TECHO_MS, ventanaMs * 0.8)
  end
  return 0
end

-- Ejecuta el GC acotado en solape. opts: los de presupuesto() más
-- gc/clock inyectables y activo (false = apagado por entorno).
-- Devuelve ms gastados, cicloTerminado.
function GcSolape.ejecutar(opts)
  opts = opts or {}
  estado.ultimoMs = 0
  if opts.activo == false then return 0, false end
  local gc = opts.gc or collectgarbage
  if type(gc) ~= "function" then return 0, false end
  local clock = opts.clock
  if not clock then
    if love and love.timer and love.timer.getTime then
      clock = love.timer.getTime
    else
      clock = os.clock
    end
  end
  if opts.pasoPeorMs == nil then
    opts.pasoPeorMs = estado.pasoPeorMs
  end
  local budgetMs = GcSolape.presupuesto(opts)
  if budgetMs <= 0 then return 0, false end
  local inicio = clock()
  local limite = inicio + budgetMs / 1000
  local terminado = false
  local trozo = (estado.pasoPeorMs > 1) and 1 or TROZO_KB
  while true do
    local pasoInicio = clock()
    local ok, fin = pcall(gc, "step", trozo)
    local pasoMs = (clock() - pasoInicio) * 1000
    if pasoMs > estado.pasoPeorMs then estado.pasoPeorMs = pasoMs end
    if not ok then break end
    if fin then
      terminado = true
      estado.ciclos = estado.ciclos + 1
      break
    end
    if clock() >= limite - 0.00001 then break end -- épsilon float
  end
  local gastadoMs = (clock() - inicio) * 1000
  estado.frames = estado.frames + 1
  estado.msTotal = estado.msTotal + gastadoMs
  estado.ultimoMs = gastadoMs
  if gastadoMs > estado.msPeor then estado.msPeor = gastadoMs end
  return gastadoMs, terminado
end

--- Línea de log en español (ritmo.log): gasto medio y peor paso.
function GcSolape.lineaLog(fotogramas)
  local f = math.max(1, tonumber(fotogramas) or 1)
  return string.format(
    "[gc-solape] gasto=%.3f ms/f fotogramasConGasto=%d"
    .. " peorFotograma=%.2f ms peorPaso=%.2f ms ciclos=%d",
    estado.msTotal / f, estado.frames, estado.msPeor,
    estado.pasoPeorMs, estado.ciclos)
end

return GcSolape
