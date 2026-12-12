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
local GC_MIN_MS = 0.15
local GC_MAX_MS = 1.2
local GC_DEBT_MS = 2.5 -- cap when heap debt or a missed frame gives room
local GC_DEBT_MB = 24 -- heap growth since last finished cycle = debt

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

local function logMode(mode, cap, hz)
  if state.lastMode == mode then return end
  state.lastMode = mode
  print(("[ritmo] modo=%s cap=%s panel=%s"):format(
    mode, tostring(cap), hz and (tostring(hz) .. "Hz") or "sin-dato"))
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

  local panelPaced = opts.visible ~= false and opts.vsyncOn
    and opts.gated ~= false
    and (cap == 0 or (hz and hz > 0 and cap >= hz))
  if panelPaced then
    logMode("panel", cap, hz)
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
  local target = presentEnd + budget - work - GUARD
  local sleep = target - now
  if sleep < 0 then sleep = 0 end
  if sleep > budget then sleep = budget end
  if sleep > 0 then
    state.sleeps = state.sleeps + 1
    state.sleepMsTotal = state.sleepMsTotal + sleep * 1000
  end
  logMode("software", cap, hz)
  return sleep, "software"
end

-- Slack available for GC this frame, in seconds: the software sleep we
-- are about to take, or the part of the panel period work does not use.
function FramePacing.slack(opts)
  opts = opts or {}
  if opts.sleep and opts.sleep > 0 then return opts.sleep end
  local hz = tonumber(opts.hz)
  local cap = tonumber(opts.cap) or 0
  local period
  if hz and hz > 0 then
    period = 1 / hz
  elseif cap > 0 then
    period = 1 / cap
  else
    period = 1 / 60
  end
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

  local budgetMs = tonumber(envFlag("POKEPORT_GC_BUDGET_MS"))
  if not budgetMs then
    budgetMs = (tonumber(slackSeconds) or 0) * 600 -- 60% of slack, in ms
    if budgetMs < GC_MIN_MS then budgetMs = GC_MIN_MS end
    if budgetMs > GC_MAX_MS then budgetMs = GC_MAX_MS end
  end
  local heapKB = nil
  local okCount, count = pcall(gc, "count")
  if okCount and type(count) == "number" then heapKB = count end
  local debt = false
  if heapKB and state.heapAtCycleEndKB then
    debt = (heapKB - state.heapAtCycleEndKB) / 1024 >= GC_DEBT_MB
  end
  if (debt or opts.missedFrame) and budgetMs < GC_DEBT_MS then
    budgetMs = math.min(GC_DEBT_MS, budgetMs * 2)
  end
  if budgetMs <= 0 then return 0, false end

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
  }
end

return FramePacing
