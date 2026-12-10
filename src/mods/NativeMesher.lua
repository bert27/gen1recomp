-- Load libterrarium_mesher from next to the exe and expose its tm_* passes
-- to permissioned mods as a curated, data-only facade (mod.mesher).
--
-- A1-bis: the binding is engine Lua with FFI, reusing the tested loader
-- from the TERRARIUM mod (native/terrarium_mesher/lua/terrarium_mesher.lua
-- in bert27/pokemon3d).  No new compiled code, no luaopen_* in Rust: the
-- tm_* core (v0.2.0) is untouched, and this module is the only place that
-- ever sees ffi, cdata or raw pointers -- exactly the Gen1Tls / ShaderFX
-- precedent (src/net/Gen1Tls.lua, src/render/ShaderFX.lua).
--
-- Mods can't require("ffi") under the sandbox, so they can't load the
-- library themselves even when it's sitting right there.  We do it here,
-- before any mod runs (main.lua, next to Gen1Tls.install()).  The Loader
-- then binds the facade in _api behind the "mesh" permission in
-- manifest.json; without it, mod.mesher answers available() == false and
-- every call names the missing permission, the way mod.steps/mod.job do.
--
-- Contract (see docs/terrarium-mesher.md for the full text):
--   * inputs are LÖVE ByteData (zero-copy via Data:getFFIPointer) or plain
--     Lua tables (copied to cdata here, inside the engine); outputs are
--     ByteData the caller preallocates and reuses, or nil to auto-allocate
--     (counting call first for walls/water/roofs, exact size, no waste).
--   * the facade only ever receives / returns numbers, strings, tables and
--     ByteData.  It never leaks ffi, cdata, pointers or paths to a mod.
--   * every pass returns nQuads[, nSkipped] or nil, err.  A missing library
--     is not a crash: available() is false and the mod keeps its Lua path.
--   * the mesh itself (newMesh / setVertices / setVertexMap / draw) stays
--     in the main thread, in the mod, as before; Rust only produces vertices.
--   * B2 (workers) is NOT covered: a binding registered here is not visible
--     inside mod.job workers (fresh state, same sandbox); see job_worker.lua.

local NativeMesher = {}

NativeMesher.VERSION = "0.2.0"

-- ffi is captured ONCE, here, at module load (engine state, real caller).
-- It must never be required lazily inside a function a mod can invoke:
-- the Loader's global require interposition denies require("ffi") for any
-- call chain that passes through mod code (Sandbox.moduleDenial), even
-- when the function itself lives in the engine.  A lazy require would
-- make the whole facade report "no ffi" exactly when a mod calls it.
local ffiOk, ffi = pcall(require, "ffi")
if not ffiOk or type(ffi) ~= "table" then ffi = nil end

-- Where the library may sit, most specific first.  Mirrors ShaderFX's
-- sourceDirs/libCandidates shape; the extra ".. /MacOS" step covers the
-- fused macOS .app, where getSourceBaseDirectory() is Contents/Resources
-- and the .dylib ships next to the executable in Contents/MacOS.
local function libNames()
  local osName = (love and love.system and love.system.getOS
    and love.system.getOS()) or ""
  if osName == "Windows" then return { "terrarium_mesher.dll" } end
  if osName == "OS X" then
    return { "libterrarium_mesher.dylib", "terrarium_mesher.dylib" }
  end
  if osName == "Android" then
    -- Resolved by bare name through jniLibs, like the ShaderFX bridge.
    return { "libterrarium_mesher.so" }
  end
  if osName == "Linux" then return { "libterrarium_mesher.so" } end
  return { "terrarium_mesher.dll", "libterrarium_mesher.so",
           "libterrarium_mesher.dylib" }
end

local function sourceDirs()
  local out, seen = {}, {}
  local function add(dir)
    if type(dir) == "string" and dir ~= "" and not seen[dir] then
      seen[dir] = true
      out[#out + 1] = dir
    end
  end
  local fs = love and love.filesystem
  if fs then
    if fs.getSource then add(fs.getSource()) end
    if fs.getSourceBaseDirectory then add(fs.getSourceBaseDirectory()) end
    if fs.getWorkingDirectory then add(fs.getWorkingDirectory()) end
  end
  if type(arg) == "table" and type(arg[0]) == "string" then
    add(arg[0]:match("^(.*)[/\\]"))
  end
  add(".")
  return out
end

local function saveDir()
  if love and love.filesystem and love.filesystem.getSaveDirectory then
    local dir = love.filesystem.getSaveDirectory()
    if type(dir) == "string" and dir ~= "" then return dir end
  end
  return nil
end

local function fileReadable(path)
  local f = io.open(path, "rb")
  if not f then return false end
  f:close()
  return true
end

local function libCandidates()
  local names = libNames()
  local out = {}
  local override = os.getenv("TERRARIUM_MESHER_LIB")
  if override and override ~= "" then out[#out + 1] = override end
  local dirs, save = sourceDirs(), saveDir()
  for _, name in ipairs(names) do
    for _, dir in ipairs(dirs) do
      out[#out + 1] = dir .. "/" .. name
      out[#out + 1] = dir .. "/../MacOS/" .. name
    end
    if save then out[#out + 1] = save .. "/" .. name end
    out[#out + 1] = name
  end
  return out
end

local lib
local libError

-- Clears the memoized load result.  Tests only: lets one process retry a
-- load after pointing TERRARIUM_MESHER_LIB at a fresh build.
function NativeMesher._resetForTest()
  lib, libError = nil, nil
end

local function ensureLib()
  if lib then return lib end
  if libError then return nil, libError end
  local okFfi = ffi ~= nil
  if not okFfi then
    libError = "this build has no ffi, so the native mesher cannot load"
    return nil, libError
  end
  -- CDEF: literal copy of native/terrarium_mesher/include/terrarium_mesher.h
  -- in bert27/pokemon3d.  If the C API changes, both change together and
  -- TM_VERSION goes up.
  pcall(ffi.cdef, [[
typedef struct TmParams {
  uint32_t width;
  uint32_t height;
  float    tile_size;
  uint32_t tiles_per_row;
  float    atlas_w;
  float    atlas_h;
  float    inset;
  uint16_t default_tile;
  float    base_shade;
  uint8_t  enable_ao;
  uint8_t  _reserved[5];
  int32_t  origin_x;
  int32_t  origin_z;
} TmParams;

typedef struct TmWallFlags {
  uint8_t outdoor;
  uint8_t is_urban;
  uint8_t is_beach;
  uint8_t  _reserved[5];
} TmWallFlags;

typedef struct TmOutput {
  float   *verts;
  uint32_t n_verts;
  uint32_t cap_verts;
  uint32_t *indices;
  uint32_t n_indices;
  uint32_t cap_indices;
  uint32_t n_quads;
  uint32_t n_cells_emitted;
  uint32_t n_cells_skipped;
  int32_t  error;
} TmOutput;

const char *tm_version(void);
uint64_t tm_max_quads(uint32_t width, uint32_t height);
uint64_t tm_max_wall_quads(uint32_t width, uint32_t height, uint32_t max_bands_per_side);
uint64_t tm_max_roof_quads(uint32_t width, uint32_t height);
uint64_t tm_max_water_quads(uint32_t width, uint32_t height);
int32_t tm_fill_quad_indices(uint32_t *out, uint32_t n_quads);
int32_t tm_set_threads(uint32_t n);
uint32_t tm_num_threads(void);
int32_t tm_mesh_terrain_into(const uint16_t *tiles,
                             const float *heights,
                             const float *top_h,
                             const uint8_t *skip,
                             const TmParams *params,
                             float *verts_out,
                             uint32_t *idx_out,
                             uint32_t *n_skipped_out);
int32_t tm_mesh_terrain(const uint16_t *tiles,
                        const float *heights,
                        const float *top_h,
                        const uint8_t *skip,
                        const TmParams *params,
                        TmOutput *out);
int32_t tm_mesh_walls_into(const float *heights,
                           const float *top_h,
                           const uint16_t *tiles,
                           const uint16_t *tile_map,
                           const uint8_t *has_run,
                           const float *run_h,
                           const int32_t *run_front,
                           const int32_t *run_north,
                           const uint8_t *upright,
                           const uint16_t *shape_class,
                           const uint8_t *skip_side_wall,
                           const TmParams *params,
                           const TmWallFlags *flags,
                           float *verts_out,
                           size_t verts_cap_floats,
                           uint32_t *idx_out,
                           size_t idx_cap,
                           uint32_t *n_skipped_out);
int32_t tm_mesh_walls_into_par(const float *heights,
                               const float *top_h,
                               const uint16_t *tiles,
                               const uint16_t *tile_map,
                               const uint8_t *has_run,
                               const float *run_h,
                               const int32_t *run_front,
                               const int32_t *run_north,
                               const uint8_t *upright,
                               const uint16_t *shape_class,
                               const uint8_t *skip_side_wall,
                               const TmParams *params,
                               const TmWallFlags *flags,
                               float *verts_out,
                               size_t verts_cap_floats,
                               uint32_t *idx_out,
                               size_t idx_cap,
                               uint32_t *n_skipped_out);
int32_t tm_mesh_terrain_into_par(const uint16_t *tiles,
                                 const float *heights,
                                 const float *top_h,
                                 const uint8_t *skip,
                                 const TmParams *params,
                                 float *verts_out,
                                 uint32_t *idx_out,
                                 uint32_t *n_skipped_out);
int32_t tm_mesh_water_into(const uint8_t *water,
                           const uint8_t *bed,
                           const float *bed_h,
                           const uint16_t *bed_tile,
                           const float *bed_shade,
                           const float *heights,
                           const int32_t *shore,
                           const double *clear,
                           const uint16_t *surf_tile,
                           int32_t deep,
                           float water_base,
                           const TmParams *params,
                           float *bed_verts_out,
                           size_t bed_verts_cap_floats,
                           uint32_t *bed_idx_out,
                           size_t bed_idx_cap,
                           float *surf_verts_out,
                           size_t surf_verts_cap_floats,
                           uint32_t *surf_idx_out,
                           size_t surf_idx_cap,
                           uint32_t *n_surf_quads_out);
int32_t tm_mesh_roofs_into(const uint8_t *has_run,
                           const float *run_h,
                           const float *rise,
                           const float *extent,
                           const int32_t *front,
                           const int32_t *north,
                           const int32_t *roof_rows,
                           const uint16_t *tile_map,
                           const uint16_t *tiles,
                           const float *heights,
                           const TmParams *params,
                           float *verts_out,
                           size_t verts_cap_floats,
                           uint32_t *idx_out,
                           size_t idx_cap);
int32_t tm_mesh_quads_into(const float *corners,
                           const float *uvs,
                           const float *shades,
                           const int8_t *sky,
                           uint32_t n_quads,
                           uint8_t ground_ao,
                           float *verts_out,
                           size_t verts_cap_floats,
                           uint32_t *idx_out,
                           size_t idx_cap);
void tm_free_f32(float *ptr, size_t len, size_t cap);
void tm_free_u32(uint32_t *ptr, size_t len, size_t cap);
void tm_free_output(TmOutput *out);
]])
  -- NOTE: no ffiOf() here -- it is declared below, and ensureLib runs
  -- before that declaration executes; the module-level ffi upvalue is
  -- already in scope.
  local tried = {}
  for _, path in ipairs(libCandidates()) do
    -- A bare name goes to the system loader; a path only when a file is there.
    local bare = not path:find("[/\\]")
    if bare or fileReadable(path) then
      local ok, loaded = pcall(ffi.load, path)
      if ok and loaded then
        local vok, ver = pcall(function() return ffi.string(loaded.tm_version()) end)
        if vok and ver == NativeMesher.VERSION then
          lib = loaded
          libError = nil
          return lib
        end
        tried[#tried + 1] = path .. " (version "
          .. tostring(ver) .. ", expected " .. NativeMesher.VERSION .. ")"
      else
        tried[#tried + 1] = path .. " (" .. tostring(loaded) .. ")"
      end
    else
      tried[#tried + 1] = path
    end
  end
  libError = "libterrarium_mesher " .. NativeMesher.VERSION .. " not found"
  if #tried > 0 then
    libError = libError .. "; looked in " .. table.concat(tried, ", ")
  end
  return nil, libError
end

-- Load at boot (main.lua, next to Gen1Tls.install, before any mod runs).
-- true = the library is loaded and version-checked; false = no library, no
-- FFI, or a version mismatch: the game goes on, mods keep their Lua mesher.
function NativeMesher.install()
  local ok = ensureLib()
  return ok ~= nil
end

function NativeMesher.available()
  return ensureLib() ~= nil
end

function NativeMesher.version()
  local okLib = ensureLib()
  if not okLib then return nil end
  local ok, ver = pcall(function()
    return ffi.string(okLib.tm_version())
  end)
  if not ok then return nil end
  return ver
end

function NativeMesher.loadError()
  local _, err = ensureLib()
  if not err then return nil end
  -- Short message only: the full detail names filesystem paths the
  -- sandbox hides from mods, so it stays engine-side (loadDetail).
  return err:match("^[^;]+")
end

-- Full load failure, candidate paths included.  Engine-side diagnostics
-- only; never handed to a mod (see loadError).
function NativeMesher.loadDetail()
  local _, err = ensureLib()
  return err
end

-- ---------------------------------------------------------------------------
-- Validation helpers.  Everything a mod hands us is untrusted: sizes are
-- checked against the grid before any pointer is dereferenced, and the
-- Rust side re-checks dims/caps (TM_ERR_DIMS / TM_ERR_SMALL_BUFFER).
-- ---------------------------------------------------------------------------

local MAX_CELLS = 16 * 1024 * 1024 -- tm MAX_CELLS; w*h above it is rejected

local function checkDims(w, h)
  if type(w) ~= "number" or type(h) ~= "number" then
    return nil, "width/height must be numbers"
  end
  if math.floor(w) ~= w or math.floor(h) ~= h or w < 1 or h < 1 then
    return nil, "width/height must be positive integers"
  end
  if w * h > MAX_CELLS then
    return nil, "grid too large (w*h exceeds MAX_CELLS)"
  end
  return true
end

local function ffiOf()
  return ffi
end

-- ByteData-like: a LÖVE Data object (getSize + getFFIPointer).  A mod can
-- only produce these through love.data / love.graphics, never a raw pointer.
local function isByteData(v)
  return type(v) == "userdata"
    and type(v.getSize) == "function"
    and type(v.getFFIPointer) == "function"
end

local function dataSize(v)
  local ok, size = pcall(v.getSize, v)
  if not ok or type(size) ~= "number" then return nil end
  return size
end

local function dataPtr(v, ctype)
  local ffi = ffiOf()
  local ok, ptr = pcall(v.getFFIPointer, v)
  if not ok or ptr == nil then return nil end
  return ffi.cast(ctype .. " *", ptr)
end

-- One input array: ByteData (zero-copy), plain Lua table (copied here),
-- cdata pointer (engine-internal callers / tests only -- a mod can never
-- produce one), or nil where the C API accepts NULL.  Returns the pointer
-- (or nil) plus an error string.
local function toPtr(v, ctype, n, elemBytes, allowNil)
  if v == nil then
    if allowNil then return nil end
    return nil, "missing input array"
  end
  local ffi = ffiOf()
  if isByteData(v) then
    local size = dataSize(v)
    if not size or size < n * elemBytes then
      return nil, "ByteData too small (need " .. (n * elemBytes) .. " bytes)"
    end
    local ptr = dataPtr(v, ctype)
    if not ptr then return nil, "ByteData has no FFI pointer" end
    return ptr
  end
  if type(v) == "table" then
    if #v < n then
      return nil, "input table too short (need " .. n .. " elements)"
    end
    local c = ffi.new(ctype .. "[?]", n)
    for i = 1, n do c[i - 1] = v[i] end
    return c
  end
  if type(v) == "cdata" then return v end
  return nil, "input must be ByteData, a table, or nil"
end

-- One output buffer: ByteData the caller preallocated (checked for size),
-- cdata (engine-internal / tests), or nil to auto-allocate a fresh
-- ByteData through love.data (falling back to cdata with no love).
-- Returns pointer, capacity in elements, and the object to hand back when
-- the facade auto-allocated it (nil when caller-provided).
local function outBuf(v, nElems, elemBytes, ctype)
  local ffi = ffiOf()
  if v == nil then
    if love and love.data and love.data.newByteData then
      local ok, bd = pcall(love.data.newByteData, nElems * elemBytes)
      if ok and bd then return dataPtr(bd, ctype), nElems, bd end
    end
    -- No love.data (headless / tests): a cdata buffer.  It is returned as
    -- the third value so the caller can read it back.
    local buf = ffi.new(ctype .. "[?]", nElems)
    return buf, nElems, buf
  end
  if isByteData(v) then
    local size = dataSize(v)
    if not size or size < nElems * elemBytes then
      return nil, 0, nil, "output ByteData too small (need "
        .. (nElems * elemBytes) .. " bytes)"
    end
    return dataPtr(v, ctype), math.floor(size / elemBytes), nil
  end
  if type(v) == "cdata" then
    return v, tonumber(ffi.sizeof(v)) / elemBytes, nil
  end
  return nil, 0, nil, "output must be ByteData or nil"
end

local function makeParams(w, h, opts)
  local ffi = ffiOf()
  opts = opts or {}
  local p = ffi.new("TmParams")
  p.width = w
  p.height = h
  p.tile_size = opts.tileSize or 8.0
  p.tiles_per_row = opts.perRow or 16
  p.atlas_w = opts.atlasW or 128.0
  p.atlas_h = opts.atlasH or 48.0
  p.inset = opts.inset or 0.02
  p.default_tile = opts.defaultTile or 44
  p.base_shade = opts.baseShade or 1.0
  p.enable_ao = (opts.enableAO == false) and 0 or 1
  p.origin_x = opts.originX or 0
  p.origin_z = opts.originZ or 0
  return p
end

local function makeWallFlags(inp)
  local ffi = ffiOf()
  local f = ffi.new("TmWallFlags")
  f.outdoor = inp.outdoor and 1 or 0
  f.is_urban = inp.isUrban and 1 or 0
  f.is_beach = inp.isBeach and 1 or 0
  return f
end

local function checkLib()
  local okLib, err = ensureLib()
  if not okLib then return nil, err end
  return okLib
end

-- ---------------------------------------------------------------------------
-- Passes.  Signatures mirror the mod-side loader (same names, same order),
-- with ByteData in place of cdata.  Each returns nQuads[, nSkipped] plus
-- the output buffers (caller-provided or auto-allocated, same objects).
-- ---------------------------------------------------------------------------

-- Argument order mirrors the mod-side loader exactly
-- (tiles, heights, skip, w, h, opts, vertsOut, idxOut, topH), so the hook
-- can swap backends without reordering calls and the existing harnesses
-- run against this facade unchanged.
local function terrainInto(tiles, heights, skip, w, h, opts,
                           vertsOut, idxOut, topH)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  local ok, derr = checkDims(w, h)
  if not ok then return nil, derr end
  local n = w * h
  local maxQ = tonumber(okLib.tm_max_quads(w, h))
  local cTiles, e1 = toPtr(tiles, "uint16_t", n, 2, false)
  if not cTiles then return nil, e1 end
  local cHeights, e2 = toPtr(heights, "float", n, 4, false)
  if not cHeights then return nil, e2 end
  local cTopH, e3 = toPtr(topH, "float", n, 4, true)
  if e3 then return nil, e3 end
  local cSkip, e4 = toPtr(skip, "uint8_t", n, 1, true)
  if e4 then return nil, e4 end
  local ffi = ffiOf()
  local vPtr, vCap, vObj, e5 = outBuf(vertsOut, maxQ * 24, 4, "float")
  if not vPtr then return nil, e5 end
  if vCap < maxQ * 24 then
    return nil, "verts output too small (need " .. (maxQ * 24) .. " floats)"
  end
  local iPtr, iCap, iObj, e6 = outBuf(idxOut, maxQ * 6, 4, "uint32_t")
  if not iPtr then return nil, e6 end
  if iCap < maxQ * 6 then
    return nil, "index output too small (need " .. (maxQ * 6) .. " uint32)"
  end
  local params = makeParams(w, h, opts)
  local nSkipped = ffi.new("uint32_t[1]")
  local rc = okLib.tm_mesh_terrain_into(
    cTiles, cHeights, cTopH, cSkip, params, vPtr, iPtr, nSkipped)
  if rc < 0 then
    return nil, ("tm_mesh_terrain_into returned %d"):format(rc)
  end
  return rc, tonumber(nSkipped[0]), vertsOut or vObj, idxOut or iObj
end

local function wallsInto(inp, w, h, vertsOut, idxOut)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  local ok, derr = checkDims(w, h)
  if not ok then return nil, derr end
  if type(inp) ~= "table" then return nil, "walls input must be a table" end
  local n = w * h
  local function conv(v, ctype, elemBytes, allowNil)
    local ptr, e = toPtr(v, ctype, n, elemBytes, allowNil)
    if e then return nil, e end
    return ptr
  end
  local cHeights, e1 = conv(inp.heights, "float", 4, false)
  if not cHeights then return nil, e1 end
  local cTopH, e2 = conv(inp.topH, "float", 4, true)
  if e2 then return nil, e2 end
  local cTiles, e3 = conv(inp.tiles, "uint16_t", 2, true)
  if e3 then return nil, e3 end
  local cTileMap, e4 = conv(inp.tileMap, "uint16_t", 2, true)
  if e4 then return nil, e4 end
  local cHasRun, e5 = conv(inp.hasRun, "uint8_t", 1, true)
  if e5 then return nil, e5 end
  local cRunH, e6 = conv(inp.runH, "float", 4, true)
  if e6 then return nil, e6 end
  local cRunFront, e7 = conv(inp.runFront, "int32_t", 4, true)
  if e7 then return nil, e7 end
  local cRunNorth, e8 = conv(inp.runNorth, "int32_t", 4, true)
  if e8 then return nil, e8 end
  local cUpright, e9 = conv(inp.upright, "uint8_t", 1, true)
  if e9 then return nil, e9 end
  local cShapeClass, e10 = conv(inp.shapeClass, "uint16_t", 2, true)
  if e10 then return nil, e10 end
  local cSkip, e11 = conv(inp.skipSideWall, "uint8_t", 1, true)
  if e11 then return nil, e11 end
  local ffi = ffiOf()
  local params = makeParams(w, h, inp)
  local flags = makeWallFlags(inp)
  local nSkipped = ffi.new("uint32_t[1]")
  local vPtr, vCap, vObj, iPtr, iCap, iObj
  if vertsOut == nil or idxOut == nil then
    -- Counting call: exact size, then one filling call.
    local rc = okLib.tm_mesh_walls_into(
      cHeights, cTopH, cTiles, cTileMap, cHasRun, cRunH, cRunFront, cRunNorth,
      cUpright, cShapeClass, cSkip, params, flags,
      nil, 0, nil, 0, nSkipped)
    if rc < 0 then
      return nil, ("tm_mesh_walls_into (count) returned %d"):format(rc)
    end
    vPtr, vCap, vObj = outBuf(nil, rc * 24, 4, "float")
    iPtr, iCap, iObj = outBuf(nil, rc * 6, 4, "uint32_t")
  else
    local e12
    -- outBuf with nElems 0 only validates the object; the true capacity
    -- comes back as the second return (sizeof for cdata, size for ByteData).
    vPtr, vCap, vObj, e12 = outBuf(vertsOut, 0, 4, "float")
    if not vPtr then return nil, e12 end
    iPtr, iCap, iObj, e12 = outBuf(idxOut, 0, 4, "uint32_t")
    if not iPtr then return nil, e12 end
  end
  local rc = okLib.tm_mesh_walls_into(
    cHeights, cTopH, cTiles, cTileMap, cHasRun, cRunH, cRunFront, cRunNorth,
    cUpright, cShapeClass, cSkip, params, flags,
    vPtr, vCap, iPtr, iCap, nSkipped)
  if rc < 0 then
    return nil, ("tm_mesh_walls_into returned %d"):format(rc)
  end
  return rc, tonumber(nSkipped[0]), vertsOut or vObj, idxOut or iObj
end

local function waterInto(inp, w, h, opts, bedVertsOut, bedIdxOut,
                         surfVertsOut, surfIdxOut)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  local ok, derr = checkDims(w, h)
  if not ok then return nil, derr end
  if type(inp) ~= "table" then return nil, "water input must be a table" end
  local n = w * h
  local ffi = ffiOf()
  local function conv(v, ctype, elemBytes, allowNil)
    local ptr, e = toPtr(v, ctype, n, elemBytes, allowNil)
    if e then return nil, e end
    return ptr
  end
  local cWater, e1 = conv(inp.water, "uint8_t", 1, false)
  if not cWater then return nil, e1 end
  local cBed, e2 = conv(inp.bed, "uint8_t", 1, true)
  if e2 then return nil, e2 end
  local cBedH, e3 = conv(inp.bedH, "float", 4, true)
  if e3 then return nil, e3 end
  local cBedTile, e4 = conv(inp.bedTile, "uint16_t", 2, true)
  if e4 then return nil, e4 end
  local cBedShade, e5 = conv(inp.bedShade, "float", 4, true)
  if e5 then return nil, e5 end
  local cHeights, e6 = conv(inp.heights, "float", 4, true)
  if e6 then return nil, e6 end
  local cSurfTile, e7 = conv(inp.surfTile, "uint16_t", 2, true)
  if e7 then return nil, e7 end
  -- shore: nil -> TM_SHORE_NONE (i32::MIN); clear: nil -> NaN.
  local cShore = ffi.new("int32_t[?]", n)
  for i = 1, n do
    local v = inp.shore and inp.shore[i] or nil
    cShore[i - 1] = (v == nil) and -2147483648 or v
  end
  local cClear = ffi.new("double[?]", n)
  for i = 1, n do
    local v = inp.clear and inp.clear[i] or nil
    cClear[i - 1] = (v == nil) and (0 / 0) or v
  end
  local params = makeParams(w, h, opts)
  local nSurf = ffi.new("uint32_t[1]")
  local bvPtr, bvCap, bvObj, biPtr, biCap, biObj
  local svPtr, svCap, svObj, siPtr, siCap, siObj
  if bedVertsOut == nil or bedIdxOut == nil
      or surfVertsOut == nil or surfIdxOut == nil then
    local rc = okLib.tm_mesh_water_into(
      cWater, cBed, cBedH, cBedTile, cBedShade, cHeights, cShore, cClear,
      cSurfTile, inp.deep or 6, inp.waterBase or -2, params,
      nil, 0, nil, 0, nil, 0, nil, 0, nSurf)
    if rc < 0 then
      return nil, ("tm_mesh_water_into (count) returned %d"):format(rc)
    end
    bvPtr, bvCap, bvObj = outBuf(nil, rc * 24, 4, "float")
    biPtr, biCap, biObj = outBuf(nil, rc * 6, 4, "uint32_t")
    svPtr, svCap, svObj = outBuf(nil, tonumber(nSurf[0]) * 24, 4, "float")
    siPtr, siCap, siObj = outBuf(nil, tonumber(nSurf[0]) * 6, 4, "uint32_t")
  else
    local e8
    bvPtr, bvCap, bvObj, e8 = outBuf(bedVertsOut, 0, 4, "float")
    if not bvPtr then return nil, e8 end
    biPtr, biCap, biObj, e8 = outBuf(bedIdxOut, 0, 4, "uint32_t")
    if not biPtr then return nil, e8 end
    svPtr, svCap, svObj, e8 = outBuf(surfVertsOut, 0, 4, "float")
    if not svPtr then return nil, e8 end
    siPtr, siCap, siObj, e8 = outBuf(surfIdxOut, 0, 4, "uint32_t")
    if not siPtr then return nil, e8 end
  end
  local rc = okLib.tm_mesh_water_into(
    cWater, cBed, cBedH, cBedTile, cBedShade, cHeights, cShore, cClear,
    cSurfTile, inp.deep or 6, inp.waterBase or -2, params,
    bvPtr, bvCap, biPtr, biCap, svPtr, svCap, siPtr, siCap, nSurf)
  if rc < 0 then
    return nil, ("tm_mesh_water_into returned %d"):format(rc)
  end
  return rc, tonumber(nSurf[0]),
    bedVertsOut or bvObj, bedIdxOut or biObj,
    surfVertsOut or svObj, surfIdxOut or siObj
end

local function roofsInto(inp, w, h, opts, vertsOut, idxOut)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  local ok, derr = checkDims(w, h)
  if not ok then return nil, derr end
  if type(inp) ~= "table" then return nil, "roofs input must be a table" end
  local n = w * h
  local ffi = ffiOf()
  local function conv(v, ctype, elemBytes, allowNil)
    local ptr, e = toPtr(v, ctype, n, elemBytes, allowNil)
    if e then return nil, e end
    return ptr
  end
  local cHasRun, e1 = conv(inp.hasRun, "uint8_t", 1, false)
  if not cHasRun then return nil, e1 end
  local cRunH, e2 = conv(inp.runH, "float", 4, true)
  if e2 then return nil, e2 end
  local cRise, e3 = conv(inp.rise, "float", 4, true)
  if e3 then return nil, e3 end
  local cExtent, e4 = conv(inp.extent, "float", 4, true)
  if e4 then return nil, e4 end
  local cFront, e5 = conv(inp.front, "int32_t", 4, true)
  if e5 then return nil, e5 end
  local cNorth, e6 = conv(inp.north, "int32_t", 4, true)
  if e6 then return nil, e6 end
  local cRows, e7 = conv(inp.roofRows, "int32_t", 4, true)
  if e7 then return nil, e7 end
  local cTileMap, e8 = conv(inp.tileMap, "uint16_t", 2, true)
  if e8 then return nil, e8 end
  local cTiles, e9 = conv(inp.tiles, "uint16_t", 2, true)
  if e9 then return nil, e9 end
  local cHeights, e10 = conv(inp.heights, "float", 4, true)
  if e10 then return nil, e10 end
  local params = makeParams(w, h, opts)
  local vPtr, vCap, vObj, iPtr, iCap, iObj
  if vertsOut == nil or idxOut == nil then
    local rc = okLib.tm_mesh_roofs_into(
      cHasRun, cRunH, cRise, cExtent, cFront, cNorth, cRows,
      cTileMap, cTiles, cHeights, params, nil, 0, nil, 0)
    if rc < 0 then
      return nil, ("tm_mesh_roofs_into (count) returned %d"):format(rc)
    end
    vPtr, vCap, vObj = outBuf(nil, rc * 24, 4, "float")
    iPtr, iCap, iObj = outBuf(nil, rc * 6, 4, "uint32_t")
  else
    local e11
    vPtr, vCap, vObj, e11 = outBuf(vertsOut, 0, 4, "float")
    if not vPtr then return nil, e11 end
    iPtr, iCap, iObj, e11 = outBuf(idxOut, 0, 4, "uint32_t")
    if not iPtr then return nil, e11 end
  end
  local rc = okLib.tm_mesh_roofs_into(
    cHasRun, cRunH, cRise, cExtent, cFront, cNorth, cRows,
    cTileMap, cTiles, cHeights, params,
    vPtr, vCap, iPtr, iCap)
  if rc < 0 then
    return nil, ("tm_mesh_roofs_into returned %d"):format(rc)
  end
  return rc, vertsOut or vObj, idxOut or iObj
end

local function quadsInto(quads, groundAO, vertsOut, idxOut)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  if type(quads) ~= "table" then return nil, "quads must be a table" end
  local n = #quads
  if n == 0 then return 0 end
  local ffi = ffiOf()
  local corners = ffi.new("float[?]", n * 12)
  local uvs = ffi.new("float[?]", n * 8)
  local shades = ffi.new("float[?]", n * 4)
  local sky = ffi.new("int8_t[?]", n)
  for qi = 1, n do
    local q = quads[qi]
    if type(q) ~= "table" or type(q.c) ~= "table" or type(q.uv) ~= "table" then
      return nil, ("quad %d needs c and uv tables"):format(qi)
    end
    for v = 1, 4 do
      corners[(qi - 1) * 12 + (v - 1) * 3 + 0] = q.c[v][1]
      corners[(qi - 1) * 12 + (v - 1) * 3 + 1] = q.c[v][2]
      corners[(qi - 1) * 12 + (v - 1) * 3 + 2] = q.c[v][3]
      uvs[(qi - 1) * 8 + (v - 1) * 2 + 0] = q.uv[v][1]
      uvs[(qi - 1) * 8 + (v - 1) * 2 + 1] = q.uv[v][2]
      if type(q.shade) == "table" then
        shades[(qi - 1) * 4 + (v - 1)] = q.shade[v]
      else
        shades[(qi - 1) * 4 + (v - 1)] = q.shade
      end
    end
    if q.sky == nil then sky[qi - 1] = 0
    elseif q.sky then sky[qi - 1] = 1
    else sky[qi - 1] = 2 end
  end
  local vPtr, vCap, vObj, e1 = outBuf(vertsOut, n * 24, 4, "float")
  if not vPtr then return nil, e1 end
  local iPtr, iCap, iObj, e2 = outBuf(idxOut, n * 6, 4, "uint32_t")
  if not iPtr then return nil, e2 end
  local rc = okLib.tm_mesh_quads_into(
    corners, uvs, shades, sky, n, groundAO and 1 or 0,
    vPtr, vCap, iPtr, iCap)
  if rc < 0 then
    return nil, ("tm_mesh_quads_into returned %d"):format(rc)
  end
  return rc, vertsOut or vObj, idxOut or iObj
end

-- Argument order mirrors the mod-side loader (nQuads first).
local function fillQuadIndices(nQuads, idxOut)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  if type(nQuads) ~= "number" or math.floor(nQuads) ~= nQuads or nQuads < 0 then
    return nil, "nQuads must be a non-negative integer"
  end
  if nQuads == 0 then return idxOut end
  local iPtr, _, iObj, e = outBuf(idxOut, nQuads * 6, 4, "uint32_t")
  if not iPtr then return nil, e end
  local rc = okLib.tm_fill_quad_indices(iPtr, nQuads)
  if rc ~= 0 then
    return nil, ("tm_fill_quad_indices returned %d"):format(rc)
  end
  return iObj or idxOut
end

local function maxQuads(w, h)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  local ok, derr = checkDims(w, h)
  if not ok then return nil, derr end
  return tonumber(okLib.tm_max_quads(w, h))
end

local function maxWallQuads(w, h, maxBands)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  local ok, derr = checkDims(w, h)
  if not ok then return nil, derr end
  if type(maxBands) ~= "number" or math.floor(maxBands) ~= maxBands
      or maxBands < 1 then
    return nil, "maxBands must be a positive integer"
  end
  return tonumber(okLib.tm_max_wall_quads(w, h, maxBands))
end

local function maxRoofQuads(w, h)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  local ok, derr = checkDims(w, h)
  if not ok then return nil, derr end
  return tonumber(okLib.tm_max_roof_quads(w, h))
end

local function maxWaterQuads(w, h)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  local ok, derr = checkDims(w, h)
  if not ok then return nil, derr end
  return tonumber(okLib.tm_max_water_quads(w, h))
end

local function setThreads(n)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  n = n or 0
  if type(n) ~= "number" or math.floor(n) ~= n or n < 0 then
    return nil, "thread count must be a non-negative integer (0 = auto)"
  end
  local rc = okLib.tm_set_threads(n)
  if rc ~= 0 then return nil, ("tm_set_threads returned %d"):format(rc) end
  return true
end

local function numThreads()
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  return tonumber(okLib.tm_num_threads())
end

-- The public surface the Loader binds as mod.mesher (behind "mesh").
-- Plain functions; the Loader wraps them in the colon-style facade, so a
-- mod calls mod.mesher:terrainInto(...) like mod.fetch:get(...).
NativeMesher.api = {
  available = function() return NativeMesher.available() end,
  version = function() return NativeMesher.version() end,
  loadError = function() return NativeMesher.loadError() end,
  terrainInto = terrainInto,
  wallsInto = wallsInto,
  waterInto = waterInto,
  roofsInto = roofsInto,
  quadsInto = quadsInto,
  fillQuadIndices = fillQuadIndices,
  maxQuads = maxQuads,
  maxWallQuads = maxWallQuads,
  maxRoofQuads = maxRoofQuads,
  maxWaterQuads = maxWaterQuads,
  setThreads = setThreads,
  numThreads = numThreads,
}

return NativeMesher
