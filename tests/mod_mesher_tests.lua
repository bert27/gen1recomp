-- mod.mesher wiring: the "mesh" permission, the Loader facade, and the
-- negative controls (no library -> available() is false, calls fail soft,
-- nothing leaks a path).  The native smoke test at the bottom runs only
-- when TERRARIUM_MESHER_LIB points at a built library (luajit); CI runs
-- the wiring checks without it, and the expectations branch on it.
package.path = "./?.lua;./?/init.lua;" .. package.path
love = love or require("tests.love_stub")

local Loader = require("src.mods.Loader")
local Manifest = require("src.mods.Manifest")
local NativeMesher = require("src.mods.NativeMesher")
local Runtime = require("src.mods.Runtime")

local savedEvents, savedHooks = Runtime.events, Runtime.hooks

local S = require("tests.harness").suite("mod native mesher (mesh permission)")
local check = S.check

-- The native smoke path runs only when TERRARIUM_MESHER_LIB points at a
-- built library (luajit); CI runs the wiring checks without it.  The
-- expectations below branch on it, so both modes assert the same wiring.
local libPath = os.getenv("TERRARIUM_MESHER_LIB")
local ffiOk, ffi = pcall(require, "ffi")
local haveLib = false
if libPath and libPath ~= "" and ffiOk then
  local probe = io.open(libPath, "rb")
  if probe then probe:close() haveLib = true end
end

-- ------- the permission vocabulary
check(Manifest.PERMISSIONS.mesh == true, "mesh is a known permission")
check(Manifest.PERMISSIONS.compute == true, "compute still known (untouched)")
local validated = Manifest.validate({
  id = "meshmod", name = "meshmod", version = "1.0.0", entry = "main.lua",
  permissions = { "mesh" },
}, "test")
check(validated.permissionSet.mesh == true,
  "a manifest declaring mesh gets permissionSet.mesh")
local badOk = pcall(Manifest.validate, {
  id = "badmod", name = "badmod", version = "1.0.0", entry = "main.lua",
  api = 2, permissions = { "mesher" },
}, "test")
check(not badOk, "a near-miss permission name is still rejected")

-- ------- the engine module, with or without a library in this process
check(NativeMesher.VERSION == "0.2.0", "binding targets crate 0.2.0")
if haveLib then
  check(NativeMesher.install() == true,
    "install() loads " .. libPath)
  check(NativeMesher.available() == true, "available() is true with library")
  check(NativeMesher.version() == "0.2.0", "version() is 0.2.0")
  check(NativeMesher.loadError() == nil, "loadError() is nil with library")
else
  check(NativeMesher.install() == false,
    "install() is false with no library (no crash)")
  check(NativeMesher.available() == false, "available() is false with no library")
  check(NativeMesher.version() == nil, "version() is nil with no library")
  local shortErr = NativeMesher.loadError()
  check(type(shortErr) == "string" and not shortErr:find(";", 1, true),
    "loadError() is a short message with no path detail")
  check(type(NativeMesher.loadDetail()) == "string"
    and NativeMesher.loadDetail():find("looked in", 1, true),
    "loadDetail() keeps the full detail engine-side")
end
local api = NativeMesher.api
for _, name in ipairs({
  "available", "version", "loadError", "terrainInto", "wallsInto",
  "waterInto", "roofsInto", "quadsInto", "fillQuadIndices", "maxQuads",
  "maxWallQuads", "maxRoofQuads", "maxWaterQuads", "setThreads",
  "numThreads", "resolveChunk",
}) do
  check(type(api[name]) == "function", "api exposes " .. name)
end
local rcBad, rcBadErr = api.resolveChunk(nil)
check(rcBad == nil and type(rcBadErr) == "string",
  "resolveChunk(nil) fails soft (nil, err)")
local rcBad2, rcBadErr2 = api.resolveChunk({})
check(rcBad2 == nil and type(rcBadErr2) == "string",
  "resolveChunk({}) fails soft (nil, err)")
local rcBad3, rcBadErr3 = api.resolveChunk({
  map = { tileAt = function() return 44 end,
          isGrassCell = function() return false end },
  S = { shapeAt = {}, tileAt = {} }, tw = 1, th = 1, r = 0,
  waterShore = { heightAt = function() return 0 end,
                 bedAt = function() return -6 end },
})
check(rcBad3 == nil and type(rcBadErr3) == "string",
  "resolveChunk without map.tileset fails soft (nil, err)")
local nq, qerr = api.terrainInto({ 44 }, { 0 }, nil, 1, 1, nil, nil, nil)
if haveLib then
  check(nq == 1 and qerr == 0,
    "terrainInto on a flat 1x1 grid emits 1 quad, 0 skipped, with library")
else
  check(nq == nil and type(qerr) == "string",
    "terrainInto fails soft (nil, err) with no library")
end

-- ------- the Loader facade, end to end over an injected filesystem
local function memfs(files)
  return {
    read = function(path) return files[path] end,
    getInfo = function(path)
      if files[path] then return { type = "file" } end
      local prefix = path .. "/"
      for key in pairs(files) do
        if key:sub(1, #prefix) == prefix then return { type = "directory" } end
      end
      return nil
    end,
    load = function(path)
      if not files[path] then return nil, "no file: " .. path end
      return load(files[path], path)
    end,
    getDirectoryItems = function(path)
      local seen, items = {}, {}
      local prefix = path .. "/"
      for key in pairs(files) do
        if key:sub(1, #prefix) == prefix then
          local child = key:sub(#prefix + 1):match("^[^/]+")
          if child and not seen[child] then
            seen[child] = true
            items[#items + 1] = child
          end
        end
      end
      table.sort(items)
      return items
    end,
  }
end

local files = {
  ["mods/withmesh/manifest.json"] = [[{"id":"withmesh","name":"withmesh","version":"1.0.0","entry":"main.lua","permissions":["mesh"]}]],
  ["mods/withmesh/main.lua"] = [[
return function(mod)
  local probe = {}
  probe.available = mod.mesher:available()
  probe.version = mod.mesher:version()
  probe.loadError = mod.mesher:loadError()
  local ok, r1, r2 = pcall(function() return mod.mesher:terrainInto({ 44 }, { 0 }, nil, 1, 1, nil, nil, nil) end)
  probe.callOk = ok
  probe.callQuads = r1
  probe.callErr = r2
  local okR, rR1, rR2 = pcall(function() return mod.mesher:resolveChunk(nil) end)
  probe.resolveNil = (okR and rR1 == nil and type(rR2) == "string") and "soft" or "BAD"
  mod.content.pokemon:register("MESHER_WITH", { name = ("a=%s v=%s e=%s call=%s q=%s rc=%s"):format(
    tostring(probe.available), tostring(probe.version),
    tostring(probe.loadError), tostring(probe.callOk), tostring(probe.callQuads),
    tostring(probe.resolveNil)) })
end
]],
  ["mods/withoutmesh/manifest.json"] = [[{"id":"withoutmesh","name":"withoutmesh","version":"1.0.0","entry":"main.lua"}]],
  ["mods/withoutmesh/main.lua"] = [[
return function(mod)
  local probe = {}
  probe.available = mod.mesher:available()
  probe.version = mod.mesher:version()
  probe.loadError = mod.mesher:loadError()
  local ok, err = pcall(function() return mod.mesher:terrainInto({ 44 }, { 0 }, nil, 1, 1, nil, nil, nil) end)
  probe.refused = (not ok) and tostring(err):find('"mesh" permission', 1, true) ~= nil
  local okR, errR = pcall(function() return mod.mesher:resolveChunk({}) end)
  probe.resolveRefused = (not okR) and tostring(errR):find('"mesh" permission', 1, true) ~= nil
  mod.content.pokemon:register("MESHER_WITHOUT", { name = ("a=%s v=%s e=%s refused=%s rcrefused=%s"):format(
    tostring(probe.available), tostring(probe.version),
    tostring(probe.loadError), tostring(probe.refused),
    tostring(probe.resolveRefused)) })
end
]],
}
local data = { pokemon = {} }
local loader = Loader.new({ fs = memfs(files) })
check(loader:load(data) == true, "headless load succeeds with injected fs")
local withName = data.pokemon.MESHER_WITH and data.pokemon.MESHER_WITH.name or ""
if haveLib then
  check(withName:find("a=true", 1, true) ~= nil,
    "permissioned mod sees available() == true with library")
  check(withName:find("v=0.2.0", 1, true) ~= nil,
    "permissioned mod sees version() == 0.2.0 with library")
  check(withName:find("e=nil", 1, true) ~= nil,
    "permissioned mod sees loadError() == nil with library")
  check(withName:find("call=true q=1", 1, true) ~= nil,
    "permissioned mod call succeeds (1 quad) with library")
else
  check(withName:find("a=false", 1, true) ~= nil,
    "permissioned mod sees available() == false with no library")
  check(withName:find("v=nil", 1, true) ~= nil,
    "permissioned mod sees version() == nil with no library")
  check(withName:find("e=libterrarium_mesher 0.2.0 not found", 1, true) ~= nil,
    "permissioned mod gets the short loadError, no paths")
  check(withName:find("call=true q=nil", 1, true) ~= nil,
    "permissioned mod call fails soft (nil, err), not a permission error")
end
local withoutName = data.pokemon.MESHER_WITHOUT
  and data.pokemon.MESHER_WITHOUT.name or ""
check(withoutName:find("a=false", 1, true) ~= nil,
  "unpermissioned mod sees available() == false")
check(withoutName:find("v=nil", 1, true) ~= nil,
  "unpermissioned mod sees version() == nil")
check(withoutName:find("e=nil", 1, true) ~= nil,
  "unpermissioned mod sees loadError() == nil (no path leak)")
check(withoutName:find("refused=true", 1, true) ~= nil,
  "unpermissioned mod call refuses naming the mesh permission")
check(withName:find("rc=soft", 1, true) ~= nil,
  "permissioned mod resolveChunk(nil) fails soft through the Loader")
check(withoutName:find("rcrefused=true", 1, true) ~= nil,
  "unpermissioned mod resolveChunk refuses naming the mesh permission")

-- ------- native smoke test (only with a real library)
if haveLib then
  check(NativeMesher.api.maxQuads(2, 2) == 4, "maxQuads(2,2) == 4")
  local tiles = { 44, 44, 44, 44 }
  local heights = { 0, 0, 0, 0 }
  local verts = ffi.new("float[?]", 4 * 24)
  local idx = ffi.new("uint32_t[?]", 4 * 6)
  local nQuads, nSkipped = NativeMesher.api.terrainInto(
    tiles, heights, nil, 2, 2, nil, verts, idx)
  check(nQuads == 4 and nSkipped == 0,
    "terrainInto on a flat 2x2 grid emits 4 quads, 0 skipped")
  check(verts[0] == 0 and verts[1] == 0 and verts[2] == 0,
    "first terrain vertex sits at the origin (flat grid)")
  local filled = NativeMesher.api.fillQuadIndices(
    2, ffi.new("uint32_t[?]", 2 * 6))
  check(filled[0] == 0 and filled[1] == 1 and filled[2] == 2
    and filled[3] == 0 and filled[4] == 2 and filled[5] == 3
    and filled[6] == 4 and filled[11] == 7,
    "fillQuadIndices writes 0,1,2,0,2,3 per quad")
  check(NativeMesher.api.setThreads(1) == true, "setThreads(1) ok")
  check(NativeMesher.api.numThreads() == 1, "numThreads() == 1 after setThreads(1)")
  local badQ, badErr = NativeMesher.api.terrainInto(
    { 44 }, { 0 }, nil, 0, 2, nil, nil, nil)
  check(badQ == nil and type(badErr) == "string",
    "terrainInto rejects width 0")
  local k11 = (0 + 64) * 4096 + (0 + 64)
  local spec = {
    map = { tileAt = function() return 44 end,
            isGrassCell = function() return false end,
            tileset = { tilesPerRow = 16, imageWidth = 128,
                        imageHeight = 48 } },
    S = { shapeAt = { [k11] = { class = "ground", art = "flat", h = 0 } },
          tileAt = { [k11] = 44 }, skip = {}, covered = {}, runs = {},
          ground = {}, outdoor = true, hideBareRing = false, voidTile = 3 },
    tw = 1, th = 1, r = 0, isUrban = false, isBeach = false,
    waterShore = { heightAt = function() return 0 end,
                   bedAt = function() return -6 end, DEEP = 6,
                   spans = {}, SPAN = { class = "ground", art = "flat", h = 0 },
                   shore = {}, clear = {} },
    grassBaseShade = 0.72, waterBase = -2, tick = function() end, masks = nil,
  }
  local blocks, rcErr = NativeMesher.api.resolveChunk(spec)
  check(blocks ~= nil, "resolveChunk on a flat 1x1 grid returns blocks: "
    .. tostring(rcErr))
  if blocks then
    local total = 0
    for _, b in ipairs(blocks) do total = total + b.n end
    check(total == 1, "resolveChunk on a flat 1x1 grid emits exactly 1 quad")
    local blocks2 = NativeMesher.api.resolveChunk(spec)
    local total2 = 0
    for _, b in ipairs(blocks2 or {}) do total2 = total2 + b.n end
    check(total2 == total, "resolveChunk is deterministic on repeat")
  end
else
  check(true, "native smoke skipped (set TERRARIUM_MESHER_LIB to run)")
end

Runtime.install(savedEvents, savedHooks)

S.finish()
