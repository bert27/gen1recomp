-- Minimal logger; warnings are collected so debug overlays can show them.
--
-- Canonical aggregation point for every mod.log / Logger line
-- (session 20261219_044547: 4.315 info/warn lines in stdout, the
-- same patterns hundreds of times -- [secciones-terreno] x821,
-- TIRON x577, [hierba-vecinos] nacimiento x392 -- each emitter
-- repeating itself because no shared place counted repeats).
-- Rule, same shape as the existing window summaries
-- ([MESHER PERF] slice excedido resumen ventana=5s veces=N):
-- the first line of a pattern is printed whole and at once;
-- repeats of the same pattern inside a 5 s window are counted,
-- not printed; when the window closes one summary line carries
-- the count and the last full line as example, so the reason
-- (motivo/culpable/mapa, which are text and stay in the pattern)
-- is never lost. Only numbers are normalised away to build the
-- pattern. error lines are never aggregated.
--
-- Sinks: Logger.addSink(fn) receives every emitted line exactly
-- as printed (level, line). File loggers subscribe here instead
-- of wrapping Logger.info/warn/error, so stdout and file can
-- never diverge and no line is emitted twice by two paths.

local Logger = { history = {} }

local WINDOW_SECONDS = 5
local sinks = {}
local pending = {} -- pattern -> { startedAt, count, level, lastMsg }
local pendingCount = 0

-- Injectable clock for tests; in game love.timer is the wall
-- clock, os.clock (CPU time) is the headless fallback.
Logger.now = nil
local function nowSeconds()
  if Logger.now then return Logger.now() end
  if love and love.timer and love.timer.getTime then
    return love.timer.getTime()
  end
  return os.clock()
end

-- A log call must never take the game down: when the arguments don't fit
-- the format (a nil where %d wants a number, say), every directive becomes
-- %s over tostring'd arguments and the error rides along on the line.
local function format(fmt, ...)
  local n = select("#", ...)
  if n == 0 then return tostring(fmt) end
  local ok, msg = pcall(string.format, fmt, ...)
  if ok then return msg end
  local plain, wanted = tostring(fmt):gsub("%%%%", "\0")
    :gsub("%%[-+ #0]*%d*%.?%d*%a", "%%s")
  local args = { ... }
  n = math.max(n, wanted)
  for i = 1, n do args[i] = tostring(args[i]) end
  local okPlain, text = pcall(string.format, plain:gsub("%z", "%%%%"),
    (table.unpack or unpack)(args, 1, n))
  if not okPlain then
    text = tostring(fmt) .. " " .. table.concat(args, " ", 1, n)
  end
  return string.format("%s (bad log format: %s)", text, tostring(msg))
end

local function patternOf(level, msg)
  -- Only standalone numbers are normalised: digits glued to a
  -- word (ROUTE_24, obj_12, STADIUM2, camara_3d) are identity,
  -- not measurement, and keep patterns apart per mapa/motivo.
  local normalised = (" " .. msg)
    :gsub("([^%w_])%-?%d+%.%d+", "%1#")
    :gsub("([^%w_])%-?%d+", "%1#")
    :sub(2)
  return level .. "\n" .. normalised
end

local function printLine(level, line)
  print(line)
  table.insert(Logger.history, line)
  if #Logger.history > 200 then
    table.remove(Logger.history, 1)
  end
  for _, sink in ipairs(sinks) do
    pcall(sink, level, line)
  end
end

local function closeWindow(pattern, entry)
  pending[pattern] = nil
  pendingCount = pendingCount - 1
  if entry.count > 1 then
    printLine(entry.level, string.format(
      "[%s] [repetidas] ventana=%ds veces=%d ultimo ejemplo: %s",
      entry.level, WINDOW_SECONDS, entry.count, entry.lastMsg))
  end
end

-- Emit summaries for every window that has closed. Called on
-- each log call (cheap: pending is bounded by distinct
-- patterns) and explicitly via Logger.flushRepeats() so a file
-- logger stepping per frame can close windows even in silence.
function Logger.flushRepeats()
  if pendingCount == 0 then return end
  local now = nowSeconds()
  local expired = {}
  for pattern, entry in pairs(pending) do
    if now - entry.startedAt >= WINDOW_SECONDS then
      expired[#expired + 1] = pattern
    end
  end
  for _, pattern in ipairs(expired) do
    local entry = pending[pattern]
    if entry then closeWindow(pattern, entry) end
  end
end

local function emit(level, fmt, ...)
  local msg = format(fmt, ...)
  Logger.flushRepeats()
  if level == "error" then
    printLine(level, string.format("[%s] %s", level, msg))
    return
  end
  local pattern = patternOf(level, msg)
  local entry = pending[pattern]
  if entry then
    entry.count = entry.count + 1
    entry.lastMsg = msg
    return
  end
  pending[pattern] = {
    startedAt = nowSeconds(), count = 1, level = level, lastMsg = msg,
  }
  pendingCount = pendingCount + 1
  printLine(level, string.format("[%s] %s", level, msg))
end

function Logger.info(fmt, ...) emit("info", fmt, ...) end
function Logger.warn(fmt, ...) emit("warn", fmt, ...) end
function Logger.error(fmt, ...) emit("error", fmt, ...) end

-- Subscribe to emitted lines: fn(level, line). Returns an
-- unsubscribe function. A sink that errors never breaks logging.
function Logger.addSink(fn)
  sinks[#sinks + 1] = fn
  return function()
    for i, sink in ipairs(sinks) do
      if sink == fn then table.remove(sinks, i) break end
    end
  end
end

return Logger
