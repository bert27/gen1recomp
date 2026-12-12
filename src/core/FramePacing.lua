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

local GUARD = 0.0005 -- submit present slightly before it is due
local GC_CHUNK_KB = 4 -- one collectgarbage step slice; clock-checked
local GC_MAX_MS = 1.2
local GC_DEBT_MS = 2.5 -- techo con deuda, siempre dentro del hueco real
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
  missed = 0,
  logStarted = false,
}

local function envFlag(name)
  local ok, value = pcall(os.getenv, name)
  if not ok then return nil end
  return value
end

function FramePacing.enabled()
  return envFlag("POKEPORT_FRAME_PACING") ~= "0"
end

function FramePacing.reset()
  state.workEma, state.lastMode, state.heapAtCycleEndKB = nil, nil, nil
  state.frames, state.gcMsTotal, state.gcMsWorst, state.gcCycles = 0, 0, 0, 0
  state.sleeps, state.sleepMsTotal = 0, 0
  state.lastPresentEnd, state.intervalEma, state.missed = nil, nil, 0
  -- tuned stays: setpause/setstepmul are process-global, reset() is for
  -- tests of the planning math, not for un-tuning a live process.
end

-- Feed one frame's update+draw duration (present wait excluded).
function FramePacing.noteWork(seconds)
  if type(seconds) ~= "number" or seconds <= 0 or seconds > 1 then return end
  if state.workEma then
    state.workEma = state.workEma + (seconds - state.workEma) * 0.1
  else
    state.workEma = seconds
  end
end

function FramePacing.workEma()
  return state.workEma
end

-- Log en español por stdout y, si hay love.filesystem, a
-- logs/ritmo.log en la carpeta de guardado: print() solo no llega a
-- ningún log de sesión (perf.log es del mod), así que la ausencia de
-- [ritmo] allí no probaba que el ritmo no entrara. Todo con pcall:
-- sin filesystem (tests, luajit pelado) degrada a solo print.
local function logLine(line)
  print(line)
  if not (love and love.filesystem and love.filesystem.append) then return end
  pcall(function()
    if not state.logStarted then
      state.logStarted = true
      if love.filesystem.createDirectory then
        love.filesystem.createDirectory("logs")
      end
      if love.filesystem.write then
        love.filesystem.write("logs/ritmo.log", line .. "\n")
        return
      end
    end
    love.filesystem.append("logs/ritmo.log", line .. "\n")
  end)
end

local function logMode(mode, cap, hz)
  state.lastCap, state.lastHz = cap, hz
  if state.lastMode == mode then return end
  state.lastMode = mode
  logLine(("[ritmo] modo=%s cap=%s panel=%s"):format(
    mode, tostring(cap), hz and (tostring(hz) .. "Hz") or "sin-dato"))
end

-- Resumen periódico que discrimina en juego: modo real, trabajo EMA
-- frente a periodo, GC gastado por el motor y sleep software. Si
-- trabajo >= periodo y gcMs sigue subiendo, el GC compite; con el
-- arreglo debe quedarse plano en ese régimen.
local function maybeLogStats()
  if state.frames % LOG_EVERY_FRAMES ~= 0 then return end
  logLine(("[ritmo] resumen fotogramas=%d modo=%s cap=%s panel=%s "
    .. "trabajoEMA=%sms intervaloEMA=%sms perdidos=%d gcTotal=%sms "
    .. "gcPeor=%sms gcCiclos=%d sleeps=%d sleepTotal=%sms"):format(
    state.frames, tostring(state.lastMode), tostring(state.lastCap),
    state.lastHz and (tostring(state.lastHz) .. "Hz") or "sin-dato",
    state.workEma and ("%.2f"):format(state.workEma * 1000) or "sin-dato",
    state.intervalEma and ("%.2f"):format(state.intervalEma * 1000)
      or "sin-dato",
    state.missed,
    ("%.1f"):format(state.gcMsTotal), ("%.2f"):format(state.gcMsWorst),
    state.gcCycles, state.sleeps, ("%.1f"):format(state.sleepMsTotal)))
end

-- Decide how long to sleep after present.  Pure: all inputs in opts.
-- opts: paced, visible, cap (0 = DISPLAY), hz, vsyncOn,
--       gated (true/false/nil while probing), now, presentEnd.
-- Returns sleepSeconds, mode ("panel" | "software" | "legacy" | "off").
function FramePacing.plan(opts)
  opts = opts or {}
  if not FramePacing.enabled() then return nil, "legacy" end
  if not opts.paced then return nil, "off" end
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
      local budget = cap > 0 and (1 / cap)
        or (hz and hz > 0 and (1 / hz) or (1 / 60))
      if interval > budget * 1.4 then
        state.missed = state.missed + 1
      end
    end
  end
  state.lastPresentEnd = presentEnd

  local panelPaced = opts.visible ~= false and opts.vsyncOn
    and opts.gated ~= false
    and (cap == 0 or (hz and hz > 0 and cap >= hz))
  if panelPaced then
    logMode("panel", cap, hz)
    maybeLogStats()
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
  if opts.vsyncOn and opts.gated == true and panelPeriod
      and budget > panelPeriod * 1.05 then
    target = presentEnd + budget - panelPeriod - work
  else
    target = presentEnd + budget - work - GUARD
  end
  local sleep = target - now
  if sleep < 0 then sleep = 0 end
  if sleep > budget then sleep = budget end
  if sleep > 0 then
    state.sleeps = state.sleeps + 1
    state.sleepMsTotal = state.sleepMsTotal + sleep * 1000
  end
  logMode("software", cap, hz)
  maybeLogStats()
  return sleep, "software"
end

-- Slack available for GC this frame, in seconds: the software sleep we
-- are about to take, or the part of the panel period work does not use.
function FramePacing.slack(opts)
  opts = opts or {}
  if opts.sleep and opts.sleep > 0 then return opts.sleep end
  local hz = tonumber(opts.hz)
  local cap = tonumber(opts.cap) or 0
  -- El presupuesto del fotograma es el mayor de cap y panel: con cap 60
  -- en panel de 120 Hz el fotograma dura 16,7 ms, no 8,3; usar solo el
  -- periodo del panel daba hueco cero siempre y el GC acotado nunca
  -- corría en ese régimen (toda la deuda caía en el colector automático
  -- dentro del trabajo). Con cap por encima del panel manda el panel.
  local period = nil
  if cap > 0 then period = 1 / cap end
  if hz and hz > 0 then period = math.max(period or 0, 1 / hz) end
  if not period then period = 1 / 60 end
  local work = state.workEma or period * 0.5
  local slack = period - work
  if slack < 0 then slack = 0 end
  return slack
end

local function tuneGc(gc)
  if state.tuned then return end
  state.tuned = true
  -- Spread collection: start cycles earlier (pause 130 vs default 200)
  -- and do more per automatic step (stepmul 300 vs 200), so the
  -- automatic collector and the bounded slices below share the work
  -- instead of the debt landing in one pause.  ImportGc may still
  -- override on low-memory hosts; it runs after this in import paths.
  pcall(gc, "setpause", 130)
  pcall(gc, "setstepmul", 300)
end

-- Bounded incremental GC slice.  slackSeconds sizes the budget; opts may
-- inject clock/gc for tests and flag missedFrame (last dt >= ~2 periods,
-- so this frame has room to pay debt).  Returns ms spent, cycleDone.
function FramePacing.gcStep(slackSeconds, opts)
  opts = opts or {}
  if not FramePacing.enabled() then return 0, false end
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
  local budgetMs = tonumber(envFlag("POKEPORT_GC_BUDGET_MS"))
  if not budgetMs then
    local slackMs = math.max(0, (tonumber(slackSeconds) or 0) * 1000)
    local fraction = (debt or opts.missedFrame)
      and GC_DEBT_FRACTION or GC_SLACK_FRACTION
    local capMs = (debt or opts.missedFrame) and GC_DEBT_MS or GC_MAX_MS
    budgetMs = math.min(capMs, slackMs * fraction)
  end
  if budgetMs <= 0.01 then return 0, false end

  local deadline = clock() + budgetMs / 1000
  local start = clock()
  local done = false
  while true do
    local ok, finished = pcall(gc, "step", GC_CHUNK_KB)
    if not ok then break end
    if finished then
      done = true
      state.gcCycles = state.gcCycles + 1
      if heapKB then
        local okAfter, after = pcall(gc, "count")
        state.heapAtCycleEndKB = (okAfter and type(after) == "number")
          and after or heapKB
      end
      break
    end
    if clock() >= deadline then break end
  end
  local spentMs = (clock() - start) * 1000
  state.gcMsTotal = state.gcMsTotal + spentMs
  if spentMs > state.gcMsWorst then state.gcMsWorst = spentMs end
  return spentMs, done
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
    missed = state.missed,
  }
end

return FramePacing
