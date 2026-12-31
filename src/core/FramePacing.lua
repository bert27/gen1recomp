-- Frame pacing + bounded incremental GC, owned by the engine loop.
--
-- Why this exists (measured 2026-12-12, route 24 / Cerulean, 60 Hz panel):
-- frame work was 15-17 ms (render 13-16.7 + update 2-6.4) yet the median
-- frame still missed vblank (p50 16.9-17.1 ms, a third of frames at
-- 33-50 ms, ~8-10 ms/frame of present wait with no GC in it).  Two loop
-- behaviours stacked on top of driver vsync and pushed work that nearly
-- fits a refresh period over the edge:
--   1. love.run slept an unconditional 1 ms after every hardware-paced
--      present, so the next frame started 1 ms into its budget.
--   2. When the numeric cap was not trusted as hardware-paced (probe not
--      finished, or cap below panel Hz), the software limiter slept to a
--      deadline carried from loop start -- a phase unrelated to vblank --
--      so present() then waited out most of another period.  The probe
--      also graded cadence while that same sleep was running, so it could
--      fail closed on jitter the limiter itself created.
-- And GC: ~1.4-1.7 MB of garbage per frame against a ~170 MB heap, with
-- the only engine stepping being collectgarbage("step", 1) every 4th
-- frame (Game.lua).  The automatic collector batched the debt into
-- 30-36 MB collections landing inside work.
--
-- Rules here, in order:
--   * Panel-paced (vsync on, probe gated or still probing, cap at or
--     above panel Hz, or DISPLAY): no software sleep at all.  present()
--     is the pacer; starting work immediately after it returns is what
--     keeps the next frame inside the period.  Probing counts as panel
--     so calibration observes the bare swapchain (probe isolation also
--     for numeric caps, not only DISPLAY).
--   * Software-paced (vsync off, probe ungated, or cap below panel Hz):
--     sleep only until the next present is due, anchored to the moment
--     the last present returned -- never to a carried phase.  The target
--     start is presentEnd + budget - expectedWork, so work ends just
--     before the due present instead of just after a vblank.
--   * GC runs in bounded slices after present, sized from measured
--     slack (period - work EMA) and heap growth, in small steps checked
--     against a clock.  It replaces debt-batching; it never runs an
--     unbounded collect in the frame path.
-- Fallback: POKEPORT_FRAME_PACING=0 restores the legacy loop behaviour
-- (plan() reports "legacy" and gcStep() does nothing).  Every input is
-- optional; missing timer/clock/collectgarbage degrades to no-op, so the
-- module loads under plain luajit and the headless test stub.
-- Log lines are Spanish (user-facing diagnostics convention); code and
-- comments stay English like the rest of src/core.

local FramePacing = {}

-- GC en solape con la espera de present (ver GcSolape.lua): el GC
-- acotado corre tras dibujar y antes de present(), dentro de la
-- espera que present() va a hacer de todos modos, en vez de tras
-- present() empujando la fase del fotograma siguiente.
local GcSolape = require("src.core.GcSolape")
-- GpuTimers perezoso: en copias parciales de tests puede no
-- estar; sin él, la línea [gpu] simplemente no sale.
local gpuTimersMod = nil
local function gpuTimers()
  if gpuTimersMod == nil then
    local ok, mod = pcall(require, "src.core.GpuTimers")
    gpuTimersMod = (ok and mod) or false
  end
  return gpuTimersMod or nil
end

local GUARD = 0.0005 -- submit present slightly before it is due
-- Techos 2026-12-13 (log 054940): 0,6 normal / 1,2 con deuda o
-- ventana ancha, igual en solape y tras present. Antes 1,2/2,5
-- (y 4,0 ancha en solape) gastaban 3-4 ms en los fotogramas que
-- entraban y empujaban la fase (fasePresent 14,7-15,4).
local GC_MAX_MS = 0.6
local GC_DEBT_MS = 1.2 -- techo con deuda, siempre dentro del hueco real
local GC_DEBT_MB = 24 -- crecimiento del montón desde el último ciclo = deuda
-- El GC tras present() NO corre en tiempo muerto: en modo panel el
-- periodo siguiente ya empezó y en modo software descuenta del sleep.
-- Solo puede gastar una fracción del hueco real (periodo - trabajo, o
-- el sleep software); el resto es margen para el error de la EMA y el
-- sobrepaso de un paso atómico del colector. Sin hueco, cero GC: un
-- suelo mínimo o duplicar tras perder vblank (comportamiento anterior)
-- retrasa el fotograma siguiente justo cuando ya va tarde y compite
-- con el goteo presupuestado del mod (sesión 2026-12-12 15:37: trabajo
-- 22-27 ms > periodo 16,7 ms, hueco cero, y aun así entraba GC).
-- Panel empírico (sesión 2026-12-12 23:09): la sonda de cadencia
-- puede decir gated=false muestreando con trabajo pesado aunque el
-- panel frene de verdad (present esperaba 6-7 ms de media, >4 ms en
-- 198/300 fotogramas). El sleep software que seguía apuntaba a
-- acabar el trabajo 0,5 ms antes del vblank debido con una EMA que
-- no ve la varianza (σ≈4 ms en esa sesión): ~35 % de fotogramas
-- perdían el vblank y el cuadro se quedaba en ~22,5 ms aunque el
-- trabajo bajara a 11,7 ms, frente a ~19,8 ms en modo panel. Si
-- present() espera de verdad, el panel manda y dormir solo añade
-- fase: con cap al nivel del panel y vsync pedido, una espera media
-- de present sostenida manda sobre el veredicto de la sonda. Se
-- autocorrige: si present deja de esperar (vsync realmente sin
-- freno), la EMA cae bajo el umbral en ~25 fotogramas y vuelve el
-- sleep software que respeta el cap.
local PRESENT_ESPERA_MIN_MS = 2.0 -- espera media que prueba freno
local PRESENT_MUESTRAS_MIN = 30 -- fotogramas antes de fiarse
local GC_SLACK_FRACTION = 0.5
local GC_DEBT_FRACTION = 0.8
local LOG_EVERY_FRAMES = 300 -- resumen [ritmo] periódico, no por fotograma

local state = {
  workEma = nil, -- seconds of update+draw, EMA
  lastMode = nil,
  tuned = false,
  heapAtCycleEndKB = nil,
  frames = 0,
  gcMsTotal = 0,
  gcMsWorst = 0,
  gcCycles = 0,
  sleeps = 0,
  sleepMsTotal = 0,
  lastCap = nil,
  lastHz = nil,
  lastPresentEnd = nil,
  intervalEma = nil,
  logStarted = false,
  logBuffer = nil, -- últimas líneas de ritmo.log en memoria (ver logLine)
  lastModeKey = nil, -- modo+cap+panel+origen ya logueados
  presentEmaMs = nil, -- espera media de present() medida en el bucle
  presentSamples = 0,
  presentUltimoMs = nil, -- última espera de present (GC, ver gcStep)
  gcSolapeEsteFrame = false, -- ya hubo GC en solape: gcStep no repite
  ultimoPresentFin = nil, -- retorno del present anterior (rejilla)
  workDevEmaMs = nil, -- desviación media del trabajo (varianza plan)
  solapeSinDescontarMs = 0, -- GC+bombeo en solape dentro de noteWork
  pumpSolapeUltimoMs = 0, -- bombeo GPU en solape del último frame
  pumpSolapeEsteFrame = false,
  pumpTrasEsteFrameMs = 0, -- bombeo en serie tras present (ver slack)
  contadorPump = 0, -- turnos GC/bombeo en ventana estrecha
}

-- El entorno no cambia dentro del proceso: cada variable se lee una
-- vez y se cachea (antes plan()+gcStep() hacían 3 os.getenv por
-- fotograma). reset() limpia la caché para los tests que fijan el
-- entorno antes de cargar; en juego el valor es el del arranque,
-- igual que con la lectura por fotograma de un entorno inmutable.
local envCache = {}
local frameCapMod = nil -- src.core.FrameCap cacheado (ver capOrigenDe)
local function envFlag(name)
  local cached = envCache[name]
  if cached ~= nil then return cached or nil end
  local ok, value = pcall(os.getenv, name)
  if not ok then value = nil end
  envCache[name] = value or false
  return value
end

-- [resto-1294] Reparto del "resto" del cuadro (sesión 2026-12-12
-- 17:01, cuadro 21,65 ms = render 7,45 + update 1,25 + resto 12,94;
-- el mod ya parte el resto en overlay 0,21 + hueco motor 12,48, pero
-- desde un mod no se puede partir el hueco motor: dentro van el dibujo
-- 2D del motor, la espera antes de present, present/vsync/espera de
-- GPU, el GC tras present, el sleep de ritmo, los eventos y el update
-- previo a TERRARIUM). Aquí, en el motor, sí se puede: marcas en los
-- wrappers que ya existen en main.lua (update/draw/present/
-- waitBeforePresent) y dentro de plan()/gcStep(), SIN tocar love.run
-- (tocarlo sería una shell nueva, ver love_run_shell_matrix.lua).
-- Coste: unas pocas lecturas de reloj y sumas escalares por fotograma,
-- sin asignar tablas; una línea [resto] cada 300 fotogramas al log ya
-- existente logs/ritmo.log. Fallback: POKEPORT_RESTO_LOG=0 lo apaga
-- entero (las marcas vuelven sin hacer nada).
local restoHabilitado = nil -- nil = aún no leído del entorno
local ventanaSeq = 0 -- id de ventana [resto], crece por ventana
local contextoRestoFn = nil -- main.lua: pantalla/mapa, 1 vez/ventana
local function restoActivo()
  if restoHabilitado == nil then
    restoHabilitado = envFlag("POKEPORT_RESTO_LOG") ~= "0"
  end
  return restoHabilitado
end

-- Presupuesto del fotograma en segundos: manda el mayor de cap
-- y panel. Con cap120 en panel60 el fotograma dura 16,7 ms, no
-- 8,3; con cap30 en panel60 dura 33,3. Antes cada sitio lo
-- calculaba a su manera (restoNotePlan y plan() usaban 1/cap a
-- secas): en cap>panel todo fotograma normal salía "vblank
-- perdido" y el clasificador contaba ruido, no pérdidas.
local function presupuestoSegundos(cap, hz)
  cap, hz = tonumber(cap), tonumber(hz)
  local presupuesto = 0
  if cap and cap > 0 then presupuesto = math.max(presupuesto, 1 / cap) end
  if hz and hz > 0 then presupuesto = math.max(presupuesto, 1 / hz) end
  if presupuesto <= 0 then presupuesto = 1 / 60 end
  return presupuesto
end
FramePacing.presupuestoSegundos = presupuestoSegundos

-- Clasificador único de vblanks perdidos contra el presupuesto
-- que manda. Intervalo > 1,4 presupuestos = al menos un vblank
-- perdido; cuántos, por redondeo a múltiplos del presupuesto
-- menos el fotograma debido. Causa, sin inventar precisión:
-- fase (present anterior -> llamada a present) dentro del
-- presupuesto = se llegó a tiempo y present/GPU/compositor
-- perdió el refresco; fase fuera con update+dibujo por encima
-- del presupuesto = trabajo; fase fuera con trabajo dentro =
-- espera antes del trabajo (sleep/eventos/GC/tras present).
-- La GPU muestreada y diferida no atribuye fotogramas sueltos:
-- solo entra en la lectura agregada de la ventana.
function FramePacing.classifyLostVblank(intervalMs, phaseMs,
    budgetMs, workMs)
  intervalMs, phaseMs = tonumber(intervalMs), tonumber(phaseMs)
  budgetMs, workMs = tonumber(budgetMs), tonumber(workMs)
  if not intervalMs or not budgetMs or budgetMs <= 0 then
    return nil, 0
  end
  if intervalMs <= budgetMs * 1.4 then return nil, 0 end
  local vblanks = math.max(1,
    math.floor(intervalMs / budgetMs + 0.5) - 1)
  if phaseMs and phaseMs <= budgetMs then
    return "present", vblanks
  end
  if workMs and workMs > budgetMs then
    return "work", vblanks
  end
  return "wait", vblanks
end

-- Nombre histórico para llamantes/tests existentes: present es
-- llegar a tiempo; trabajo y espera son llegar tarde.
function FramePacing.clasificaVblank(intervaloMs, faseMs, presupuestoMs)
  local cause, vblanks = FramePacing.classifyLostVblank(
    intervaloMs, faseMs, presupuestoMs, nil)
  if cause == "present" then return "aTiempo", vblanks end
  if cause then return "tarde", vblanks end
  return nil, 0
end

local function restoNuevo()
  ventanaSeq = ventanaSeq + 1
  return {
    ventanaId = ventanaSeq,
    -- Cadena del fotograma en curso / anterior (segundos de reloj).
    activo = false,
    ultimoUpdateInicio = nil,
    ultimoPresentFin = nil,
    baseTrasPresent = nil, -- fin de present/plan/GC: desde ahí duerme
    sleepPrevisto = nil, -- segundos que plan() mandó dormir (nil: legacy/off)
    planAhora = nil, -- reloj al decidir plan(): el GC descuenta de ahí
    sleepTrasGc = nil, -- sleep que queda tras el GC (lo que duerme de verdad)
    presupuesto = nil, -- segundos por fotograma según cap/panel
    modo = nil, cap = nil, hz = nil, vsync = nil, gated = nil,
    capOrigen = nil, -- de dónde sale el cap (opción/defecto/techo/bucle)
    updateFin = nil,
    -- Ventana de 300 fotogramas presentados: sumas en ms y contadores.
    frames = 0,
    sumaCuadro = 0, nCuadro = 0, maxCuadro = 0,
    sumaUpdate = 0, sumaHuecoUpdateDibujo = 0, sumaDibujo = 0,
    sumaEsperaAntesPresent = 0,
    sumaPresent = 0, maxPresent = 0,
    present4 = 0, present83 = 0, present167 = 0,
    sumaFasePresent = 0, sumaIntervaloPresent = 0, nIntervalo = 0,
    sumaTrasPresent = 0, nTrasPresent = 0,
    sumaGc = 0, nGc = 0, gcConGasto = 0,
    -- Muestras por tramo (también con gasto 0): sin muestra es
    -- sin-dato (apagado/no llamado); con muestra y 0,00 es cero
    -- medido. Antes pumpSolape/pumpTrasPresent salían sin-dato en
    -- todo el log 054940 porque solo se anotaba gasto > 0, y
    -- gcSolape era media solo de fotogramas con gasto (3,1 ms)
    -- sumada en tramos como si fuera por fotograma: sinAtribuir
    -- salía -2,8..-4,3. Ahora todo es media por fotograma de la
    -- ventana y el conteo con gasto/cola va entre paréntesis.
    sumaGcSolape = 0, nGcSolape = 0, gcSolapeConGasto = 0,
    sumaPumpTrasPresent = 0, nPump = 0, pumpTrasConGasto = 0,
    sumaFlush = 0, nFlush = 0,
    sumaPumpSolape = 0, nPumpSolape = 0, pumpSolapeConGasto = 0,
    pumpSolapeCola = 0, -- fotogramas con cola GPU al decidir
    sumaUpdateLogica = 0, sumaUpdateMusica = 0, sumaUpdateResto = 0,
    nUpdateTramos = 0,
    sumaSleepPrevisto = 0, nSleepPrevisto = 0,
    sumaSleepTrasGc = 0, nSleepTrasGc = 0,
    sumaEventosYExceso = 0, nEventosYExceso = 0,
    sumaSleepYEventos = 0, nSleepYEventos = 0,
    sumaExcesoTrasSleep = 0, nExceso = 0,
    perdidosATiempo = 0, perdidosTarde = 0, sumaVblanks = 0,
    lostWorkFrames = 0, lostWorkVblanks = 0,
    lostWaitFrames = 0, lostWaitVblanks = 0,
    lostPresentFrames = 0, lostPresentVblanks = 0,
    lateLightFrames = 0, noVsyncFrames = 0,
    sumLostWorkMs = 0, sumLostPhaseMs = 0,
    sumLostPresentMs = 0,
    descartados = 0,
    -- [reparacion-142] Peor fotograma de la ventana y
    -- escalares del fotograma en curso (sin asignar tablas
    -- por fotograma; se copian solo si supera 33,4 ms).
    fUpdate = 0, fDibujo = 0, fGcSolape = 0, fPump = 0,
    fFlush = 0,
    fGc = 0, peorMs = 0, peorUpdate = 0, peorDibujo = 0,
    peorPresent = 0, peorFase = 0, peorGc = 0, peorPump = 0,
    peorFotograma = 0,
  }
end
local fotogramaTotal = 0 -- presentados en la sesión
local sessionLostVblanks = 0 -- total canónico, solo noteRestoPresent
local function reloj()
  if love and love.timer and love.timer.getTime then
    return love.timer.getTime()
  end
  return os.clock()
end
local telemetriaMsUltima = nil -- coste de la ventana previa
local resto = restoNuevo()

-- Suma un tramo en ms si es plausible; un tramo negativo o de más de
-- 250 ms es pausa/carga/reloj roto, no resto: se descarta y se cuenta.
local function restoSuma(campo, inicio, fin)
  if not (inicio and fin) then return nil end
  local ms = (fin - inicio) * 1000
  if ms < 0 or ms > 250 then
    resto.descartados = resto.descartados + 1
    return nil
  end
  resto[campo] = resto[campo] + ms
  return ms
end

function FramePacing.enabled()
  return envFlag("POKEPORT_FRAME_PACING") ~= "0"
end

function FramePacing.reset()
  state.workEma, state.lastMode, state.heapAtCycleEndKB = nil, nil, nil
  state.frames, state.gcMsTotal, state.gcMsWorst, state.gcCycles = 0, 0, 0, 0
  state.sleeps, state.sleepMsTotal = 0, 0
  state.lastPresentEnd, state.intervalEma = nil, nil
  state.presentEmaMs, state.presentSamples = nil, 0
  state.presentUltimoMs = nil
  state.gcSolapeEsteFrame, state.ultimoPresentFin = false, nil
  state.workDevEmaMs, state.solapeSinDescontarMs = nil, 0
  state.pumpSolapeUltimoMs, state.pumpSolapeEsteFrame = 0, false
  state.pumpTrasEsteFrameMs = 0
  state.contadorPump = 0
  GcSolape.reset()
  ventanaSeq = 0
  fotogramaTotal = 0
  sessionLostVblanks = 0
  telemetriaMsUltima = nil
  contextoRestoFn = nil
  resto = restoNuevo()
  restoHabilitado = nil
  envCache = {}
  frameCapMod = nil
  if gpuTimersMod then gpuTimersMod.reset() end
  gpuTimersMod = nil
  state.logStarted, state.logBuffer, state.lastModeKey = false, nil, nil
  state.lastModeCap, state.lastModeHz = nil, nil
  state.lastModeOrigen, state.lastModeMotivo = nil, nil
  -- tuned stays: setpause/setstepmul are process-global, reset() is for
  -- tests of the planning math, not for un-tuning a live process.
end

-- Feed one frame's update+draw duration (present wait excluded).
-- El tramo medido en love.run incluye el solape tras dibujar (GC +
-- bombeo GPU dentro de la espera de present): descontarlo, porque
-- no es trabajo que empuje la fase y si entra en la EMA la holgura
-- se subestima justo cuando el solape funciona (~1 ms en Celeste).
-- También se sigue la desviación media: plan() en software apuntaba
-- con la media y la varianza (sigma ~4 ms en sesión 23:09) empujaba
-- media serie tras el vencimiento.
function FramePacing.noteWork(seconds)
  if type(seconds) ~= "number" or seconds <= 0 or seconds > 1 then return end
  state.pumpTrasEsteFrameMs = 0
  if state.solapeSinDescontarMs > 0 then
    seconds = math.max(0.0001,
      seconds - state.solapeSinDescontarMs / 1000)
    state.solapeSinDescontarMs = 0
  end
  if state.workEma then
    local devMs = math.abs(seconds - state.workEma) * 1000
    if state.workDevEmaMs then
      state.workDevEmaMs = state.workDevEmaMs
        + (devMs - state.workDevEmaMs) * 0.1
    else
      state.workDevEmaMs = devMs
    end
    state.workEma = state.workEma + (seconds - state.workEma) * 0.1
  else
    state.workEma = seconds
  end
end

function FramePacing.workDevEmaMs()
  return state.workDevEmaMs
end

function FramePacing.restoActivo()
  return restoActivo()
end

-- main.lua registra cómo nombrar pantalla/mapa (FrameProfiler.
-- context). Se llama una vez por ventana [resto] al formar la
-- línea, nunca por fotograma: coste cero en el cuadro.
function FramePacing.setContextoResto(fn)
  contextoRestoFn = type(fn) == "function" and fn or nil
end

function FramePacing.workEma()
  return state.workEma
end

-- Log en español por stdout y, si hay love.filesystem, a
-- logs/ritmo.log en la carpeta de guardado: print() solo no
-- llega a ningún log de sesión. Todo con pcall: sin filesystem
-- (tests, luajit pelado) degrada a solo print.
--
-- Truncado por sesión (2026-12-16): antes se sembraba el buffer
-- con la cola de la sesión anterior (240 líneas) y cada línea
-- reescribía eso; el ritmo.log de la sesión 10:56 empezaba con
-- líneas de una sesión cap15 anterior comiendo cuota y
-- mezclando sesiones en el mismo fichero. Ahora la primera
-- línea del proceso empieza buffer nuevo con marcador de
-- arranque fechado y el fichero es solo de esta sesión; el
-- buffer en memoria se reescribe entero con write cada línea
-- (cada 300 fotogramas, sin depender de append, que era el
-- fallo [cap-1718] de la sesión con una sola línea). Dentro de
-- la sesión se acota a LOG_MAX_LINES conservando el marcador.
-- Volver al lanzador dentro del mismo proceso no trunca: el
-- módulo sigue cargado y la sesión continúa; truncar es por
-- arranque de proceso, que es cuando empieza sesión de log.
-- Pero un proceso posterior trivial (lanzador/importador/
-- inactivo en modo software cap 30 al cerrar) truncaba la
-- sesión jugada y la evidencia se perdía (sesión 200015:
-- ritmo.log quedó con 2 líneas cap 30). Ahora, antes de
-- truncar, si el ritmo.log existente parece sesión jugada
-- (trae [gpu] o resumen, o más de 10 líneas) se guarda
-- entero en logs/ritmo-anterior.log; un fichero trivial no
-- pisa ese anterior guardado.
local LOG_MAX_LINES = 240 -- líneas por sesión, marcador incluido
local function logLine(line)
  print(line)
  if not (love and love.filesystem
      and (love.filesystem.write or love.filesystem.append)) then
    return
  end
  pcall(function()
    if not state.logStarted then
      state.logStarted = true
      state.logBuffer = {}
      if love.filesystem.createDirectory then
        love.filesystem.createDirectory("logs")
      end
      local fecha = "sin-dato"
      if os and os.date then
        local ok, f = pcall(os.date, "%Y-%m-%d %H:%M:%S")
        if ok and type(f) == "string" then fecha = f end
      end
      local anteriorGuardado = false
      if love.filesystem.read and love.filesystem.write then
        local okRead, previo = pcall(love.filesystem.read,
          "logs/ritmo.log")
        if okRead and type(previo) == "string"
            and #previo > 0 then
          local _, lineas = previo:gsub("\n", "\n")
          local jugada = previo:find("[gpu]", 1, true)
            or previo:find("resumen fotogramas=", 1, true)
            or lineas > 10
          if jugada then
            -- [falsos-verdes] pcall ok no es escritura ok:
            -- love.filesystem.write devuelve false+motivo sin lanzar.
            local okWrite, resWrite = pcall(love.filesystem.write,
              "logs/ritmo-anterior.log", previo)
            anteriorGuardado = okWrite and resWrite ~= false
            if not anteriorGuardado then
              print("[ritmo] sesion-anterior=no-guardada motivo="
                .. tostring(resWrite))
            end
          end
        end
      end
      state.logBuffer[1] = "[ritmo] --- arranque del motor "
        .. fecha .. " (ritmo.log de esta sesión, truncado"
        .. (anteriorGuardado
          and "; sesión anterior en ritmo-anterior.log" or "")
        .. ") ---"
    end
    local primera = #state.logBuffer == 1
    state.logBuffer[#state.logBuffer + 1] = line
    -- Escritura incremental: reescribir el buffer entero (hasta
    -- 240 líneas) en cada logLine era 4 reescrituras completas
    -- en el mismo fotograma cada 300 (resto + resumen +
    -- gc-solape + gpu), dentro del wrapper de present/plan y
    -- empujando el fotograma siguiente. La primera línea
    -- trunca con write (marcador + línea, como siempre); las
    -- demás van por append de una línea, con fallback a la
    -- reescritura entera si append falla o devuelve falso
    -- (el fallo [cap-1718] no vuelve: append roto = write).
    -- El recorte a LOG_MAX_LINES se hace por lotes: al pasar
    -- de LOG_MAX_LINES+60 se reescribe una vez recortado, no
    -- en cada línea.
    -- [falsos-verdes] Todo write se comprueba: si la primera
    -- escritura (truncado) devuelve false, antes se latcheaba
    -- logStarted y los append siguientes se pegaban al ritmo.log de
    -- la sesion anterior mezclando sesiones sin una linea de aviso.
    local function writeBuffer()
      local okW, resW = pcall(love.filesystem.write, "logs/ritmo.log",
        table.concat(state.logBuffer, "\n") .. "\n")
      if not okW or resW == false then
        if not state.logWriteWarned then
          state.logWriteWarned = true
          print("[ritmo] escritura=no motivo=" .. tostring(resW)
            .. " (ritmo.log puede ser de la sesion anterior)")
        end
        return false
      end
      return true
    end
    if primera and love.filesystem.write then
      if not writeBuffer() then
        -- No latchear: la siguiente linea reintenta el truncado.
        state.logStarted = false
        state.logBuffer = nil
      end
    elseif #state.logBuffer > LOG_MAX_LINES + 60
        and love.filesystem.write then
      while #state.logBuffer > LOG_MAX_LINES do
        table.remove(state.logBuffer, 2) -- el marcador no se cae
      end
      writeBuffer()
    elseif love.filesystem.append then
      local okAppend, resAppend = pcall(
        love.filesystem.append, "logs/ritmo.log", line .. "\n")
      if (not okAppend or resAppend == false)
          and love.filesystem.write then
        while #state.logBuffer > LOG_MAX_LINES do
          table.remove(state.logBuffer, 2)
        end
        writeBuffer()
      end
    elseif love.filesystem.write then
      while #state.logBuffer > LOG_MAX_LINES do
        table.remove(state.logBuffer, 2)
      end
      writeBuffer()
    end
  end)
end

-- [cap-1718] Origen del cap que plan() recibió: si coincide con el cap
-- vivo de FrameCap, su origen registrado (opción guardada MAX FPS,
-- defecto, techo de rendimiento, DISPLAY...); si difiere, lo impuso el
-- bucle de main.lua (ventana oculta 10, importador 15, inactivo por
-- entorno o DISPLAY sin vsync/confirmación, que cae al defecto 60).
-- Solo se lee para el log: ningún valor se toca.
local function capOrigenDe(cap, opts)
  if opts and opts.capOrigen then return opts.capOrigen end
  if frameCapMod == nil then
    local ok, mod = pcall(require, "src.core.FrameCap")
    frameCapMod = (ok and mod) or false
  end
  local FrameCap = frameCapMod or nil
  if FrameCap and tonumber(cap) == tonumber(FrameCap.current) then
    return FrameCap.origen or "cap vivo de FrameCap sin origen registrado"
  end
  return "bucle de main.lua (oculto/inactivo/importador o DISPLAY "
    .. "sin ritmo de panel: cap distinto al vivo de FrameCap)"
end

-- Sin asignar por fotograma: antes cada plan() construía la clave con
-- table.concat + 5 tostring (tabla y cadena de basura por fotograma)
-- solo para descubrir que el modo no había cambiado. Ahora se comparan
-- los campos escalares guardados; la cadena solo se forma al loguear.
local function logMode(mode, cap, hz, opts, origen)
  state.lastCap, state.lastHz = cap, hz
  origen = origen or capOrigenDe(cap, opts)
  local motivo = (opts and opts.motivoPanel ~= nil) or false
  if state.lastModeKey == mode and state.lastModeCap == cap
      and state.lastModeHz == hz and state.lastModeOrigen == origen
      and state.lastModeMotivo == motivo then
    return
  end
  state.lastModeKey, state.lastModeCap = mode, cap
  state.lastModeHz, state.lastModeOrigen = hz, origen
  state.lastModeMotivo = motivo
  state.lastMode = mode
  logLine(("[ritmo] modo=%s cap=%s panel=%s vsync=%s gated=%s "
    .. "origenCap=%s%s"):format(
    mode, tostring(cap), hz and (tostring(hz) .. "Hz") or "sin-dato",
    tostring(opts and opts.vsyncOn), tostring(opts and opts.gated),
    origen,
    (opts and opts.motivoPanel)
      and (" motivoPanel=" .. opts.motivoPanel) or ""))
end

-- Resumen periódico que discrimina en juego: modo real, trabajo EMA
-- frente a periodo, GC gastado por el motor y sleep software. Si
-- trabajo >= periodo y gcMs sigue subiendo, el GC compite; con el
-- arreglo debe quedarse plano en ese régimen.
local function maybeLogStats()
  if state.frames % LOG_EVERY_FRAMES ~= 0 then return end
  logLine(("[ritmo] resumen fotogramas=%d modo=%s cap=%s panel=%s "
    .. "trabajoEMA=%sms intervaloEMA=%sms gcTotal=%sms "
    .. "gcPeor=%sms gcCiclos=%d sleeps=%d sleepTotal=%sms"):format(
    state.frames, tostring(state.lastMode), tostring(state.lastCap),
    state.lastHz and (tostring(state.lastHz) .. "Hz") or "sin-dato",
    state.workEma and ("%.2f"):format(state.workEma * 1000) or "sin-dato",
    state.intervalEma and ("%.2f"):format(state.intervalEma * 1000)
      or "sin-dato",
    ("%.1f"):format(state.gcMsTotal), ("%.2f"):format(state.gcMsWorst),
    state.gcCycles, state.sleeps, ("%.1f"):format(state.sleepMsTotal)))
  -- [basura-0233] Gasto/peor paso del GC en solape, junto al
  -- resumen [ritmo] (la guarda por peor paso vive en GcSolape).
  if GcSolape.lineaLog then
    logLine(GcSolape.lineaLog(state.frames))
  end
  -- Temporizadores GPU por fase (GpuTimers): misma ventana de
  -- 300 fotogramas que el resumen; lectura diferida, la línea
  -- nombra gpuMs por fase o el motivo de no-disponible.
  local gpu = gpuTimers()
  if gpu and gpu.lineaLog then
    -- Intervalo present medio (EMA) de la misma ventana: la
    -- guardia de suma de GpuTimers lo usa para nombrar si el
    -- span de fases no puede ser exclusivo en este driver.
    local linea = gpu.lineaLog(state.intervalEma
      and state.intervalEma * 1000 or nil)
    if linea then logLine(linea) end
  end
end

-- [resto-1294] Medias de la ventana actual del resto, para el log y
-- para los tests. Sin fotogramas presentados devuelve nil.
local function restoMedias()
  if resto.frames <= 0 then return nil end
  local n = resto.frames
  local function media(suma, cuenta)
    if not cuenta or cuenta <= 0 then return nil end
    return suma / cuenta
  end
  local medias = {
    frames = n,
    modo = resto.modo, cap = resto.cap, hz = resto.hz,
    vsync = resto.vsync, gated = resto.gated,
    capOrigen = resto.capOrigen,
    cuadroMs = media(resto.sumaCuadro, resto.nCuadro),
    maxCuadroMs = resto.maxCuadro,
    updateMotorMs = resto.sumaUpdate / n,
    huecoUpdateDibujoMs = resto.sumaHuecoUpdateDibujo / n,
    dibujoMotorMs = resto.sumaDibujo / n,
    esperaAntesPresentMs = resto.sumaEsperaAntesPresent / n,
    presentMs = resto.sumaPresent / n,
    maxPresentMs = resto.maxPresent,
    present4 = resto.present4, present83 = resto.present83,
    present167 = resto.present167,
    fasePresentMs = media(resto.sumaFasePresent, resto.nIntervalo),
    intervaloPresentMs = media(resto.sumaIntervaloPresent, resto.nIntervalo),
    trasPresentMs = media(resto.sumaTrasPresent, resto.nTrasPresent),
    gcMotorMs = media(resto.sumaGc, resto.nGc),
    ventanaId = resto.ventanaId,
    gcSolapeMs = resto.nGcSolape > 0 and resto.sumaGcSolape / n or nil,
    gcSolapeConGasto = resto.gcSolapeConGasto, nGcSolape = resto.nGcSolape,
    pumpTrasPresentMs = resto.nPump > 0
      and resto.sumaPumpTrasPresent / n or nil,
    pumpTrasConGasto = resto.pumpTrasConGasto, nPump = resto.nPump,
    flushMs = resto.nFlush > 0 and resto.sumaFlush / n or nil,
    nFlush = resto.nFlush,
    pumpSolapeMs = resto.nPumpSolape > 0
      and resto.sumaPumpSolape / n or nil,
    pumpSolapeConGasto = resto.pumpSolapeConGasto,
    nPumpSolape = resto.nPumpSolape, pumpSolapeCola = resto.pumpSolapeCola,
    updateLogicaMs = media(resto.sumaUpdateLogica, resto.nUpdateTramos),
    updateMusicaMs = media(resto.sumaUpdateMusica, resto.nUpdateTramos),
    updateRestoMs = media(resto.sumaUpdateResto, resto.nUpdateTramos),
    gcConGasto = resto.gcConGasto, nGc = resto.nGc,
    sleepPrevistoMs = media(resto.sumaSleepPrevisto, resto.nSleepPrevisto),
    sleepTrasGcMs = media(resto.sumaSleepTrasGc, resto.nSleepTrasGc),
    eventosYExcesoMs = media(resto.sumaEventosYExceso,
      resto.nEventosYExceso),
    sleepYEventosMs = media(resto.sumaSleepYEventos, resto.nSleepYEventos),
    excesoTrasSleepMs = media(resto.sumaExcesoTrasSleep, resto.nExceso),
    perdidosATiempo = resto.perdidosATiempo,
    perdidosTarde = resto.perdidosTarde,
    sumaVblanks = resto.sumaVblanks,
    lostWorkFrames = resto.lostWorkFrames,
    lostWorkVblanks = resto.lostWorkVblanks,
    lostWaitFrames = resto.lostWaitFrames,
    lostWaitVblanks = resto.lostWaitVblanks,
    lostPresentFrames = resto.lostPresentFrames,
    lostPresentVblanks = resto.lostPresentVblanks,
    lateLightFrames = resto.lateLightFrames,
    noVsyncFrames = resto.noVsyncFrames,
    budgetMs = resto.presupuesto and resto.presupuesto * 1000 or nil,
    lostWorkMeanMs = media(resto.sumLostWorkMs,
      resto.lostWorkFrames + resto.lostWaitFrames
        + resto.lostPresentFrames),
    lostPhaseMeanMs = media(resto.sumLostPhaseMs,
      resto.lostWorkFrames + resto.lostWaitFrames
        + resto.lostPresentFrames),
    lostPresentMeanMs = media(resto.sumLostPresentMs,
      resto.lostWorkFrames + resto.lostWaitFrames
        + resto.lostPresentFrames),
    descartados = resto.descartados,
    gcPeorMs = state.gcMsWorst,
    fotogramaTotal = fotogramaTotal,
    costeTelemetriaMs = telemetriaMsUltima,
    peorMs = resto.peorMs, peorUpdateMs = resto.peorUpdate,
    peorDibujoMs = resto.peorDibujo,
    peorPresentMs = resto.peorPresent,
    peorFaseMs = resto.peorFase, peorGcMs = resto.peorGc,
    peorPumpMs = resto.peorPump,
    peorFotograma = resto.peorFotograma,
  }
  -- [cap-1718] Hueco motor interior aproximado: lo que el mod ve como
  -- un solo hueco (12,51 ms en la sesión 17:18) partido en espera
  -- antes de present + present + tras present + GC + sleep que queda
  -- tras el GC + eventos/exceso hasta el siguiente update. Medias de
  -- denominadores casi iguales; sirve para ver qué manda, no como
  -- suma exacta al céntimo.
  medias.huecoMotorMs = medias.esperaAntesPresentMs + medias.presentMs
    + (medias.trasPresentMs or 0) + (medias.gcMotorMs or 0)
    + (medias.sleepTrasGcMs or 0) + (medias.eventosYExcesoMs or 0)
  -- Descomposición completa del cuadro: antes el tramo entre fin de
  -- dibujo y waitBeforePresent (flushBatch + solape GC/bombeo +
  -- sampleGfx) no se contaba en ningún tramo y la suma no cerraba.
  -- sinAtribuir = cuadro - tramos; cerca de 0 la descomposición es
  -- de fiar, lejos hay un tramo sin medir (nombrarlo, no esconderlo).
  local tramosMs = medias.updateMotorMs + medias.huecoUpdateDibujoMs
    + medias.dibujoMotorMs + (medias.flushMs or 0)
    + (medias.gcSolapeMs or 0) + (medias.pumpSolapeMs or 0)
    + medias.esperaAntesPresentMs + medias.presentMs
    + (medias.trasPresentMs or 0) + (medias.gcMotorMs or 0)
    + (medias.sleepTrasGcMs or 0) + (medias.eventosYExcesoMs or 0)
  medias.tramosMs = tramosMs
  medias.sinAtribuirMs = medias.cuadroMs
    and (medias.cuadroMs - tramosMs) or nil
  return medias
end

-- [resto-1294] Una línea en español claro por ventana de 300
-- fotogramas: el cuadro del motor partido en tramos que suman (salvo
-- descartados) y una lectura de qué tramo manda. Claves de lectura:
-- present grande llegando a tiempo (fase < presupuesto) es espera de
-- vsync/GPU/compositor, no trabajo de CPU; present grande llegando
-- tarde es trabajo o sleep que empuja tras el vblank; sleepYEventos
-- grande es el ritmo software o los eventos; gcMotor es el GC acotado
-- tras present. dibujoMotor incluye el render de TERRARIUM y update
-- Motor incluye su update: no son resto, son el contexto.
local function restoLinea()
  local m = restoMedias()
  if not m then return nil end
  local function f(v)
    return v and ("%.2f"):format(v) or "sin-dato"
  end
  local lectura
  if m.cap and m.hz and m.cap > 0 and m.cap < m.hz
      and ((m.sleepTrasGcMs or 0) + m.presentMs) >= 4 then
    -- Firma de la sesión 17:18 (cap 30, panel 60): el sleep software
    -- apunta a acabar el trabajo justo en el vblank anterior al
    -- debido, así que unos fotogramas voltean ahí (16,7 ms) y otros
    -- esperan al debido (33,3 ms); la media 22,48 es esa mezcla y el
    -- hueco es espera impuesta por el cap, no trabajo ni GC. El cap
    -- se respeta: si no es el que el usuario quiere, se cambia en
    -- OPCIONES > MAX FPS, no aquí.
    lectura = ("manda el cap %s por debajo del panel %sHz "
      .. "(origen: %s): sleep+present son espera del ritmo impuesto, "
      .. "no CPU/GC; para ir al panel, subir MAX FPS en opciones")
      :format(tostring(m.cap), tostring(m.hz),
        tostring(m.capOrigen or "sin-dato"))
  elseif m.presentMs >= 4 and m.perdidosATiempo > m.perdidosTarde then
    lectura = "manda present llegando a tiempo: espera vsync/GPU/compositor, no CPU"
  elseif m.presentMs >= 4 and m.perdidosTarde > 0 then
    lectura = "manda present llegando tarde: trabajo o sleep empuja tras el vblank"
  elseif m.presentMs >= 4 then
    lectura = "manda present sin perder vblank: espera al siguiente refresco (vsync/GPU)"
  elseif (m.sleepYEventosMs or 0) >= 4 then
    lectura = "manda sleep+eventos: ritmo software o eventos del sistema"
  elseif (m.gcMotorMs or 0) >= 0.8 then
    lectura = "manda el GC del motor tras present"
  elseif m.esperaAntesPresentMs >= 2 then
    lectura = "manda la espera antes de present (PresentSync)"
  else
    lectura = "ningún tramo del resto manda: está repartido o en update/dibujo del motor"
  end
  local hora = "sin-dato"
  if os and os.date then
    local ok, h = pcall(os.date, "%H:%M:%S")
    if ok and type(h) == "string" then hora = h end
  end
  local contexto = "sin-dato"
  if contextoRestoFn then
    local ok, c = pcall(contextoRestoFn)
    if ok and type(c) == "string" and c ~= "" then contexto = c end
  end
  return ("[resto] ventana=#%d %df hora=%s contexto=[%s] modo=%s "
    .. "cap=%s panel=%s vsync=%s gated=%s "
    .. "cuadro=%sms (max %s) updateMotor=%s huecoUpdateDibujo=%s "
    .. "dibujoMotor=%s esperaAntesPresent=%s present=%s (max %s, "
    .. ">4ms %d, >8.3ms %d, >16.7ms %d) fasePresent=%s "
    .. "intervaloPresent=%s trasPresent=%s gcMotor=%s (%d/%df con gasto) "
    .. "gcSolape=%s (%d/%df con gasto) pumpSolape=%s "
    .. "(%d/%df con gasto, cola %df) flush=%s (%df) "
    .. "pumpTrasPresent=%s (%d/%df con gasto) "
    .. "sleepPrevisto=%s sleepTrasGc=%s eventosYExceso=%s "
    .. "sleepYEventos=%s excesoTrasSleep=%s "
    .. "huecoMotorAprox=%sms (esperaAntesPresent+present+trasPresent"
    .. "+gcMotor+sleepTrasGc+eventosYExceso) "
    .. "updateTramos(logica=%s musica=%s restoUpdate=%s) "
    .. "tramos=%s sinAtribuir=%s origenCap=%s "
    .. "vblanksPerdidos=%d llegandoATiempo=%d llegandoTarde=%d "
    .. "descartados=%d fotograma=%d trabajo=%.2f "
    .. "gcPeor=%s tardios(aTiempo=%d tarde=%d "
    .. "aTiempoPerdido=%d) costeTelemetria=%s "
    .. "peorFotograma(%s) | lectura: %s"):format(
    m.ventanaId or 0, m.frames, hora, contexto,
    tostring(m.modo), tostring(m.cap),
    m.hz and (tostring(m.hz) .. "Hz") or "sin-dato",
    tostring(m.vsync), tostring(m.gated),
    f(m.cuadroMs), f(m.maxCuadroMs), f(m.updateMotorMs),
    f(m.huecoUpdateDibujoMs), f(m.dibujoMotorMs),
    f(m.esperaAntesPresentMs), f(m.presentMs), f(m.maxPresentMs),
    m.present4, m.present83, m.present167,
    f(m.fasePresentMs), f(m.intervaloPresentMs), f(m.trasPresentMs),
    f(m.gcMotorMs), m.gcConGasto, m.nGc,
    f(m.gcSolapeMs), m.gcSolapeConGasto, m.nGcSolape,
    f(m.pumpSolapeMs), m.pumpSolapeConGasto, m.nPumpSolape,
    m.pumpSolapeCola, f(m.flushMs), m.nFlush,
    f(m.pumpTrasPresentMs), m.pumpTrasConGasto, m.nPump,
    f(m.sleepPrevistoMs), f(m.sleepTrasGcMs), f(m.eventosYExcesoMs),
    f(m.sleepYEventosMs), f(m.excesoTrasSleepMs),
    f(m.huecoMotorMs), f(m.updateLogicaMs), f(m.updateMusicaMs),
    f(m.updateRestoMs), f(m.tramosMs), f(m.sinAtribuirMs),
    tostring(m.capOrigen or "sin-dato"),
    m.sumaVblanks or 0, m.perdidosATiempo, m.perdidosTarde,
    m.descartados,
    m.fotogramaTotal or 0,
    m.updateMotorMs + m.dibujoMotorMs, f(m.gcPeorMs),
    math.max(0, m.frames - m.perdidosTarde
      - m.perdidosATiempo),
    m.perdidosTarde, m.perdidosATiempo,
    f(m.costeTelemetriaMs),
    (m.peorMs or 0) > 33.4 and string.format(
      "fotograma=%d cuadro=%.1f update=%.1f dibujo=%.1f "
        .. "present=%.1f fase=%.1f gc=%.1f pump=%.1f",
      m.peorFotograma or 0, m.peorMs, m.peorUpdateMs or 0,
      m.peorDibujoMs or 0, m.peorPresentMs or 0,
      m.peorFaseMs or 0, m.peorGcMs or 0,
      m.peorPumpMs or 0) or "ninguno>33.4",
    lectura)
end

-- Una sola línea agregada por ventana de 300 fotogramas y solo
-- si hubo pérdidas: [resto] ya sale siempre y [gpu] trae el
-- desglose por fases; repetir esto por fotograma o en ventanas
-- limpias sería el ruido que el jugador pidió quitar. La causa por
-- fotograma sale del clasificador único; la GPU de la ventana
-- (muestreada 1/10 y leída diferida) solo matiza si la causa
-- present parece cola GPU o present/compositor, sin atribuir
-- un fotograma concreto a una fase concreta.
local GPU_SCENE_PHASES = { "sombras", "terreno", "edificios",
  "proxy", "arboles", "personajes", "hierba", "agua" }
local function vblankLine()
  local m = restoMedias()
  if not m or (m.sumaVblanks or 0) <= 0 then return nil end
  local function f(v)
    return v and ("%.2f"):format(v) or "sin-dato"
  end
  local gpuSceneMs, gpuTopName, gpuTopMs, gpuSamples = nil, nil, nil, 0
  local gpuZeros = 0
  local gpu = gpuTimers()
  local gpuStats = gpu and gpu.stats and gpu.stats() or nil
  if gpuStats and gpuStats.disponible and gpuStats.fases then
    local total, measured = 0, false
    for _, name in ipairs(GPU_SCENE_PHASES) do
      local phase = gpuStats.fases[name]
      if phase and phase.mediaMs then
        total = total + phase.mediaMs
        measured = true
        gpuSamples = gpuSamples + (phase.segmentos or phase.n or 0)
        gpuZeros = gpuZeros + (phase.ceros or 0)
        if not gpuTopMs or phase.mediaMs > gpuTopMs then
          gpuTopName, gpuTopMs = name, phase.mediaMs
        end
      end
    end
    if measured then gpuSceneMs = total end
  end
  local lostFrames = m.lostWorkFrames + m.lostWaitFrames
    + m.lostPresentFrames
  local reading
  if m.lostWorkVblanks >= m.lostWaitVblanks
      and m.lostWorkVblanks >= m.lostPresentVblanks
      and m.lostWorkVblanks > 0 then
    reading = "manda trabajo serial CPU (update+dibujo+flush+solape) sobre el presupuesto"
  elseif m.lostWaitVblanks >= m.lostPresentVblanks
      and m.lostWaitVblanks > 0 then
    reading = "manda espera antes del trabajo (sleep/eventos/GC/tras present)"
  elseif gpuSceneMs and gpuSamples > 0
      and gpuZeros * 2 > gpuSamples then
    reading = "manda present llegando a tiempo; span GPU no fiable por mayoría de segmentos a cero"
  elseif gpuSceneMs and m.budgetMs
      and gpuSceneMs >= m.budgetMs * 0.75 then
    reading = "manda present llegando a tiempo con GPU de escena alta: probable cola GPU"
  elseif gpuSceneMs then
    reading = "manda present llegando a tiempo con GPU de escena contenida: probable present/compositor"
  else
    reading = "manda present llegando a tiempo; GPU sin dato en la ventana, no se separa de compositor"
  end
  return ("[vblanks] ventana=#%d %df presupuesto=%sms "
    .. "perdidos=%d fotogramasPerdidos=%d/%d "
    .. "causa(trabajo=%df/%dv esperaAntes=%df/%dv "
    .. "presentGpuCompositor=%df/%dv) "
    .. "enPerdidos(trabajoSerial=%sms fasePresent=%sms present=%sms) "
    .. "ventana(trabajoSerial=%sms present=%sms cuadro=%sms) "
    .. "gpuEscenaSpan=%sms/f gpuMayor=%s gpuSegmentos=%d "
    .. "gpuCeros=%d/%d tardeLeve=%df sinVsync=%df "
    .. "descartados=%d cuadra=%s "
    .. "| lectura: %s"):format(
    m.ventanaId or 0, m.frames, f(m.budgetMs),
    m.sumaVblanks, lostFrames, m.frames,
    m.lostWorkFrames, m.lostWorkVblanks,
    m.lostWaitFrames, m.lostWaitVblanks,
    m.lostPresentFrames, m.lostPresentVblanks,
    f(m.lostWorkMeanMs), f(m.lostPhaseMeanMs),
    f(m.lostPresentMeanMs),
    f(m.updateMotorMs + m.dibujoMotorMs + (m.flushMs or 0)
      + (m.gcSolapeMs or 0) + (m.pumpSolapeMs or 0)),
    f(m.presentMs),
    f(m.cuadroMs), f(gpuSceneMs),
    gpuTopName and (gpuTopName .. ":" .. f(gpuTopMs) .. "ms/f")
      or "sin-dato",
    gpuSamples, gpuZeros, gpuSamples,
    m.lateLightFrames or 0, m.noVsyncFrames or 0,
    m.descartados or 0,
    (m.lostWorkVblanks + m.lostWaitVblanks
      + m.lostPresentVblanks == m.sumaVblanks) and "si" or "no",
    reading)
end

-- [resto-1294] Marcas que main.lua llama desde los wrappers que ya
-- existían (update/draw/present/waitBeforePresent). Todas con reloj
-- inyectado (segundos) para poder probarlas con una línea de tiempo
-- sintética; si falta el reloj o el resto está apagado, no hacen nada
-- y el juego sigue igual (fallback).
function FramePacing.noteRestoUpdate(inicio, fin, activo)
  if not restoActivo() or type(inicio) ~= "number" then return end
  if not activo then
    -- Lanzador/editores: se corta la cadena para que el hueco hasta
    -- el primer fotograma de juego no se cuente como resto.
    resto.activo = false
    resto.ultimoUpdateInicio, resto.ultimoPresentFin = nil, nil
    resto.baseTrasPresent, resto.sleepPrevisto = nil, nil
    resto.planAhora, resto.sleepTrasGc = nil, nil
    return
  end
  resto.activo = true
  -- Fotograma nuevo: el bombeo en solape del anterior ya no manda
  -- sobre el bombeo tras present de este.
  state.pumpSolapeEsteFrame = false
  state.pumpSolapeUltimoMs = 0
  if resto.ultimoUpdateInicio then
    local cuadro = restoSuma("sumaCuadro", resto.ultimoUpdateInicio, inicio)
    if cuadro then
      resto.nCuadro = resto.nCuadro + 1
      if cuadro > resto.maxCuadro then resto.maxCuadro = cuadro end
    end
  end
  if resto.baseTrasPresent then
    local tramo = restoSuma("sumaSleepYEventos", resto.baseTrasPresent, inicio)
    if tramo then
      resto.nSleepYEventos = resto.nSleepYEventos + 1
      -- [cap-1718] Partir el tramo: sleep que quedaba tras el GC
      -- frente a eventos del sistema + exceso del sleep + paso de dt
      -- hasta que empieza update. Sin tocar love.run (shell), los
      -- eventos se miden como resto tras el sleep previsto restante:
      -- si el sleep se pasa, cae aquí, y por eso se llama exceso.
      local sleepMs = (resto.sleepTrasGc or resto.sleepPrevisto or 0) * 1000
      resto.sumaSleepTrasGc = resto.sumaSleepTrasGc + sleepMs
      resto.nSleepTrasGc = resto.nSleepTrasGc + 1
      resto.sumaEventosYExceso = resto.sumaEventosYExceso
        + (tramo - sleepMs)
      resto.nEventosYExceso = resto.nEventosYExceso + 1
      if resto.sleepPrevisto then
        resto.sumaExcesoTrasSleep = resto.sumaExcesoTrasSleep
          + (tramo - resto.sleepPrevisto * 1000)
        resto.nExceso = resto.nExceso + 1
      end
    end
  end
  resto.ultimoUpdateInicio = inicio
  resto.baseTrasPresent, resto.sleepPrevisto = nil, nil
  resto.planAhora, resto.sleepTrasGc = nil, nil
  resto.fUpdate = restoSuma("sumaUpdate", inicio, fin) or 0
  resto.fDibujo, resto.fGcSolape = 0, 0
  resto.fPump, resto.fGc, resto.fFlush = 0, 0, 0
  resto.updateFin = fin
end

function FramePacing.noteRestoDraw(inicio, fin)
  if not restoActivo() or not resto.activo then return end
  if resto.updateFin then
    restoSuma("sumaHuecoUpdateDibujo", resto.updateFin, inicio)
  end
  resto.fDibujo = restoSuma("sumaDibujo", inicio, fin) or 0
end

-- Tramo tras dibujar: flushBatch (puede bloquear si la cola GPU va
-- llena: antes invisible) medido en main.lua; el solape GC/bombeo
-- se suma en gcSolape/notePumpSolape.
function FramePacing.noteRestoFlush(ms)
  if not restoActivo() or not resto.activo then return end
  if type(ms) == "number" and ms >= 0 and ms <= 250 then
    resto.fFlush = ms
    resto.sumaFlush = resto.sumaFlush + ms
    resto.nFlush = resto.nFlush + 1
  end
end

-- Descomposición de updateMotor desde Game:update: lógica (pasos
-- fijos, incluye stack/mods), música y resto (DeferredWrite, audio,
-- tilt/pipelines, sync, discord). Sin esto updateMotor era una caja
-- negra de 1,77 ms y no se sabía qué parte era del motor.
function FramePacing.noteUpdateTramos(logicaMs, musicaMs, restoMs)
  if not restoActivo() or not resto.activo then return end
  local function ok(v) return type(v) == "number" and v >= 0 and v <= 250 end
  if not (ok(logicaMs) and ok(musicaMs) and ok(restoMs)) then return end
  resto.sumaUpdateLogica = resto.sumaUpdateLogica + logicaMs
  resto.sumaUpdateMusica = resto.sumaUpdateMusica + musicaMs
  resto.sumaUpdateResto = resto.sumaUpdateResto + restoMs
  resto.nUpdateTramos = resto.nUpdateTramos + 1
end

function FramePacing.noteRestoWaitBeforePresent(inicio, fin)
  if not restoActivo() or not resto.activo then return end
  restoSuma("sumaEsperaAntesPresent", inicio, fin)
end

function FramePacing.noteRestoPresent(inicio, fin)
  -- Espera de present para el panel empírico: se mide siempre, no
  -- solo con el log de resto activo, porque plan() decide con ella.
  -- Tope de 20 ms por muestra: una espera mayor es cola de GPU o
  -- pausa, y no debe inflar la EMA más allá de probar el freno.
  if type(inicio) == "number" and type(fin) == "number" then
    local esperaMs = (fin - inicio) * 1000
    if esperaMs >= 0 and esperaMs <= 250 then
      if esperaMs > 20 then esperaMs = 20 end
      if state.presentEmaMs then
        state.presentEmaMs = state.presentEmaMs
          + (esperaMs - state.presentEmaMs) * 0.05
      else
        state.presentEmaMs = esperaMs
      end
      state.presentSamples = state.presentSamples + 1
      state.presentUltimoMs = esperaMs
      state.ultimoPresentFin = fin
      state.pumpTrasEsteFrameMs = 0
    end
  end
  if not restoActivo() or not resto.activo then return end
  if type(inicio) ~= "number" or type(fin) ~= "number" then return end
  local presentMs = restoSuma("sumaPresent", inicio, fin)
  if not presentMs then return end
  resto.frames = resto.frames + 1
  fotogramaTotal = fotogramaTotal + 1
  if presentMs > resto.maxPresent then resto.maxPresent = presentMs end
  if presentMs > 4 then resto.present4 = resto.present4 + 1 end
  if presentMs > 8.3 then resto.present83 = resto.present83 + 1 end
  if presentMs > 16.7 then resto.present167 = resto.present167 + 1 end
  if resto.ultimoPresentFin then
    local fase = restoSuma("sumaFasePresent", resto.ultimoPresentFin, inicio)
    local intervalo = restoSuma("sumaIntervaloPresent",
      resto.ultimoPresentFin, fin)
    if fase and intervalo then
      resto.nIntervalo = resto.nIntervalo + 1
      local workMs = (resto.fUpdate or 0) + (resto.fDibujo or 0)
        + (resto.fFlush or 0) + (resto.fGcSolape or 0)
        + (resto.fPump or 0)
      local budgetMs = resto.presupuesto
        and resto.presupuesto * 1000 or nil
      if budgetMs and intervalo > budgetMs
          and intervalo <= budgetMs * 1.4 then
        resto.lateLightFrames = resto.lateLightFrames + 1
      end
      local cause, vblanks = FramePacing.classifyLostVblank(
        intervalo, fase,
        resto.presupuesto and resto.presupuesto * 1000, workMs)
      local vsyncProven = resto.vsync and resto.hz
        and (resto.gated ~= false
          or ((state.presentSamples or 0) >= PRESENT_MUESTRAS_MIN
            and (state.presentEmaMs or 0)
              >= PRESENT_ESPERA_MIN_MS))
      if cause and not vsyncProven then
        resto.noVsyncFrames = resto.noVsyncFrames + 1
        cause = nil
      end
      if cause then
        sessionLostVblanks = sessionLostVblanks + vblanks
        resto.sumaVblanks = resto.sumaVblanks + vblanks
        resto.sumLostWorkMs = resto.sumLostWorkMs + workMs
        resto.sumLostPhaseMs = resto.sumLostPhaseMs + fase
        resto.sumLostPresentMs = resto.sumLostPresentMs + presentMs
        if cause == "present" then
          resto.perdidosATiempo = resto.perdidosATiempo + 1
          resto.lostPresentFrames = resto.lostPresentFrames + 1
          resto.lostPresentVblanks = resto.lostPresentVblanks + vblanks
        elseif cause == "work" then
          resto.perdidosTarde = resto.perdidosTarde + 1
          resto.lostWorkFrames = resto.lostWorkFrames + 1
          resto.lostWorkVblanks = resto.lostWorkVblanks + vblanks
        else
          resto.perdidosTarde = resto.perdidosTarde + 1
          resto.lostWaitFrames = resto.lostWaitFrames + 1
          resto.lostWaitVblanks = resto.lostWaitVblanks + vblanks
        end
      end
    end
  end
  -- Peor fotograma >33,4: intervalo entre presents con su
  -- desglose (escalares ya capturados, cero asignaciones).
  if resto.ultimoPresentFin then
    local intervaloMs = (fin - resto.ultimoPresentFin) * 1000
    if intervaloMs > 33.4 and intervaloMs <= 250
        and intervaloMs > resto.peorMs then
      resto.peorMs = intervaloMs
      resto.peorUpdate = resto.fUpdate
      resto.peorDibujo = resto.fDibujo
      resto.peorPresent = presentMs
      resto.peorFase = (inicio - resto.ultimoPresentFin)
        * 1000
      resto.peorGc = resto.fGc + resto.fGcSolape
      resto.peorPump = resto.fPump
      resto.peorFotograma = fotogramaTotal
    end
  end
  resto.ultimoPresentFin = fin
  resto.baseTrasPresent = fin
  if resto.frames >= LOG_EVERY_FRAMES then
    local t0 = reloj()
    local linea = restoLinea()
    if linea then logLine(linea) end
    local vblanks = vblankLine()
    if vblanks then logLine(vblanks) end
    telemetriaMsUltima = (reloj() - t0) * 1000
    -- Ventana nueva sin cortar la cadena del fotograma en curso.
    local cadena = {
      activo = resto.activo,
      ultimoUpdateInicio = resto.ultimoUpdateInicio,
      ultimoPresentFin = resto.ultimoPresentFin,
      baseTrasPresent = resto.baseTrasPresent,
      sleepPrevisto = resto.sleepPrevisto,
      planAhora = resto.planAhora, sleepTrasGc = resto.sleepTrasGc,
      presupuesto = resto.presupuesto,
      modo = resto.modo, cap = resto.cap, hz = resto.hz,
      vsync = resto.vsync, gated = resto.gated,
      capOrigen = resto.capOrigen,
      updateFin = resto.updateFin,
    }
    resto = restoNuevo()
    for k, v in pairs(cadena) do resto[k] = v end
  end
end

-- [resto-1294] Lo que plan() decidió, anotado desde dentro de plan():
-- modo/cap/panel/vsync/gated reales, sleep previsto y el tramo desde
-- que present volvió hasta que plan() fue llamado (notePresent +
-- applyFixedStepPeriod + entrada a plan).
local function restoNotePlan(sleep, mode, opts, origen)
  if not restoActivo() or not resto.activo then return end
  resto.modo = mode
  resto.cap = tonumber(opts.cap)
  resto.hz = tonumber(opts.hz)
  resto.vsync = opts.vsyncOn
  resto.gated = opts.gated
  resto.capOrigen = origen or capOrigenDe(resto.cap, opts)
  resto.planAhora = type(opts.now) == "number" and opts.now or nil
  resto.sleepTrasGc = nil -- lo fija restoNoteGc al acabar el GC
  resto.presupuesto = presupuestoSegundos(resto.cap, resto.hz)
  if resto.ultimoPresentFin and type(opts.now) == "number" then
    if restoSuma("sumaTrasPresent", resto.ultimoPresentFin, opts.now) then
      resto.nTrasPresent = resto.nTrasPresent + 1
    end
    resto.baseTrasPresent = opts.now
  end
  if type(sleep) == "number" then
    resto.sleepPrevisto = sleep
    resto.sumaSleepPrevisto = resto.sumaSleepPrevisto + sleep * 1000
    resto.nSleepPrevisto = resto.nSleepPrevisto + 1
  else
    resto.sleepPrevisto = nil
  end
end

-- [resto-1294] Gasto real del GC acotado, anotado desde gcStep().
local function restoNoteGc(spentMs, fin)
  if not restoActivo() or not resto.activo then return end
  if type(spentMs) == "number" and spentMs >= 0 and spentMs <= 250 then
    resto.fGc = spentMs
    resto.sumaGc = resto.sumaGc + spentMs
    resto.nGc = resto.nGc + 1
    if spentMs > 0.01 then resto.gcConGasto = resto.gcConGasto + 1 end
  end
  if type(fin) == "number" then
    resto.baseTrasPresent = fin
    -- [cap-1718] El GC corre dentro de la ventana de sleep (la hora
    -- de despertar no se mueve): lo que de verdad se duerme después
    -- es el sleep previsto menos lo ya gastado desde plan().
    if resto.sleepPrevisto and resto.planAhora then
      resto.sleepTrasGc = math.max(0,
        resto.sleepPrevisto - (fin - resto.planAhora))
    elseif resto.sleepPrevisto then
      resto.sleepTrasGc = resto.sleepPrevisto
    end
  end
end

-- Decide how long to sleep after present.  Pure: all inputs in opts.
-- opts: paced, visible, cap (0 = DISPLAY), hz, vsyncOn,
--       gated (true/false/nil while probing), now, presentEnd.
-- Returns sleepSeconds, mode ("panel" | "software" | "legacy" | "off").
function FramePacing.plan(opts)
  opts = opts or {}
  if not FramePacing.enabled() then
    restoNotePlan(nil, "legacy", opts)
    return nil, "legacy"
  end
  if not opts.paced then
    restoNotePlan(nil, "off", opts)
    return nil, "off"
  end
  local cap = tonumber(opts.cap) or 60
  local hz = tonumber(opts.hz)
  local now = tonumber(opts.now) or 0
  local presentEnd = tonumber(opts.presentEnd) or now
  state.frames = state.frames + 1
  -- Intervalo real entre presents y vblanks perdidos: discrimina en
  -- juego si el resto es espera de rejilla (intervaloEMA en múltiplos
  -- del periodo del panel, perdidos altos) o trabajo (trabajoEMA alto).
  if state.lastPresentEnd and presentEnd > state.lastPresentEnd then
    local interval = presentEnd - state.lastPresentEnd
    if interval < 1 then
      if state.intervalEma then
        state.intervalEma = state.intervalEma
          + (interval - state.intervalEma) * 0.1
      else
        state.intervalEma = interval
      end
      -- Sin contador de perdidos aquí: el único canónico es
      -- noteRestoPresent (en juego, por causa y en vblanks).
      -- Contar también en plan() duplicaba población/unidad.
    end
  end
  state.lastPresentEnd = presentEnd

  -- Panel empírico: gated=false pero present() espera de verdad y
  -- el cap no está por debajo del panel: el panel ya frena, el
  -- sleep software solo empuja trabajo tras el vblank. Con cap por
  -- debajo del panel NO aplica: ahí el sleep es el que respeta el
  -- cap pedido (30 en panel 60 debe seguir durmiendo).
  local panelEmpirico = opts.visible ~= false and opts.vsyncOn
    and opts.gated == false
    and (cap == 0 or (hz and hz > 0 and cap >= hz))
    and state.presentSamples >= PRESENT_MUESTRAS_MIN
    and state.presentEmaMs ~= nil
    and state.presentEmaMs >= PRESENT_ESPERA_MIN_MS
  if panelEmpirico then
    opts.motivoPanel = ("present espera %.2fms de media pese a "
      .. "gated=false: manda el panel, sin sleep software")
      :format(state.presentEmaMs)
  end
  local panelPaced = panelEmpirico
    or (opts.visible ~= false and opts.vsyncOn
      and opts.gated ~= false
      and (cap == 0 or (hz and hz > 0 and cap >= hz)))
  if panelPaced then
    local origen = capOrigenDe(cap, opts)
    logMode("panel", cap, hz, opts, origen)
    maybeLogStats()
    restoNotePlan(0, "panel", opts, origen)
    return 0, "panel"
  end

  -- Software pacing.  DISPLAY with a failed probe falls back to panel
  -- rate (or 60) exactly like FrameCap.displayFallback.
  local budget
  if cap > 0 then
    budget = 1 / cap
  elseif hz and hz > 0 then
    budget = 1 / hz
  else
    budget = 1 / 60
  end
  local work = state.workEma or budget * 0.5
  if work > budget then work = budget end
  -- Alineación a la rejilla del panel (sesión 2026-12-12 15:49, cap 60
  -- con resto ~10 ms y un 20-35 % de fotogramas en 25-50 ms): si el
  -- vsync está confirmado (gated) y se conoce el panel, present() solo
  -- voltea en vblanks. Dormir para que el trabajo acabe justo antes del
  -- vencimiento (target clásico) es frágil: cualquier fotograma con
  -- trabajo por encima de la EMA + guarda, o un sleep que se pasa,
  -- pierde el vblank entero aunque el trabajo cupiera de sobra en el
  -- presupuesto empezando al volver present(). En su lugar solo se
  -- duerme lo imprescindible para no voltear ANTES del vencimiento:
  -- el trabajo debe acabar después del vblank anterior al debido, y
  -- present() espera el resto. Con trabajo pesado (el régimen real,
  -- 9-13 ms de 16,7) el sleep es cero y la espera en present absorbe
  -- la varianza; con trabajo ligero el sleep mantiene el cap.
  local target
  local panelPeriod = hz and hz > 0 and (1 / hz) or nil
  -- Freno probado por la espera real de present aunque la sonda diga
  -- gated=false: con cap por debajo del panel (30 en 60 Hz) el sleep
  -- clásico apuntaba a acabar 0,5 ms antes del vencimiento con la
  -- media del trabajo y la varianza empujaba tras el vblank debido
  -- (+16,7 ms) en media serie. Si present espera de verdad, alinear
  -- a la rejilla como con gated=true: acabar tras el vblank anterior
  -- al debido y que present absorba la varianza. El cap se respeta
  -- igual (present no voltea antes del vencimiento debido).
  local frenoProbado = opts.gated == true
    or (state.presentSamples >= PRESENT_MUESTRAS_MIN
      and state.presentEmaMs ~= nil
      and state.presentEmaMs >= PRESENT_ESPERA_MIN_MS)
  -- Margen por varianza solo con freno probado. Ojo al signo según
  -- el objetivo: en el clásico (acabar justo antes del vencimiento)
  -- el margen adelanta el arranque y present espera el resto; en
  -- rejilla el peligro es el contrario, acabar ANTES del vblank
  -- anterior al debido y voltear ahí (intervalo de medio presupuesto,
  -- cap roto y dt alternando: cap60/panel120 con trabajo EMA 6,1 ms
  -- y desviación 2,1 acababa a los 6,3 ms, antes del vblank de los
  -- 8,3, y volteaba a 120 Hz; cap30/panel60 acababa a los 14,7 de
  -- 16,7). La fórmula anterior sumaba el margen al trabajo también
  -- en rejilla, empujando el fin justo al otro lado del borde.
  -- En rejilla el margen retrasa el arranque: el fin esperado queda
  -- tras el vblank anterior con guarda+desviación de colchón, y un
  -- fotograma ligero (trabajo EMA-desviación) aún acaba tras él;
  -- uno pesado acaba más tarde dentro de la ventana y present
  -- espera igual al vencimiento debido. Sin freno (vsync sin
  -- efecto) no hay margen: empezar antes subiría la tasa del cap.
  local margenVarianza = 0
  if frenoProbado and state.workDevEmaMs then
    margenVarianza = math.min(0.002, state.workDevEmaMs / 1000)
  end
  local workPlan = work + margenVarianza
  if workPlan > budget then workPlan = budget end
  if opts.vsyncOn and frenoProbado and panelPeriod
      and budget > panelPeriod * 1.05 then
    target = presentEnd + budget - panelPeriod
      + GUARD + margenVarianza - work
  else
    target = presentEnd + budget - workPlan - GUARD
  end
  local sleep = target - now
  if sleep < 0 then sleep = 0 end
  if sleep > budget then sleep = budget end
  if sleep > 0 then
    state.sleeps = state.sleeps + 1
    state.sleepMsTotal = state.sleepMsTotal + sleep * 1000
  end
  local origen = capOrigenDe(cap, opts)
  logMode("software", cap, hz, opts, origen)
  maybeLogStats()
  restoNotePlan(sleep, "software", opts, origen)
  return sleep, "software"
end

-- Slack available for GC this frame, in seconds: the software sleep we
-- are about to take, or the part of the panel period work does not use.
function FramePacing.slack(opts)
  opts = opts or {}
  -- El bombeo en serie tras present ya gastó parte de esta misma
  -- holgura antes de que main.lua pregunte por el GC: descontarlo
  -- entero. Antes solo entraba en la EMA de trabajo con peso 0,1,
  -- así que un bombeo de 2 ms reducía la holgura 0,2 ms y el GC
  -- volvía a gastar de un hueco ya pagado, empujando la fase.
  local pumpTras = (state.pumpTrasEsteFrameMs or 0) / 1000
  if opts.sleep and opts.sleep > 0 then
    return math.max(0, opts.sleep - pumpTras)
  end
  local hz = tonumber(opts.hz)
  local cap = tonumber(opts.cap) or 0
  -- El presupuesto del fotograma es el mayor de cap y panel: con cap 60
  -- en panel de 120 Hz el fotograma dura 16,7 ms, no 8,3; usar solo el
  -- periodo del panel daba hueco cero siempre y el GC acotado nunca
  -- corría en ese régimen (toda la deuda caía en el colector automático
  -- dentro del trabajo). Con cap por encima del panel manda el panel.
  local period = presupuestoSegundos(cap, hz)
  local work = state.workEma or period * 0.5
  -- [reparacion-128] Slack real: el GC tras present corre dentro
  -- del periodo siguiente (logs 000817: gcMotor 1,32-1,37 ms en
  -- 300/300 fotogramas empujando la fase a 13,97-14,71). Sin
  -- margen para varianza/eventos, el presupuesto sobreestima el
  -- hueco y el present siguiente llega tarde tras el vblank.
  -- Dormir para alinear empeora: la palanca es llegar antes.
  local slack = period - work - 0.002 - pumpTras
  if slack < 0 then slack = 0 end
  return slack
end

-- ¿El dt anterior perdió un fotograma entero del presupuesto que
-- manda (el mayor de cap y panel, como en slack)? main.lua lo
-- comparaba solo con el periodo del panel: con cap60 en panel120
-- el dt normal de 16,7 ms salía "perdido" cada fotograma y el GC
-- tras present doblaba su techo (0,6 -> 1,2 ms) compitiendo con
-- la fase siguiente sin que hubiera vblank perdido que pagar.
function FramePacing.missedFrame(dt, cap, hz)
  dt, cap, hz = tonumber(dt), tonumber(cap), tonumber(hz)
  if not dt or dt <= 0 then return false end
  if not ((cap and cap > 0) or (hz and hz > 0)) then return false end
  return dt >= presupuestoSegundos(cap, hz) * 1.8
end

local function tuneGc(gc)
  if state.tuned then return end
  state.tuned = true
  -- Spread collection: start cycles earlier (pause 130 vs default 200)
  -- and do more per automatic step (stepmul 300 vs 200), so the
  -- automatic collector and the bounded slices below share the work
  -- instead of the debt landing in one pause.  ImportGc may still
  -- override on low-memory hosts; it runs after this in import paths.
  -- Sesión 2026-12-13: basura 1,06-1,30 MB/f con montón ~190 MB y
  -- recogidas mayores de 30-51 MB; con pause 130 el ciclo arranca
  -- tarde y la fase atómica cae dentro del trabajo (GC visible
  -- 25-47 ms). Pause 115 + stepmul 350 arranca antes y hace más
  -- por asignación: ciclos más frecuentes y deuda menor por ciclo.
  -- Bisect en campo sin recompilar: POKEPORT_GC_PAUSE/STEPMUL.
  local pausa = tonumber(envFlag("POKEPORT_GC_PAUSE")) or 115
  local paso = tonumber(envFlag("POKEPORT_GC_STEPMUL")) or 350
  pcall(gc, "setpause", pausa)
  pcall(gc, "setstepmul", paso)
end

-- Bounded incremental GC slice.  slackSeconds sizes the budget; opts may
-- inject clock/gc for tests and flag missedFrame (last dt >= ~2 periods,
-- so this frame has room to pay debt).  Returns ms spent, cycleDone.
function FramePacing.gcStep(slackSeconds, opts)
  opts = opts or {}
  if not FramePacing.enabled() then return 0, false end
  -- Ya hubo GC en solape este fotograma (tras dibujar): repetir tras
  -- present() volvería a empujar la fase siguiente, que es justo lo
  -- que el solape evita. La deuda se sigue pagando en solape.
  if state.gcSolapeEsteFrame then
    -- Excepción ventana de sleep ancha (cap bajo / escena ligera):
    -- una holgura >= 8 ms aquí es sleep software por delante (la
    -- hora de despertar no se mueve) o panel muy ligero; no usarla
    -- desperdiciaba el único slack real de esos regímenes. El
    -- presupuesto sigue acotado por la fracción de holgura de abajo.
    if (tonumber(slackSeconds) or 0) < 0.008 then
      state.gcSolapeEsteFrame = false
      restoNoteGc(0, (opts.clock or reloj)())
      return 0, false
    end
    state.gcSolapeEsteFrame = false
  end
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
  tuneGc(gc)

  -- Sin holgura y sin presupuesto forzado por entorno el presupuesto
  -- es cero sea cual sea la deuda (min(techo, 0 * fracción)): no hace
  -- falta contar el montón ni mirar el reloj dos veces. Es el régimen
  -- pesado real (trabajo >= periodo), donde cada fotograma pagaba un
  -- collectgarbage("count") para decidir no hacer nada.
  local forcedMs = tonumber(envFlag("POKEPORT_GC_BUDGET_MS"))
  -- [reparacion-128] Present largo (>8,3 ms: vblank perdido o cola
  -- GPU): el vencimiento siguiente está cerca, GC=0 este
  -- fotograma y la deuda se paga con present corto o en menús.
  if not forcedMs and (state.presentUltimoMs or 0) > 8.3 then
    restoNoteGc(0, clock())
    return 0, false
  end
  if not forcedMs and (tonumber(slackSeconds) or 0) <= 0.00001 then
    restoNoteGc(0, clock())
    return 0, false
  end

  local heapKB = nil
  local okCount, count = pcall(gc, "count")
  if okCount and type(count) == "number" then heapKB = count end
  local debt = false
  if heapKB and state.heapAtCycleEndKB then
    debt = (heapKB - state.heapAtCycleEndKB) / 1024 >= GC_DEBT_MB
  end
  -- Presupuesto solo dentro del hueco real: fracción del hueco, techo
  -- según deuda, y cero si no hay hueco. Perder vblank o tener deuda
  -- NO crea hueco (el periodo siguiente ya corre); solo permite gastar
  -- una fracción mayor del que haya. POKEPORT_GC_BUDGET_MS sigue
  -- forzando presupuesto explícito para bisect en campo.
  local budgetMs = forcedMs
  if not budgetMs then
    local slackMs = math.max(0, (tonumber(slackSeconds) or 0) * 1000)
    local fraction = (debt or opts.missedFrame)
      and GC_DEBT_FRACTION or GC_SLACK_FRACTION
    local capMs = (debt or opts.missedFrame) and GC_DEBT_MS or GC_MAX_MS
    budgetMs = math.min(capMs, slackMs * fraction)
  end
  if budgetMs <= 0.01 then
    restoNoteGc(0, clock())
    return 0, false
  end

  -- Paso adaptativo compartido con el solape (GcSolape es el
  -- dueño único del bucle de pasos: trozo según coste medido y
  -- parada antes de un paso que no cabe en el presupuesto).
  local spentMs, done = GcSolape.ejecutarPresupuesto(budgetMs, gc, clock)
  if done then
    state.gcCycles = state.gcCycles + 1
    if heapKB then
      local okAfter, after = pcall(gc, "count")
      state.heapAtCycleEndKB = (okAfter and type(after) == "number")
        and after or heapKB
    end
  end
  state.gcMsTotal = state.gcMsTotal + spentMs
  if spentMs > state.gcMsWorst then state.gcMsWorst = spentMs end
  restoNoteGc(spentMs, clock())
  return spentMs, done
end

-- GC en solape: lo llama main.lua tras dibujar (con flushBatch
-- hecho) y antes de present(). opts: cap, hz, clock/gc inyectables.
-- Devuelve ms gastados. Sin muestras de present o sin rejilla
-- (primer fotograma, pausa) no hace nada y gcStep tras present
-- sigue siendo el camino de siempre.
function FramePacing.gcSolape(opts)
  opts = opts or {}
  if not FramePacing.enabled() then return 0 end
  if envFlag("POKEPORT_GC_SOLAPE") == "0" then return 0 end
  local clock = opts.clock
  if not clock then
    if love and love.timer and love.timer.getTime then
      clock = love.timer.getTime
    else
      clock = os.clock
    end
  end
  local gc = opts.gc or collectgarbage
  if type(gc) == "function" then tuneGc(gc) end
  local cap = tonumber(opts.cap) or 0
  local hz = tonumber(opts.hz)
  -- Periodo que manda = mayor de cap y panel (presupuestoSegundos,
  -- como slack/missedFrame): cap120 en panel60 presenta cada
  -- 16,7 ms, no cada 8,3; con 1000/cap la ventana de solape se
  -- cerraba a mitad de periodo y GC/bombeo perdian el hueco real
  -- (la deuda caia en el colector automatico dentro del trabajo).
  -- cap60/panel120 y DISPLAY no cambian: ya daban 16,7 y 1/hz.
  local periodoMs = presupuestoSegundos(cap, hz) * 1000
  local deuda = false
  if type(gc) == "function" and state.heapAtCycleEndKB then
    local ok, count = pcall(gc, "count")
    if ok and type(count) == "number" then
      deuda = (count - state.heapAtCycleEndKB) / 1024 >= GC_DEBT_MB
    end
  end
  local gastadoMs, terminado = GcSolape.ejecutar({
    ahora = clock(), ultimoPresentFin = state.ultimoPresentFin,
    periodoMs = periodoMs, presentEmaMs = state.presentEmaMs,
    presentUltimoMs = state.presentUltimoMs,
    deuda = deuda, gc = gc, clock = clock,
    forzadoMs = tonumber(envFlag("POKEPORT_GC_BUDGET_MS")),
  })
  if gastadoMs > 0 then
    state.gcSolapeEsteFrame = true
    state.gcMsTotal = state.gcMsTotal + gastadoMs
    if gastadoMs > state.gcMsWorst then
      state.gcMsWorst = gastadoMs
    end
    if terminado then
      state.gcCycles = state.gcCycles + 1
      if type(gc) == "function" then
        local ok, count = pcall(gc, "count")
        if ok and type(count) == "number" then
          state.heapAtCycleEndKB = count
        end
      end
    end
    state.solapeSinDescontarMs = state.solapeSinDescontarMs + gastadoMs
  end
  if restoActivo() and resto.activo then
    resto.fGcSolape = gastadoMs
    resto.sumaGcSolape = resto.sumaGcSolape + gastadoMs
    resto.nGcSolape = resto.nGcSolape + 1
    if gastadoMs > 0 then
      resto.gcSolapeConGasto = resto.gcSolapeConGasto + 1
    end
  end
  return gastadoMs
end

function FramePacing.gcSolapeUltimoMs()
  return GcSolape.ultimoMs()
end

-- Bombeo GPU en la ventana de solape (ver GcSolape.presupuestoPump):
-- main.lua pregunta el presupuesto tras dibujar/flush, bombea, anota
-- el gasto y después llama a gcSolape, que recalcula el restante.
-- Turnos en ventana estrecha: con deuda de montón el bombeo entra
-- 1 de cada 3 fotogramas, sin deuda 1 de cada 2; con ventana ancha
-- entra siempre. POKEPORT_PUMP_SOLAPE=0 = bombeo tras present de
-- siempre (fallback de bisect).
function FramePacing.presupuestoPumpSolape(opts)
  opts = opts or {}
  state.pumpSolapeEsteFrame = false
  state.pumpSolapeUltimoMs = 0
  if not FramePacing.enabled() then return 0 end
  if envFlag("POKEPORT_PUMP_SOLAPE") == "0" then return 0 end
  if envFlag("POKEPORT_GC_SOLAPE") == "0" then return 0 end
  if not opts.hayPump then return 0 end
  local clock = opts.clock
  if not clock then
    if love and love.timer and love.timer.getTime then
      clock = love.timer.getTime
    else
      clock = os.clock
    end
  end
  local cap = tonumber(opts.cap) or 0
  local hz = tonumber(opts.hz)
  -- Periodo que manda = mayor de cap y panel (presupuestoSegundos,
  -- como slack/missedFrame): cap120 en panel60 presenta cada
  -- 16,7 ms, no cada 8,3; con 1000/cap la ventana de solape se
  -- cerraba a mitad de periodo y GC/bombeo perdian el hueco real
  -- (la deuda caia en el colector automatico dentro del trabajo).
  -- cap60/panel120 y DISPLAY no cambian: ya daban 16,7 y 1/hz.
  local periodoMs = presupuestoSegundos(cap, hz) * 1000
  local deuda = false
  local gc = opts.gc or collectgarbage
  if type(gc) == "function" and state.heapAtCycleEndKB then
    local ok, count = pcall(gc, "count")
    if ok and type(count) == "number" then
      deuda = (count - state.heapAtCycleEndKB) / 1024 >= GC_DEBT_MB
    end
  end
  state.contadorPump = state.contadorPump + 1
  local turno = deuda and (state.contadorPump % 3 == 0)
    or (state.contadorPump % 2 == 0)
  return GcSolape.presupuestoPump({
    ahora = clock(), ultimoPresentFin = state.ultimoPresentFin,
    periodoMs = periodoMs, presentEmaMs = state.presentEmaMs,
    presentUltimoMs = state.presentUltimoMs,
    deuda = deuda, hayPump = true, turnoPump = turno,
    forzadoMs = tonumber(envFlag("POKEPORT_GC_BUDGET_MS")),
  })
end

-- Anota el bombeo en solape del fotograma, también con gasto 0
-- (sin cola, sin ventana o sin turno): así pumpSolape=0,00 con
-- conteos discrimina "no había cola" de "no se midió". habiaCola
-- es el hasWork() al decidir, en main.lua.
function FramePacing.notePumpSolape(ms, habiaCola)
  if type(ms) ~= "number" or ms < 0 or ms > 250 then return end
  if ms > 0 then
    state.pumpSolapeUltimoMs = ms
    state.pumpSolapeEsteFrame = true
    state.solapeSinDescontarMs = state.solapeSinDescontarMs + ms
  end
  if restoActivo() and resto.activo then
    resto.fPump = ms
    resto.sumaPumpSolape = resto.sumaPumpSolape + ms
    resto.nPumpSolape = resto.nPumpSolape + 1
    if ms > 0 then
      resto.pumpSolapeConGasto = resto.pumpSolapeConGasto + 1
    end
    if habiaCola then
      resto.pumpSolapeCola = resto.pumpSolapeCola + 1
    end
  end
end

function FramePacing.pumpSolapeEsteFrame()
  return state.pumpSolapeEsteFrame
end

function FramePacing.pumpSolapeUltimoMs()
  return state.pumpSolapeUltimoMs
end

-- Trabajo en serie tras present() que noteWork no ve (bombeo de
-- subida GPU en el wrapper de present): se anota el gasto de este
-- fotograma y slack() lo descuenta entero de la holgura que queda
-- para el GC. No entra en la EMA de trabajo: la EMA es update+dibujo
-- y plan() la usa para situar el fin del trabajo; meter el bombeo
-- ahí adelantaba ese fin en rejilla justo hacia el vblank anterior.
-- También con ms=0 (main.lua anota cada present): pumpTrasPresent
-- deja de ser sin-dato cuando el bombeo no entra (ya corrió en
-- solape, sin cola o sin holgura) y pasa a 0,00 medido.
function FramePacing.noteTrabajoExtra(ms)
  if type(ms) ~= "number" or ms < 0 or ms > 250 then return end
  if restoActivo() and resto.activo then
    resto.sumaPumpTrasPresent = resto.sumaPumpTrasPresent + ms
    resto.nPump = resto.nPump + 1
    if ms > 0 then
      resto.pumpTrasConGasto = resto.pumpTrasConGasto + 1
    end
  end
  state.pumpTrasEsteFrameMs = ms
end

--- [reparacion-142] Id de ventana/fotograma para alinear
--- la línea [atribucion] del mod con [resto] del fork:
--- mismo id, hora (os.date al formar), mapa (contexto) y
--- fotograma total presentado.
function FramePacing.ventanaActual()
  return resto.ventanaId, resto.frames, fotogramaTotal
end

--- Medias de la ventana en curso (una vez por ventana del
--- mod; asigna la tabla de medias, nunca por fotograma).
function FramePacing.mediasResto()
  return restoMedias()
end

function FramePacing.stats()
  return {
    frames = state.frames,
    mode = state.lastMode,
    workEmaMs = state.workEma and state.workEma * 1000 or nil,
    gcMsTotal = state.gcMsTotal,
    gcMsWorst = state.gcMsWorst,
    gcCycles = state.gcCycles,
    sleeps = state.sleeps,
    sleepMsTotal = state.sleepMsTotal,
    intervalEmaMs = state.intervalEma and state.intervalEma * 1000 or nil,
    missed = sessionLostVblanks,
    presentEmaMs = state.presentEmaMs,
    presentSamples = state.presentSamples,
    workDevEmaMs = state.workDevEmaMs,
    gcSolape = GcSolape.stats(),
    gpu = gpuTimers() and gpuTimers().stats() or nil,
    resto = restoMedias(),
    restoLinea = restoLinea(),
    vblankLine = vblankLine(),
  }
end

return FramePacing
