-- Persistent engine worker pool for native meshing (ataque de base 2+3).
-- ============================================================================
-- Two job classes share one pool, behind the existing "mesh" permission:
--   class G ("chunk"): engine code only. The mod submits a flat TSF1 blob
--     (string or ByteData, immutable) and the worker runs
--     NativeMesher.resolveFlat (cell resolution + Rust tm_* serial core).
--     Milliseconds per job. No mod code enters the thread.
--   class E ("map"): mod code in the SAME sandbox as mod.job (no ffi, no
--     love.graphics/thread/filesystem), plus env.mesher and a read-only
--     env.assets byte reader scoped to the mod folder. The script builds
--     structures+aux off the main thread and returns finished blobs
--     (terrain TRMC + aux TAX4 + sKeep); seconds on a cold map.
--
-- Why a pool and not mod.job: one thread per job, no priorities, 2/mod and
-- 4 global caps, and Job.plain silently drops ByteData on the way out.
-- Here the queue lives on the main thread (reorderable by proximity,
-- cancellable for free while queued) and only N jobs are ever inside
-- workers (dispatch window = N), following src/core/WorkerLane.lua.
--
-- Lifecycle: lazy start on first submit (no TERRARIUM, zero threads);
-- shutdown registered with SessionLifecycle (quit + wait per worker --
-- a worker parked in demand() without quit would hang process exit).
-- A dead worker is retired, its job requeued once; if every worker dies,
-- buildAvailable() is false for the rest of the process and callers fall
-- back to the synchronous path. Results from a stale epoch or a cancelled
-- handle are dropped on drain. Battle does not cancel the pool: the mod
-- simply stops submitting prefetch.
--
-- Worker count: POKEPORT_MESH_WORKERS override, POKEPORT_NO_THREAD kills
-- the pool, otherwise clamp(cores-2, 1, 4). The mod may lower it per tier
-- via opts.maxWorkers on first submit (e.g. 2 on low/Anbernic).
-- ============================================================================

local MeshWorker = {}

local CLASS_RANK = { visible = 0, neighbor = 1, prefetch = 2 }
local MAX_QUEUED_PER_MOD = 512
local MAX_FLAT_BYTES = 8 * 1024 * 1024
-- Class E builds whole maps (structures+aux): seconds on desktop,
-- tens of seconds cold on low-tier ARM.  The watchdog only retires a
-- worker that is plainly stuck; the mod's own deadline decides when
-- it stops waiting and falls back.
local WATCHDOG = { chunk = 2, map = 90 } -- seconds; generous, no debug hooks
local MAX_SPEC_BYTES = 16 * 1024 * 1024

local clock = function()
  return (love and love.timer and love.timer.getTime and love.timer.getTime())
    or os.clock()
end

local state = nil
local workerFactory = nil -- test seam: fn(i) -> {send=, poll=, dead=, quit=}

local function freshState()
  return {
    workers = {}, queue = {}, jobs = {}, byKey = {},
    nextId = 0, seq = 0, epochs = {}, started = false,
    dead = false, shutdownRegistered = false,
    done = 0, failed = 0, dropped = 0, tombstones = {},
    mapDone = 0, mapFailed = 0,
  }
end

local function desiredWorkers(opts)
  local env = os.getenv and os.getenv("POKEPORT_MESH_WORKERS")
  local n = env and tonumber(env) or nil
  if not n then
    local cores = 4
    if love and love.system and love.system.getProcessorCount then
      local ok, c = pcall(love.system.getProcessorCount)
      if ok and type(c) == "number" and c > 0 then cores = c end
    end
    n = math.max(1, math.min(4, cores - 2))
  end
  if opts and type(opts.maxWorkers) == "number" then
    n = math.max(1, math.min(n, math.floor(opts.maxWorkers)))
  end
  return math.max(1, math.min(8, math.floor(n)))
end

local function spawnWorker(i)
  if workerFactory then
    local w = workerFactory(i)
    if w then w.busyId = nil; w.dead = false end
    return w
  end
  if not (love and love.thread and love.thread.newThread) then return nil end
  local cmdName, outName = "mesh_cmd_" .. i, "mesh_out_" .. i
  local cmdCh = love.thread.getChannel(cmdName)
  local outCh = love.thread.getChannel(outName)
  cmdCh:clear(); outCh:clear()
  local ok, thread = pcall(love.thread.newThread, "src/mods/mesh_worker.lua")
  if not ok or not thread then return nil end
  if not pcall(thread.start, thread, cmdName, outName) then return nil end
  return {
    thread = thread, cmdCh = cmdCh, outCh = outCh, busyId = nil, dead = false,
    send = function(cmd) cmdCh:push(cmd) end,
    poll = function() return outCh:pop() end,
    quit = function()
      cmdCh:clear()
      cmdCh:push({ cmd = "quit" })
      if thread.wait then pcall(thread.wait, thread) end
    end,
  }
end

local function ensureStarted(opts)
  if state and state.dead then return false end
  if state and state.started then return true end
  if os.getenv and os.getenv("POKEPORT_NO_THREAD") then
    state = state or freshState()
    state.dead = true
    return false
  end
  state = state or freshState()
  local n = desiredWorkers(opts)
  for i = 1, n do
    local w = spawnWorker(i)
    if w then state.workers[#state.workers + 1] = w end
  end
  if #state.workers == 0 then
    state.dead = true
    return false
  end
  state.started = true
  if not state.shutdownRegistered then
    state.shutdownRegistered = true
    pcall(function()
      require("src.core.SessionLifecycle").registerProcessShutdown(function()
        MeshWorker.shutdown()
      end)
    end)
  end
  return true
end

function MeshWorker.buildAvailable()
  if state and state.dead then return false end
  if not (love and love.thread and love.thread.newThread) and not workerFactory then
    return false
  end
  return true
end

local function jobLess(a, b, now)
  local ra = CLASS_RANK[a.class] or 1
  local rb = CLASS_RANK[b.class] or 1
  -- Soft aging: prefetch waiting >5 s competes as neighbor (never visible).
  if ra == 2 and now - a.queuedAt > 5 then ra = 1 end
  if rb == 2 and now - b.queuedAt > 5 then rb = 1 end
  if ra ~= rb then return ra < rb end
  if a.priority ~= b.priority then return a.priority < b.priority end
  return a.seq < b.seq
end

-- [fuga-memoria] Igual que GpuUpload: jobs/byKey nunca se
-- podaban y un cancelado en cola retenia su payload (spec de
-- mapa hasta 16 MB) para siempre. Al llegar a terminal se
-- suelta payload y queda lapida acotada FIFO para poll.
local MAX_TOMBSTONES = 256
local function retireJob(job)
  if job.retired then return end
  job.retired = true
  job.payload = nil
  local dedupeKey = job.modId .. "\0" .. job.kind .. "\0" .. job.key
  if state.byKey[dedupeKey] == job then state.byKey[dedupeKey] = nil end
  state.tombstones[#state.tombstones + 1] = job
  while #state.tombstones > MAX_TOMBSTONES do
    local old = table.remove(state.tombstones, 1)
    if state.jobs[old.id] == old then state.jobs[old.id] = nil end
  end
end

local dispatch -- forward

local function retireWorker(w, requeue)
  w.dead = true
  if w.busyId and state.jobs[w.busyId] then
    local job = state.jobs[w.busyId]
    if requeue and not job.retried and job.status == "running" then
      job.retried = true
      job.status = "queued"
      job.queuedAt = clock()
      state.queue[#state.queue + 1] = job
    elseif job.status == "running" then
      job.status = "error"
      job.err = "mesh worker died"
      state.failed = state.failed + 1
    end
  end
  w.busyId = nil
  local alive = 0
  for _, x in ipairs(state.workers) do if not x.dead then alive = alive + 1 end end
  if alive == 0 then state.dead = true end
end

local function drain()
  if not state or not state.started then return end
  local now = clock()
  for _, w in ipairs(state.workers) do
    if not w.dead then
      while true do
        local msg = w.poll()
        if not msg then break end
        if msg.fatal then
          retireWorker(w, true)
          break
        end
        local job = msg.id and state.jobs[msg.id] or nil
        if w.busyId == msg.id then w.busyId = nil end
        if job and job.status == "running" then
          -- The spec (map def/tileset/atlas, tree sites) is dead weight
          -- once the job lands; results can be tens of MB (tree
          -- buckets), so neither may linger in the pool tables.
          job.payload = nil
          if msg.epoch ~= job.epoch or job.cancelled then
            job.status = "cancelled"
            state.dropped = state.dropped + 1
            retireJob(job)
          elseif msg.ok then
            job.status = "ok"
            job.result = msg.result
            job.ms = msg.ms
            state.done = state.done + 1
            if job.kind == "map" then state.mapDone = state.mapDone + 1 end
          else
            job.status = "error"
            job.err = msg.err or "mesh worker error"
            state.failed = state.failed + 1
            if job.kind == "map" then
              state.mapFailed = state.mapFailed + 1
            end
            retireJob(job)
          end
        else
          state.dropped = state.dropped + 1
        end
      end
      -- Watchdog: a job far past its budget marks the worker suspect.
      -- The thread cannot be killed; it is retired (no new work) and its
      -- job requeued once. A late result is dropped by id.
      if not w.dead and w.busyId and state.jobs[w.busyId] then
        local job = state.jobs[w.busyId]
        if now - (job.startedAt or now) > (WATCHDOG[job.kind] or 30) then
          retireWorker(w, true)
        end
      end
      if not w.dead and w.thread and w.thread.getError then
        local err = w.thread:getError()
        if err then retireWorker(w, true) end
      end
    end
  end
end

dispatch = function()
  if not state or state.dead then return end
  drain()
  table.sort(state.queue, function(a, b) return jobLess(a, b, clock()) end)
  for _, w in ipairs(state.workers) do
    if w.dead or w.busyId then -- busy or gone
    elseif #state.queue == 0 then
      return
    else
      local job = table.remove(state.queue, 1)
      if job.cancelled or job.epoch ~= (state.epochs[job.modId] or 0) then
        job.status = "cancelled"
        state.dropped = state.dropped + 1
        retireJob(job)
      else
        job.status = "running"
        job.startedAt = clock()
        w.busyId = job.id
        w.send({
          cmd = job.kind == "map" and "buildMap" or "buildChunk",
          id = job.id, epoch = job.epoch, key = job.key,
          modId = job.modId, payload = job.payload,
        })
      end
    end
  end
end

--- submit(modId, kind, key, payload, opts) -> handle | nil, err
--- kind "chunk": payload { flat=string|ByteData, rect=, opts= }
--- kind "map":   payload { script=<abs path in mod>, modPath=, spec=table }
--- opts: { priority=number (lower first), class=, maxWorkers= }
--- Dedupe by (modId, kind, key): resubmitting updates priority/class.
function MeshWorker.submit(modId, kind, key, payload, opts)
  opts = type(opts) == "table" and opts or {}
  if kind ~= "chunk" and kind ~= "map" then return nil, "unknown mesh job kind" end
  if type(key) ~= "string" or key == "" or #key > 128 then
    return nil, "mesh job needs a bounded string key"
  end
  if type(payload) ~= "table" then return nil, "mesh job needs a payload" end
  if kind == "chunk" then
    local flat = payload.flat
    local size = type(flat) == "string" and #flat
      or (type(flat) == "userdata" and flat.getSize and flat:getSize())
    if not size or size < 16 or size > MAX_FLAT_BYTES then
      return nil, "flat blob missing or out of bounds"
    end
  else
    if type(payload.script) ~= "string" or payload.script == ""
       or #payload.script > 256 or type(payload.spec) ~= "table" then
      return nil, "map job needs script and spec"
    end
    -- The spec crosses a channel and is retained while queued: plain
    -- data only, bounded, and frozen by copy so the caller cannot
    -- mutate a queued job's inputs.  Job.plain names the offending
    -- value instead of letting the channel fail deep inside LÖVE.
    local Job = require("src.mods.Job")
    local plain, plainErr = Job.plain(payload.spec)
    if plainErr then return nil, "map spec: " .. plainErr end
    local bytes, stack = 0, { plain }
    while #stack > 0 do
      local t = table.remove(stack)
      for k, v in pairs(t) do
        if type(k) == "string" then bytes = bytes + #k end
        if type(v) == "string" then bytes = bytes + #v
        elseif type(v) == "table" then stack[#stack + 1] = v end
        if bytes > MAX_SPEC_BYTES then
          return nil, "map spec over the byte ceiling"
        end
      end
    end
    payload = { script = payload.script, modPath = payload.modPath,
                spec = plain, permissions = payload.permissions,
                readMods = payload.readMods,
                lowMemory = payload.lowMemory }
  end
  if not ensureStarted(opts) then return nil, "mesh worker pool unavailable" end
  drain()

  local dedupeKey = modId .. "\0" .. kind .. "\0" .. key
  local existing = state.byKey[dedupeKey]
  if existing and (existing.status == "queued" or existing.status == "running") then
    existing.priority = tonumber(opts.priority) or existing.priority
    if CLASS_RANK[opts.class] then existing.class = opts.class end
    dispatch()
    return existing
  end

  local queued = 0
  for _, job in ipairs(state.queue) do
    if job.modId == modId then queued = queued + 1 end
  end
  if queued >= MAX_QUEUED_PER_MOD then return nil, "mesh queue quota exceeded" end

  state.nextId = state.nextId + 1
  state.seq = state.seq + 1
  local job = {
    id = state.nextId, seq = state.seq, modId = modId, kind = kind,
    key = key, payload = payload, status = "queued",
    priority = tonumber(opts.priority) or 0,
    class = CLASS_RANK[opts.class] and opts.class or "neighbor",
    epoch = state.epochs[modId] or 0, queuedAt = clock(),
  }
  state.jobs[job.id] = job
  state.byKey[dedupeKey] = job
  state.queue[#state.queue + 1] = job
  dispatch()
  return job
end

function MeshWorker.poll(modId, handle)
  if not state or type(handle) ~= "table" or handle.modId ~= modId
     or state.jobs[handle.id] ~= handle then
    return { status = "error", err = "unknown mesh job" }
  end
  drain()
  dispatch()
  if handle.cancelled and handle.status == "running" then
    return { status = "cancelled" }
  end
  if handle.status == "ok" then
    -- Consume-once: the caller takes ownership of the result (blobs /
    -- ByteData buckets); the pool must not retain a second reference
    -- for the life of the process.  A second poll reports ok with no
    -- result, like a released handle.
    local result = handle.result
    handle.result = nil
    retireJob(handle)
    return { status = "ok", result = result, ms = handle.ms }
  elseif handle.status == "error" then
    return { status = "error", err = handle.err }
  elseif handle.status == "cancelled" then
    return { status = "cancelled" }
  end
  return { status = "pending" }
end

function MeshWorker.cancel(modId, handle)
  if not state or type(handle) ~= "table" or handle.modId ~= modId then
    return false
  end
  if handle.status == "queued" then
    for i, job in ipairs(state.queue) do
      if job == handle then table.remove(state.queue, i) break end
    end
    handle.status = "cancelled"
    retireJob(handle)
  elseif handle.status == "running" then
    handle.cancelled = true -- result dropped on drain; thread finishes
  end
  return true
end

--- Obsolete everything the mod has queued/running (map change). Queued
--- jobs are dropped now; running results are discarded by epoch.
function MeshWorker.bumpEpoch(modId)
  state = state or freshState()
  state.epochs[modId] = (state.epochs[modId] or 0) + 1
  for i = #state.queue, 1, -1 do
    if state.queue[i].modId == modId then
      local job = table.remove(state.queue, i)
      job.status = "cancelled"
      state.dropped = state.dropped + 1
      retireJob(job)
    end
  end
  for _, job in pairs(state.jobs) do
    if job.modId == modId and job.status == "running" then
      job.cancelled = true -- poll ya dice cancelled; el resultado se tira
    end
  end
  return state.epochs[modId]
end

function MeshWorker.stats(modId)
  local s = { workers = 0, queued = 0, inflight = 0,
              done = state and state.done or 0,
              failed = state and state.failed or 0,
              dropped = state and state.dropped or 0,
              mapDone = state and state.mapDone or 0,
              mapFailed = state and state.mapFailed or 0,
              available = MeshWorker.buildAvailable() }
  if state then
    for _, w in ipairs(state.workers) do
      if not w.dead then s.workers = s.workers + 1 end
      if w.busyId then s.inflight = s.inflight + 1 end
    end
    for _, job in ipairs(state.queue) do
      if not modId or job.modId == modId then s.queued = s.queued + 1 end
    end
  end
  return s
end

function MeshWorker.shutdown()
  if not state then return end
  for _, w in ipairs(state.workers) do
    if not w.dead and w.quit then pcall(w.quit) end
    w.dead = true
  end
  state.dead = true
end

-- Test seams (no real threads): inject simulated workers, reset state.
function MeshWorker._setWorkerFactoryForTest(fn) workerFactory = fn end
function MeshWorker._resetForTest()
  state = nil
  workerFactory = nil
end

return MeshWorker
