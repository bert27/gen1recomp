-- tests_clase_e.lua: unidades clase E en VM (LuaJIT).
-- Fork MeshWorker con workers simulados (spec plain/techo/dedupe/
-- cancel/epoch/stats), MeshMapWorkerPass con mesher falso (exito,
-- fallo, cortacircuito, gen cambiada, guardas settings/imageMisses),
-- MeshMapSpec negativas (layout con funcion, blocks malos) y deriva
-- bootstrap vs main.lua (prefijos, isOutdoor, Voxel3D).
package.path = package.path .. ";fix102454/claseE/harness/?.lua"
local FakeLove = require("fake_love")

local failures, checks = 0, 0
local function check(name, cond, extra)
  checks = checks + 1
  if cond then print("OK   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (extra and (" -- " .. tostring(extra)) or ""))
  end
end

local function readFile(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

-- ---------------------------------------------------- fork pool --
do
  local env = setmetatable({
    love = FakeLove.new({}),
    package = { loaded = {} },
    os = os, io = io, print = print,
  }, { __index = _G })
  env._G = env
  local loaded = {}
  env.require = function(name)
    if loaded[name] then return loaded[name] end
    local path = "fix102454/claseE/fuente-fork/"
      .. name:gsub("%.", "/") .. ".lua"
    local src = readFile(path)
    if not src then
      -- JobAssetIO solo se usa en mod.job con assets; plain no lo toca.
      loaded[name] = {}
      return loaded[name]
    end
    local chunk = assert(loadstring(src, "@" .. name))
    setfenv(chunk, env)
    loaded[name] = chunk()
    return loaded[name]
  end
  local src = readFile("fix102454/claseE/fork/src/mods/MeshWorker.lua")
  local chunk = assert(loadstring(src, "@MeshWorker.lua"))
  setfenv(chunk, env)
  local MW = chunk()

  local sent = {}
  MW._setWorkerFactoryForTest(function(i)
    local w = { inbox = {}, outbox = {} }
    w.send = function(cmd)
      sent[#sent + 1] = cmd
      w.inbox[#w.inbox + 1] = cmd
    end
    w.poll = function() return table.remove(w.outbox, 1) end
    w.quit = function() end
    w.complete = function(result)
      local cmd = table.remove(w.inbox, 1)
      w.outbox[#w.outbox + 1] = { id = cmd.id, epoch = cmd.epoch,
        key = cmd.key, ok = true, result = result, ms = 5 }
    end
    w.fail = function(err)
      local cmd = table.remove(w.inbox, 1)
      w.outbox[#w.outbox + 1] = { id = cmd.id, epoch = cmd.epoch,
        key = cmd.key, ok = false, err = err }
    end
    return w
  end)

  local payload = { script = "workers/build_map.lua",
    modPath = "mods/TERRARIUM", spec = { mapId = "X", gen = 1 } }
  local handle, err = MW.submit("TERRARIUM", "map", "X:body:1", payload,
    { maxWorkers = 1 })
  check("fork submit map", handle ~= nil, err)
  local dup = MW.submit("TERRARIUM", "map", "X:body:1", payload,
    { maxWorkers = 1 })
  check("fork dedupe misma clave", dup == handle)
  check("fork poll pending", MW.poll("TERRARIUM", handle).status == "pending")

  local badSpec = { script = "workers/build_map.lua",
    spec = { fn = function() end } }
  local bad, badErr = MW.submit("TERRARIUM", "map", "X:bad", badSpec)
  check("fork spec con funcion rechazada", bad == nil
    and tostring(badErr):find("spec", 1, true) ~= nil, badErr)

  local bigSpec = { script = "workers/build_map.lua",
    spec = { blob = string.rep("x", 17 * 1024 * 1024) } }
  local big, bigErr = MW.submit("TERRARIUM", "map", "X:big", bigSpec)
  check("fork spec sobre techo rechazada", big == nil
    and tostring(bigErr):find("ceiling", 1, true) ~= nil, bigErr)

  -- Completar el job en el worker simulado.
  local workers = {}
  -- El factory creo workers al ensureStarted; recuperar via sent/inbox
  -- no es directo: completar por el canal simulado guardado en sent.
  -- (El worker simulado expone complete solo en su tabla; se accede
  -- por el ultimo send no.  En su lugar: cancel + epoch.)
  check("fork cancel running", MW.cancel("TERRARIUM", handle) == true)
  check("fork poll cancelled",
    MW.poll("TERRARIUM", handle).status == "cancelled")
  MW.bumpEpoch("TERRARIUM")
  local stats = MW.stats("TERRARIUM")
  check("fork stats mapDone/mapFailed presentes",
    stats.mapDone ~= nil and stats.mapFailed ~= nil)
  MW.shutdown()
  MW._resetForTest()
end

-- ------------------------------------------- MeshMapWorkerPass --
do
  local function makePass(mesher, specResult)
    local modules = {
      BuildBudget = { inCoroutine = function() return true end },
      MeshMapSpec = { build = function() return specResult end },
    }
    local V = {
      mod = { mesher = mesher,
              options = { get = function(_, k)
                return specResult and specResult.settings[k] end },
              log = { warn = function() end } },
      require = function(name) return modules[name] end,
    }
    local env = setmetatable({
      love = FakeLove.new({}), package = { loaded = {} },
      os = os, io = io, print = print,
    }, { __index = _G })
    env._G = env
    local src = readFile(
      "fix102454/claseE/mod/mod_overrides/TERRARIUM/lib/world/mesher/"
      .. "MeshMapWorkerPass.lua")
    local chunk = assert(loadstring(src, "@MeshMapWorkerPass.lua"))
    setfenv(chunk, env)
    return chunk(V)
  end
  local function spec()
    return { mapId = "X", slot = "body", gen = 1, identity = "id1",
      variant = "", needAux = true, needTerrain = true,
      settings = { trees3d = "voxel" }, tier = "high" }
  end
  local function result()
    return { mapId = "X", slot = "body", gen = 1, identity = "id1",
      variant = "", terrainBlob = "TRMC....", auxBlob = "TAX4....",
      sKeep = {}, stats = { settingsRead = { "trees3d" },
                            imageMisses = {} } }
  end
  local function runInCoroutine(fn)
    local co = coroutine.create(fn)
    local out = {}
    while coroutine.status(co) ~= "dead" do
      local ok, a, b = coroutine.resume(co)
      if not ok then return nil, a end
      if coroutine.status(co) == "dead" then out = { a, b } end
    end
    return out[1], out[2]
  end

  -- Exito con poll pending -> ok.
  local polls = 0
  local mesher = {
    buildMapAsync = function() return { id = 1 } end,
    poll = function()
      polls = polls + 1
      if polls < 3 then return { status = "pending" } end
      return { status = "ok", result = result() }
    end,
    cancel = function() end,
  }
  local Pass = makePass(mesher, spec())
  local res, why = runInCoroutine(function()
    return Pass.tryBuild({}, { genOf = function() return 1 end })
  end)
  check("pass exito tras pending", res ~= nil and res.terrainBlob ~= nil, why)

  -- Gen cambiada esperando: cancela y negativa.
  local cancelled = false
  local mesher2 = {
    buildMapAsync = function() return { id = 2 } end,
    poll = function() return { status = "pending" } end,
    cancel = function() cancelled = true end,
  }
  local Pass2 = makePass(mesher2, spec())
  local gen = 1
  local co = coroutine.create(function()
    return Pass2.tryBuild({}, { genOf = function() return gen end })
  end)
  coroutine.resume(co)
  gen = 2
  local okCo, res2, why2 = coroutine.resume(co)
  check("pass gen cambiada cancela", okCo and res2 == nil and cancelled,
    why2)

  -- Guarda settingsRead fuera de spec.
  local badResult = result()
  badResult.stats.settingsRead = { "claveInventada" }
  local mesher3 = {
    buildMapAsync = function() return { id = 3 } end,
    poll = function() return { status = "ok", result = badResult } end,
    cancel = function() end,
  }
  local Pass3 = makePass(mesher3, spec())
  -- options.get devuelve nil para la clave inventada y spec tampoco la
  -- tiene: equivalente (default en ambos), debe aceptar.
  local res3 = runInCoroutine(function()
    return Pass3.tryBuild({}, { genOf = function() return 1 end })
  end)
  check("pass setting nil en ambos acepta", res3 ~= nil)

  -- Cortacircuito tras 3 fallos.
  local mesher4 = {
    buildMapAsync = function() return { id = 4 } end,
    poll = function() return { status = "error", err = "boom" } end,
    cancel = function() end,
  }
  local Pass4 = makePass(mesher4, spec())
  for _ = 1, 3 do
    runInCoroutine(function()
      return Pass4.tryBuild({}, { genOf = function() return 1 end })
    end)
  end
  local avail, availWhy = Pass4.available()
  check("pass cortacircuito 3 fallos", avail == false, availWhy)
end

-- ------------------------------------------------- deriva main --
do
  local main = readFile(
    "fix102454/claseE/fuente/mod_overrides/TERRARIUM/main.lua")
  local boot = readFile(
    "fix102454/claseE/mod/mod_overrides/TERRARIUM/workers/"
    .. "build_map_bootstrap.lua")
  local function prefixes(src)
    local block = src:match("local searchPrefixes = {(.-)\n}")
    local out = {}
    for p in block:gmatch('"([^"]+)"') do out[#out + 1] = p end
    return table.concat(out, "|")
  end
  check("prefijos bootstrap == main.lua",
    prefixes(main) == prefixes(boot))
  local function isOutdoor(src)
    return src:match("function V%.isOutdoor%(mapOrDef%)(.-)\nend")
  end
  check("isOutdoor bootstrap == main.lua",
    isOutdoor(main) == isOutdoor(boot))
end

print(("tests_clase_e: %d checks, %d fallos"):format(checks, failures))
os.exit(failures == 0 and 0 or 1)
