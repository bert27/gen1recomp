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
--   * resolveChunk(spec) runs the whole cell resolution HERE (engine Lua
--     with FFI, same loop as the mod's MeshNativePass) and returns the
--     finished geometry as fresh ByteData blocks; the mod never resolves
--     in Lua and never marshals tables for this path.
--   * the mesh itself (newMesh / setVertices / setVertexMap / draw) stays
--     in the main thread, in the mod, as before; Rust only produces vertices.
--   * B2 (workers): job_worker.lua injects this same facade as env.mesher
--     when the mod holds the "mesh" permission, so a class-E map job
--     can call mesher:resolveFlat(flat) off the main thread. Class G
--     jobs run resolveFlat directly in the pool worker.

local NativeMesher = {}

NativeMesher.VERSION = "0.3.0"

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

const char *tm_version(void);
uint64_t tm_max_quads(uint32_t width, uint32_t height);
uint64_t tm_max_wall_quads(uint32_t width, uint32_t height, uint32_t max_bands_per_side);
uint64_t tm_max_roof_quads(uint32_t width, uint32_t height);
uint64_t tm_max_water_quads(uint32_t width, uint32_t height);
int32_t tm_fill_quad_indices(uint32_t *out, uint32_t n_quads);
int32_t tm_mesh_terrain_into(const uint16_t *tiles,
                             const float *heights,
                             const float *top_h,
                             const uint8_t *skip,
                             const TmParams *params,
                             float *verts_out,
                             uint32_t *idx_out,
                             uint32_t *n_skipped_out);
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
typedef struct TmTreeTemplate {
  uint32_t v_off;
  uint32_t v_len;
  uint32_t i_off;
  uint32_t i_len;
} TmTreeTemplate;

typedef struct TmTreePlacement {
  uint32_t tpl_idx;
  uint32_t _pad;
  float    px;
  float    pz;
  float    yaw;
  float    scale;
  float    yscale;
  float    u0;
  float    v0;
  float    su;
  float    sv;
} TmTreePlacement;

int32_t tm_mesh_trees_into(const TmTreeTemplate  *templates,
                           uint32_t               n_templates,
                           const float           *tpl_verts,
                           size_t                 tpl_verts_floats,
                           const uint32_t        *tpl_indices,
                           size_t                 n_tpl_indices,
                           const TmTreePlacement *placements,
                           uint32_t               n_placements,
                           float                 *verts_out,
                           size_t                 verts_cap_floats,
                           uint8_t               *idx_out,
                           size_t                 idx_cap_bytes,
                           uint32_t              *n_verts_out,
                           uint32_t              *n_idx_out);
int32_t tm_scan_chunk_bounds(const uint8_t *verts_bytes,
                             size_t         len_bytes,
                             uint32_t       n_quads,
                             float          pad,
                             float         *out_bounds);
typedef struct TmBoneTrack {
  int32_t  parent;
  int32_t  _pad;
  double   default_trs[9];
  uint32_t comp_off[9];
  uint32_t comp_len[9];
} TmBoneTrack;

int32_t tm_eval_pose_bind(const TmBoneTrack *bones,
                          uint32_t           n_bones,
                          const double      *track_values,
                          size_t             n_track_values,
                          int32_t            frame_a,
                          int32_t            frame_b,
                          double             alpha,
                          double             move_break,
                          double             rot_break,
                          double            *draw_out,
                          double            *pivot_out,
                          size_t             out_cap_doubles,
                          uint32_t          *static_count_out,
                          uint32_t          *interp_count_out);
int32_t tm_skin_part_verts(uint32_t       n_verts,
                           const double  *pos,
                           const double  *nrm,
                           const int32_t *skin,
                           const double  *draw_mats,
                           const double  *pivot_mats,
                           uint32_t       n_bones,
                           const uint8_t *hidden,
                           double         root,
                           uint8_t        skip_norm,
                           float         *vdata_out,
                           uint8_t       *vis_out);
int32_t tm_frustum_cull_aabbs(uint32_t       n_chunks,
                              const double  *aabbs,
                              const double  *planes,
                              const double  *box_bounds,
                              double         ox,
                              double         oy,
                              double         oz,
                              double         margin,
                              double         y_min,
                              uint8_t       *flags_out);
int32_t tm_pack_instance_matrices(uint32_t       n,
                                  const double  *mats_row_major,
                                  float         *verts_out);
int32_t tm_shuffle_columns(const uint8_t *src,
                           uint32_t       len,
                           uint32_t       stride,
                           uint32_t       inverse,
                           uint8_t       *out,
                           uint32_t       out_len);
/* Lotes de dibujo (aditivo, sin subir version: ver
 * native/terrarium_mesher/src/draw_batch.rs en pokemon3d).
 * Entrada/salida de 32 B: 8 x uint32. */
typedef struct TmDrawEntry {
  uint32_t mesh_id; uint32_t texture_id;
  uint32_t first; uint32_t count;
  uint32_t instances; uint32_t model_id;
  uint32_t reserved0; uint32_t reserved1;
} TmDrawEntry;
typedef struct TmDrawOut {
  uint32_t entry; uint32_t first;
  uint32_t count; uint32_t instances;
  uint32_t flags; uint32_t texture_id;
  uint32_t model_id; uint32_t merged;
} TmDrawOut;
int32_t tm_draw_batch_compact(const TmDrawEntry *entries,
                              uint32_t n_entries,
                              const uint8_t *visible,
                              uint32_t visible_len,
                              uint32_t flags,
                              uint32_t override_texture_id,
                              TmDrawOut *out,
                              uint32_t out_cap,
                              uint32_t *stats_out);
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

-- Caché débil de plantillas de árboles aplanadas (se construye una sola vez por variante).
local _tplCache = setmetatable({}, { __mode = "k" })
local _boundsOut = nil

-- Convierte una plantilla Lua (verts/indices/weights) a cdata plano reutilizable.
local function packTemplateFlat(ffi, tpl, useShadow, shadowProxy)
  local tplV = useShadow and (shadowProxy and tpl.shadowVerts or tpl.verts) or tpl.verts
  local tplI = useShadow and (shadowProxy and tpl.shadowIndices or tpl.solidIndices) or tpl.indices
  local tplW = useShadow and (shadowProxy and tpl.shadowWeights or tpl.weights) or tpl.weights
  if type(tplV) ~= "table" or type(tplI) ~= "table" then return nil end
  local slot = useShadow and (shadowProxy and "sp" or "so") or "m"
  local bySlot = _tplCache[tpl]
  if not bySlot then
    bySlot = {}
    _tplCache[tpl] = bySlot
  end
  local entry = bySlot[slot]
  if entry and entry.tplV == tplV and entry.tplI == tplI and entry.tplW == tplW then
    return entry
  end
  local nV = #tplV
  local nI = #tplI
  local tv = ffi.new("float[?]", math.max(1, nV * 7))
  for i = 1, nV do
    local v = tplV[i]
    local o = (i - 1) * 7
    tv[o]     = v[1]
    tv[o + 1] = v[2]
    tv[o + 2] = v[3]
    tv[o + 3] = v[4]
    tv[o + 4] = v[5]
    tv[o + 5] = v[6] or 0.8
    tv[o + 6] = (tplW and tplW[i]) or 0
  end
  local ti = ffi.new("uint32_t[?]", math.max(1, nI))
  for i = 1, nI do
    ti[i - 1] = tplI[i] - 1
  end
  entry = { nV = nV, nI = nI, tv = tv, ti = ti, tplV = tplV, tplI = tplI, tplW = tplW }
  bySlot[slot] = entry
  return entry
end

-- Transforma y empaqueta un bucket de árboles/suelo en Rust.
-- Con `asStrings == true` devuelve `(vStr, iStr, nV, nI)`; si no, `(vByteData, iByteData, wide, nV, nI)`.
local function meshTrees(placements, useShadow, shadowProxy, asStrings)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  if type(placements) ~= "table" then return nil, "placements debe ser tabla" end
  local nP = #placements
  if nP == 0 then
    if asStrings then return "", "", 0, 0 end
    return nil, nil, false, 0, 0
  end
  local ffi = ffiOf()

  local uniqList, uniqMap = {}, {}
  local plBuf = ffi.new("TmTreePlacement[?]", nP)
  local usedP = 0
  local totalV, totalI, totalTplV, totalTplI = 0, 0, 0, 0

  for idx = 1, nP do
    local p = placements[idx]
    local flat = p and p.tpl and packTemplateFlat(ffi, p.tpl, useShadow, shadowProxy)
    if flat and flat.nV > 0 and flat.nI > 0 then
      local tIdx = uniqMap[flat]
      if not tIdx then
        tIdx = #uniqList
        uniqMap[flat] = tIdx
        uniqList[tIdx + 1] = { flat = flat, vOff = totalTplV, iOff = totalTplI }
        totalTplV = totalTplV + flat.nV
        totalTplI = totalTplI + flat.nI
      end
      local slot = plBuf[usedP]
      usedP = usedP + 1
      slot.tpl_idx = tIdx
      slot._pad = 0
      slot.px = p.px
      slot.pz = p.pz
      slot.yaw = p.yaw
      slot.scale = p.scale
      slot.yscale = p.yscale
      local uv = p.uv
      if uv then
        slot.u0, slot.v0, slot.su, slot.sv = uv[1], uv[2], uv[3], uv[4]
      else
        slot.u0, slot.v0, slot.su, slot.sv = 0, 0, 1, 1
      end
      totalV = totalV + flat.nV
      totalI = totalI + flat.nI
    end
  end

  if usedP == 0 or totalV <= 0 or totalI <= 0 then
    if asStrings then return "", "", 0, 0 end
    return nil, nil, false, 0, 0
  end

  local nTpls = #uniqList
  local tplsBuf = ffi.new("TmTreeTemplate[?]", nTpls)
  local tplVertsBuf = ffi.new("float[?]", totalTplV * 7)
  local tplIdxBuf = ffi.new("uint32_t[?]", totalTplI)
  for k = 1, nTpls do
    local u = uniqList[k]
    local f = u.flat
    tplsBuf[k - 1].v_off = u.vOff
    tplsBuf[k - 1].v_len = f.nV
    tplsBuf[k - 1].i_off = u.iOff
    tplsBuf[k - 1].i_len = f.nI
    ffi.copy(tplVertsBuf + u.vOff * 7, f.tv, f.nV * 7 * 4)
    ffi.copy(tplIdxBuf + u.iOff, f.ti, f.nI * 4)
  end

  local wide = totalV > 65535
  local elemBytes = wide and 4 or 2
  local vPtr, vCap, vObj, e1
  local iPtr, iCap, iObj, e2
  if asStrings then
    vObj = ffi.new("float[?]", totalV * 6)
    iObj = ffi.new("uint8_t[?]", totalI * elemBytes)
    vPtr, vCap = vObj, totalV * 6
    iPtr, iCap = iObj, totalI * elemBytes
  else
    vPtr, vCap, vObj, e1 = outBuf(nil, totalV * 6, 4, "float")
    if not vPtr then return nil, e1 end
    iPtr, iCap, iObj, e2 = outBuf(nil, totalI * elemBytes, 1, "uint8_t")
    if not iPtr then
      if vObj and vObj.release then vObj:release() end
      return nil, e2
    end
  end

  local outNV = ffi.new("uint32_t[1]")
  local outNI = ffi.new("uint32_t[1]")
  local rc = okLib.tm_mesh_trees_into(
    tplsBuf, nTpls, tplVertsBuf, totalTplV * 7, tplIdxBuf, totalTplI,
    plBuf, usedP, vPtr, vCap, iPtr, iCap, outNV, outNI)
  if rc < 0 then
    if not asStrings then
      if vObj and vObj.release then vObj:release() end
      if iObj and iObj.release then iObj:release() end
    end
    return nil, ("tm_mesh_trees_into devolvió %d"):format(rc)
  end

  if asStrings then
    return ffi.string(vObj, outNV[0] * 24), ffi.string(iObj, outNI[0] * elemBytes), outNV[0], outNI[0]
  end
  return vObj, iObj, wide, outNV[0], outNI[0]
end

-- Escanea [x0, z0, x1, z1] sobre bytes de un chunk (96 B/quad) directamente en C.
local function scanChunkBounds(bytes, nQuads, pad, offsetBytes)
  local okLib, err = checkLib()
  if not okLib then return nil, err end
  if type(nQuads) ~= "number" or nQuads <= 0 then return nil, "nQuads inválido" end
  local off = tonumber(offsetBytes) or 0
  if off < 0 then return nil, "offset negativo" end
  local ffi = ffiOf()
  local ptr, avail
  if isByteData(bytes) then
    local sz = dataSize(bytes)
    if not sz or off >= sz then return nil, "fuera de rango" end
    local raw = dataPtr(bytes, "const uint8_t")
    if not raw then return nil, "sin puntero FFI" end
    ptr = raw + off
    avail = sz - off
  elseif type(bytes) == "string" then
    local sz = #bytes
    if off >= sz then return nil, "fuera de rango" end
    ptr = ffi.cast("const uint8_t *", bytes) + off
    avail = sz - off
  else
    return nil, "entrada debe ser ByteData o string"
  end
  if not _boundsOut then _boundsOut = ffi.new("float[4]") end
  local rc = okLib.tm_scan_chunk_bounds(ptr, avail, nQuads, pad or 0, _boundsOut)
  if rc ~= 0 then
    return nil, ("tm_scan_chunk_bounds devolvió %d"):format(rc)
  end
  return _boundsOut[0], _boundsOut[1], _boundsOut[2], _boundsOut[3]
end

-- Caché débil de esqueletos y pistas aplanadas por (model, animIndex).
local _skelCache = setmetatable({}, { __mode = "k" })
local _poseDrawBuf, _posePivotBuf, _poseOutCap = nil, nil, 0
local _poseNsOut, _poseNiOut = nil, nil

local function buildSkeletonEntry(ffi, model, animIndex)
  local bones = type(model) == "table" and model.bones
  if type(bones) ~= "table" or #bones == 0 then return { invalid = true } end
  local nB = #bones
  for i = 1, nB do
    local p = bones[i] and bones[i].parent or -1
    if p < -1 or p >= i - 1 then
      return { invalid = true }
    end
  end

  local anim = animIndex and model.anims and model.anims[animIndex] or nil
  local tracks = anim and anim.tracks or nil

  -- Primera pasada: contar valores totales para dimensionar track_values exacto.
  local totalVals = 0
  for i = 1, nB do
    local tr = tracks and tracks[i]
    if type(tr) == "table" then
      for _, grp in ipairs({ tr.t, tr.r, tr.s }) do
        if type(grp) == "table" then
          for ax = 1, 3 do
            local c = grp[ax]
            if type(c) == "number" then
              totalVals = totalVals + 1
            elseif type(c) == "table" and #c > 0 then
              totalVals = totalVals + #c
            end
          end
        end
      end
    end
  end

  local bonesBuf = ffi.new("TmBoneTrack[?]", nB)
  local valsBuf = ffi.new("double[?]", math.max(1, totalVals))
  local cursor = 0
  local nan = 0 / 0

  for i = 1, nB do
    local b = bones[i]
    local slot = bonesBuf[i - 1]
    slot.parent = b.parent or -1
    slot._pad = 0
    local bt, br, bs = b.t, b.r, b.s
    slot.default_trs[0] = (bt and tonumber(bt[1])) or 0
    slot.default_trs[1] = (bt and tonumber(bt[2])) or 0
    slot.default_trs[2] = (bt and tonumber(bt[3])) or 0
    slot.default_trs[3] = (br and tonumber(br[1])) or 0
    slot.default_trs[4] = (br and tonumber(br[2])) or 0
    slot.default_trs[5] = (br and tonumber(br[3])) or 0
    slot.default_trs[6] = (bs and tonumber(bs[1])) or 1
    slot.default_trs[7] = (bs and tonumber(bs[2])) or 1
    slot.default_trs[8] = (bs and tonumber(bs[3])) or 1

    local tr = tracks and tracks[i]
    local grps = tr and { tr.t, tr.r, tr.s } or nil
    for gIdx = 1, 3 do
      local grp = grps and grps[gIdx] or nil
      for ax = 1, 3 do
        local compIdx = (gIdx - 1) * 3 + (ax - 1)
        local c = type(grp) == "table" and grp[ax] or nil
        if type(c) == "number" then
          slot.comp_off[compIdx] = cursor
          slot.comp_len[compIdx] = 1
          valsBuf[cursor] = c
          cursor = cursor + 1
        elseif type(c) == "table" and #c > 0 then
          local clen = #c
          slot.comp_off[compIdx] = cursor
          slot.comp_len[compIdx] = clen
          for f = 1, clen do
            valsBuf[cursor + f - 1] = tonumber(c[f]) or nan
          end
          cursor = cursor + clen
        else
          slot.comp_off[compIdx] = 0
          slot.comp_len[compIdx] = 0
        end
      end
    end
  end

  return {
    invalid = false,
    nB = nB,
    bonesBuf = bonesBuf,
    valsBuf = valsBuf,
    totalVals = totalVals,
    bonesRef = bones,
    animRef = anim,
  }
end

-- Evalúa pose interpolada + jerarquía de matrices draw/pivot en Rust.
-- Escribe directamente en las tablas planas reutilizables `outDrawFlat` y `outPivotFlat`.
local function evalPoseBind(model, animIndex, frameA, frameB, alpha, moveBreak, rotBreak, outDrawFlat, outPivotFlat)
  local okLib, err = checkLib()
  if not okLib then return false, err end
  if type(model) ~= "table" or type(outDrawFlat) ~= "table" or type(outPivotFlat) ~= "table" then
    return false, "argumentos inválidos"
  end
  local ffi = ffiOf()
  local key = animIndex or false
  local byAnim = _skelCache[model]
  if not byAnim then
    byAnim = {}
    _skelCache[model] = byAnim
  end
  local entry = byAnim[key]
  local curAnim = animIndex and model.anims and model.anims[animIndex] or nil
  if not entry or entry.bonesRef ~= model.bones or entry.animRef ~= curAnim then
    entry = buildSkeletonEntry(ffi, model, animIndex)
    byAnim[key] = entry
  end
  if entry.invalid then return false, "esqueleto no elegible" end

  local need = entry.nB * 12
  if _poseOutCap < need then
    _poseOutCap = need
    _poseDrawBuf = ffi.new("double[?]", _poseOutCap)
    _posePivotBuf = ffi.new("double[?]", _poseOutCap)
  end
  if not _poseNsOut then
    _poseNsOut = ffi.new("uint32_t[1]")
    _poseNiOut = ffi.new("uint32_t[1]")
  end

  local rc = okLib.tm_eval_pose_bind(
    entry.bonesBuf, entry.nB, entry.valsBuf, entry.totalVals,
    frameA or 0, frameB or 0, alpha or 0, moveBreak or -1, rotBreak or 16384,
    _poseDrawBuf, _posePivotBuf, _poseOutCap, _poseNsOut, _poseNiOut)
  if rc ~= 0 then
    return false, ("tm_eval_pose_bind devolvió %d"):format(rc)
  end

  for k = 0, need - 1 do
    outDrawFlat[k + 1] = _poseDrawBuf[k]
    outPivotFlat[k + 1] = _posePivotBuf[k]
  end
  for k = need + 1, #outDrawFlat do
    outDrawFlat[k] = nil
    outPivotFlat[k] = nil
  end
  return true, tonumber(_poseNsOut[0]), tonumber(_poseNiOut[0])
end

-- Cachés débiles y scratch reutilizables para skinning CPU de partes (Fase 3).
local _skinPrimCache = setmetatable({}, { __mode = "k" })
local _skinDrawBuf, _skinPivotBuf, _skinMatCap = nil, nil, 0
local _skinHiddenBuf, _skinHiddenCap = nil, 0
local _skinVisBuf, _skinVisCap = nil, 0

local function skinPrimEntry(ffi, prim)
  local entry = _skinPrimCache[prim]
  local nv = tonumber(prim.nverts) or 0
  if entry and entry.nverts == nv and entry.posRef == prim.pos
      and entry.nrmRef == prim.nrm and entry.skinRef == prim.skin then
    return entry
  end
  if nv <= 0 or type(prim.pos) ~= "table" or type(prim.nrm) ~= "table"
      or type(prim.skin) ~= "table" then
    entry = { invalid = true, nverts = nv, posRef = prim.pos,
              nrmRef = prim.nrm, skinRef = prim.skin }
    _skinPrimCache[prim] = entry
    return entry
  end
  local posBuf = ffi.new("double[?]", nv * 3)
  local nrmBuf = ffi.new("double[?]", nv * 3)
  local skinBuf = ffi.new("int32_t[?]", nv)
  local pPos, pNrm, pSkin = prim.pos, prim.nrm, prim.skin
  for i = 0, nv * 3 - 1 do
    posBuf[i] = pPos[i + 1] or 0
    nrmBuf[i] = pNrm[i + 1] or 0
  end
  for i = 0, nv - 1 do
    skinBuf[i] = pSkin[i + 1] or 0
  end
  entry = {
    invalid = false,
    nverts = nv,
    posBuf = posBuf,
    nrmBuf = nrmBuf,
    skinBuf = skinBuf,
    posRef = pPos,
    nrmRef = pNrm,
    skinRef = pSkin,
  }
  _skinPrimCache[prim] = entry
  return entry
end

-- Skinning CPU directo sobre `vptr` (float* de LÖVE ByteData, 12 floats/vértice).
-- Mantiene 0 asignaciones en régimen y rellena optionalmente `outVisible`.
local function skinPartVerts(prim, matsFlat, pivotsFlat, hidden, root, skipNorm, vptr, outVisible)
  local okLib, err = checkLib()
  if not okLib then return false, err end
  if type(prim) ~= "table" or type(matsFlat) ~= "table"
      or type(pivotsFlat) ~= "table" or vptr == nil then
    return false, "argumentos inválidos"
  end
  local nFlat = #matsFlat
  if nFlat < 12 or nFlat % 12 ~= 0 then
    return false, "matsFlat inválido"
  end
  local nBones = nFlat / 12
  local ffi = ffiOf()
  local entry = skinPrimEntry(ffi, prim)
  if entry.invalid then return false, "prim no elegible" end
  local nv = entry.nverts

  if _skinMatCap < nFlat then
    _skinMatCap = nFlat
    _skinDrawBuf = ffi.new("double[?]", _skinMatCap)
    _skinPivotBuf = ffi.new("double[?]", _skinMatCap)
  end
  for i = 0, nFlat - 1 do
    _skinDrawBuf[i] = matsFlat[i + 1] or 0
    _skinPivotBuf[i] = pivotsFlat[i + 1] or _skinDrawBuf[i]
  end

  local hiddenPtr = nil
  if type(hidden) == "table" then
    if _skinHiddenCap < nBones then
      _skinHiddenCap = nBones
      _skinHiddenBuf = ffi.new("uint8_t[?]", _skinHiddenCap)
    end
    for sb = 0, nBones - 1 do
      _skinHiddenBuf[sb] = (hidden[sb] == false) and 0 or 1
    end
    hiddenPtr = _skinHiddenBuf
  end

  local visPtr = nil
  if type(outVisible) == "table" then
    if _skinVisCap < nv then
      _skinVisCap = nv
      _skinVisBuf = ffi.new("uint8_t[?]", _skinVisCap)
    end
    visPtr = _skinVisBuf
  end

  local vPtrF = ffi.cast("float*", vptr)
  local rc = okLib.tm_skin_part_verts(
    nv, entry.posBuf, entry.nrmBuf, entry.skinBuf,
    _skinDrawBuf, _skinPivotBuf, nBones, hiddenPtr,
    root or 1, skipNorm and 1 or 0, vPtrF, visPtr)
  if rc ~= 0 then
    return false, ("tm_skin_part_verts devolvió %d"):format(rc)
  end
  if visPtr ~= nil then
    for i = 1, nv do
      outVisible[i] = (visPtr[i - 1] ~= 0)
    end
  end
  return true
end

-- Culling AABB + frustum en lote (Fase 3) sobre tabla/FFI de chunks.
local _cullAabbBuf, _cullFlagsBuf, _cullCap = nil, nil, 0
local _cullPlanesBuf = nil
local _cullBoxBuf = nil

local function frustumCullAabbs(chunks, planes, box, ox, oy, oz, margin, yMin, outFlags)
  local okLib, err = checkLib()
  if not okLib then return false, err end
  local nc = type(chunks) == "table" and #chunks or 0
  if nc == 0 then return true end
  local ffi = ffiOf()
  if _cullCap < nc then
    _cullCap = nc
    _cullAabbBuf = ffi.new("double[?]", _cullCap * 5)
    _cullFlagsBuf = ffi.new("uint8_t[?]", _cullCap)
  end
  for i = 1, nc do
    local ch = chunks[i]
    local b = (i - 1) * 5
    _cullAabbBuf[b] = ch.x0 or 0
    _cullAabbBuf[b + 1] = ch.z0 or 0
    _cullAabbBuf[b + 2] = ch.x1 or 0
    _cullAabbBuf[b + 3] = ch.z1 or 0
    _cullAabbBuf[b + 4] = ch.ymax or 0
  end
  local pPtr = nil
  if type(planes) == "table" and #planes >= 6 then
    if not _cullPlanesBuf then _cullPlanesBuf = ffi.new("double[24]") end
    for pi = 1, 6 do
      local pl = planes[pi]
      local pb = (pi - 1) * 4
      _cullPlanesBuf[pb] = pl[1] or 0
      _cullPlanesBuf[pb + 1] = pl[2] or 0
      _cullPlanesBuf[pb + 2] = pl[3] or 0
      _cullPlanesBuf[pb + 3] = pl[4] or 0
    end
    pPtr = _cullPlanesBuf
  end
  local bPtr = nil
  if type(box) == "table" then
    if not _cullBoxBuf then _cullBoxBuf = ffi.new("double[4]") end
    _cullBoxBuf[0] = box[1] or 0
    _cullBoxBuf[1] = box[2] or 0
    _cullBoxBuf[2] = box[3] or 0
    _cullBoxBuf[3] = box[4] or 0
    bPtr = _cullBoxBuf
  end
  local rc = okLib.tm_frustum_cull_aabbs(
    nc, _cullAabbBuf, pPtr, bPtr, ox or 0, oy or 0, oz or 0,
    margin or 32, yMin or -128, _cullFlagsBuf)
  if rc ~= 0 then return false, ("tm_frustum_cull_aabbs devolvió %d"):format(rc) end
  if type(outFlags) == "table" then
    for i = 1, nc do outFlags[i] = _cullFlagsBuf[i - 1] end
  end
  return true
end

local _packMatBuf, _packMatCap = nil, 0
local function packInstanceMatrices(matrices, vertsPtr, n)
  local okLib, err = checkLib()
  if not okLib then return false, err end
  local count = n or (type(matrices) == "table" and #matrices or 0)
  if count == 0 or vertsPtr == nil then return false, "argumentos inválidos" end
  local ffi = ffiOf()
  local need = count * 16
  if _packMatCap < need then
    _packMatCap = need
    _packMatBuf = ffi.new("double[?]", _packMatCap)
  end
  for i = 1, count do
    local m = matrices[i]
    local b = (i - 1) * 16
    for j = 1, 16 do
      _packMatBuf[b + j - 1] = m[j] or 0
    end
  end
  local rc = okLib.tm_pack_instance_matrices(count, _packMatBuf, ffi.cast("float*", vertsPtr))
  if rc ~= 0 then return false, ("tm_pack_instance_matrices devolvió %d"):format(rc) end
  return true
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

-- ============================================================================
-- resolveChunk: resolucion de celdas EN EL MOTOR (opcion 2).
-- ============================================================================
-- El bucle de resolucion es el de MeshNativePass (PR #57) movido VERBATIM
-- al Lua del motor: misma logica por celda (skipTile / normalTopTile /
-- outdoorRemap, runs, agua, tejados, spans, mascaras), mismas rejillas
-- cdata reutilizadas, mismo core serie. La diferencia es el contexto:
-- aqui hay FFI (el motor capturo `ffi` al cargar, como el resto del
-- facade) y las salidas son ByteData reutilizados por tamano (como el
-- hook FFI reutiliza sus cdata): el mod no puede recibir cdata (sandbox)
-- y los bloques ByteData los consume su sumidero nuevo (MeshSink, rama
-- ByteData). Ver el CONTRATO en ensurePair: los bloques solo valen hasta
-- la siguiente llamada.
--
-- Por que aqui y no en Rust (ver OPCION2_DISENO.md): el core toma
-- rejillas YA resueltas; resolver en Rust exigiria aplanar `S` (tablas
-- con clave + closures heightAt/bedAt) en ~20 arrays en el mod, y ese
-- aplanado + la copia tabla->cdata cuestan lo mismo que la resolucion
-- Lua que reemplazarian. Resolver aqui no paga marshalling: `S`,
-- `waterShore` y `map` llegan por referencia (mismo estado Lua) y la
-- resolucion escribe cdata directamente, como el hook FFI.
--
-- `spec` es el mismo ctx que MeshNativePass.tryRun, sin sinks:
--   { map, S, tw, th, r, isUrban, isBeach, waterShore, grassBaseShade,
--     waterBase, tick, masks }
-- Devuelve la lista de bloques `{ target=1|2, verts, idx, n }`
-- (target 1 = sink principal, 2 = waterSink) o `nil, err`. Todo o nada:
-- si un pase falla no se devuelve ningun bloque. El motor no emite logs
-- (el mod registra el estado); un spec invalido falla suave, nunca
-- crashea el motor.
--
local floor = math.floor
local ceil = math.ceil
local min = math.min

local VOLUME_TOP_SHADE = 0.85
local GRASS_BASE_SHADE = 0.72
local TILE_NONE = 0xFFFF
local SHORE_NONE = -2147483648 -- TM_SHORE_NONE (i32::MIN): sin dato de orilla

local function keyOf(tx, ty)
  return (ty + 64) * 4096 + (tx + 64)
end

-- Remap outdoor de un topTile (comun a runs planos y celdas normales).
local function outdoorRemap(topTile, S, defG, isUrban, isBeach, isForest)
  if not S.outdoor then return topTile end
  if topTile == 17 or topTile == 1 or topTile == 35
     or (not isForest and topTile == 48)
     or (not isUrban and not isBeach and topTile == 57) then
    topTile = (isBeach and topTile == 35) and 57 or defG
    if isUrban then topTile = 57 end
  end
  return topTile
end

-- Resolucion de la baldosa `g` de una celda skip (transcripcion literal
-- de la rama skip de MeshTileGeometry.emit).
local function skipTile(S, i, s, tile, defG, isUrban, isBeach, isForest, isPlateau)
  local isTree = s and (s.art == "cylinder" or s.art == "canopy" or s.class == "stump")
  local tileG = isTree and (isForest and 48 or (isPlateau and 35 or defG))
                or (isUrban and 57 or defG)
  local g = (type(S.ground and S.ground[i]) == "number" and S.ground[i])
            or (S.outdoor and tileG)
            or (not S.outdoor and type(tile) == "number" and tile)
            or defG
  if (not g or g == false) and S.outdoor then g = tileG end
  if isTree and S.outdoor and not isPlateau and not isForest then g = 60 end
  if g and isPlateau then g = 35 end
  if S.outdoor and g and ((g >= 5 and g <= 9) or (g >= 21 and g <= 25)) then
    g = 35
  end
  if S.outdoor and not isPlateau and not isTree
     and (g == 17 or g == 1 or g == 35 or (not isUrban and not isBeach and g == 57)) then
    g = (isBeach and g == 35) and 57 or defG
    if isUrban then g = 57 end
  end
  return g
end

-- Resuelve el topTile de UNA celda normal (no skip, no tejado, no agua).
-- El escaneo upright con autor es literal de MeshTileGeometry.emit
-- (hasta 6 filas, misma clase, con autor).
local function normalTopTile(S, tx, ty, k, s, tile, defG, isUrban, isBeach, isForest, isPlateau)
  local isTree = s and (s.art == "cylinder" or s.art == "canopy" or s.class == "stump")
  local topTile = (isTree and S.outdoor
                   and (isForest and 48 or (isPlateau and 35 or 60)))
                or (type(S.ground and S.ground[k]) == "number" and S.ground[k])
                or (type(tile) == "number" and tile)
                or defG
  if not isTree then topTile = outdoorRemap(topTile, S, defG, isUrban, isBeach, isForest) end
  if s.class == "void" and S.voidTile then topTile = S.voidTile end
  if s.art == "upright" and s.authored then
    local north, front = ty, ty
    while ty - north < 6 do
      local bs = S.shapeAt[keyOf(tx, north - 1)]
      if bs and bs.authored and bs.class == s.class then
        north = north - 1
      else
        break
      end
    end
    while front - ty < 6 do
      local bs = S.shapeAt[keyOf(tx, front + 1)]
      if bs and bs.authored and bs.class == s.class then
        front = front + 1
      else
        break
      end
    end
    local row
    local h = s.h or 0
    if s.class == "table" or s.class == "desk" or s.class == "counter" then
      row = ty
    else
      row = min(ty, front - floor(h * 0.125))
      if row < north then
        local above = S.shapeAt[keyOf(tx, north - 1)]
        row = (above and above.authored and above.art == "upright")
              and (north - 1) or north
      end
    end
    topTile = S.tileAt[keyOf(tx, row)]
    if topTile == nil then topTile = defG end
  end
  return topTile
end
-- Una salida por pase: ByteData fresco a la cota maxima (sin pase de
-- conteo previo: el core corre una sola vez) o cdata si no hay love.data
-- (harness sin LÖVE). Devuelve (objeto, punteroVerts, objetoIdx,
-- punteroIdx); en el camino cdata objeto == puntero.
local function newOut(ffi, nFloats, nIdx)
  if love and love.data and love.data.newByteData then
    local okV, bdV = pcall(love.data.newByteData, nFloats * 4)
    local okI, bdI = pcall(love.data.newByteData, nIdx * 4)
    if okV and bdV and okI and bdI then
      local vPtr = dataPtr(bdV, "float")
      local iPtr = dataPtr(bdI, "uint32_t")
      if vPtr and iPtr then return bdV, vPtr, bdI, iPtr end
    end
    if okV and bdV and bdV.release then pcall(bdV.release, bdV) end
    if okI and bdI and bdI.release then pcall(bdI.release, bdI) end
  end
  local vBuf = ffi.new("float[?]", nFloats)
  local iBuf = ffi.new("uint32_t[?]", nIdx)
  return vBuf, vBuf, iBuf, iBuf
end

-- Par (objeto, puntero) de salida, creado UNA vez por tamano y reutilizado
-- entre llamadas (como el hook FFI). `b[vK]` guarda el PUNTERO (lo que el
-- core escribe; en cdata es el propio objeto) y `b[vK .. "Obj"]` el objeto
-- (ByteData en juego; lo que se devuelve al mod). CONTRATO: los bloques
-- devueltos solo son validos hasta la siguiente llamada a resolveChunk;
-- el mod debe terminar el mesh (finish) antes del siguiente chunk
-- (ChunkMesher.build ya lo garantiza: finish corre dentro de build).
local function ensurePair(b, vK, iK, ffi, nFloats, nIdx)
  if b[vK] then return end
  local vObj, vPtr, iObj, iPtr = newOut(ffi, nFloats, nIdx)
  b[vK], b[vK .. "Obj"] = vPtr, vObj
  b[iK], b[iK .. "Obj"] = iPtr, iObj
end

-- ============================================================================
-- Buffers reutilizables por tamano de rejilla (W,H): solo ENTRADAS.
-- ============================================================================
-- Las entradas se escriben en cdata DURANTE la resolucion (nada de
-- tablas Lua intermedias ni copias tabla->cdata al final). Los buffers
-- viven en el modulo (una entrada por tamano de rejilla; los mapas
-- tienen pocos tamanos distintos) y NUNCA se liberan a mitad de sesion.
-- Las salidas NO se reutilizan: cada pase devuelve ByteData frescos
-- (ver newOut), porque el mod los retiene en su sumidero hasta finish().

local _bufCache = {}

local function buffersFor(W, H, ffi)
  local key = W .. "x" .. H
  local b = _bufCache[key]
  if b then return b end
  local N = W * H
  b = {
    W = W, H = H, N = N,
    -- Entradas compartidas.
    heights = ffi.new("float[?]", N),
    tileMap = ffi.new("uint16_t[?]", N),
    -- Muros.
    wTiles = ffi.new("uint16_t[?]", N),
    wTopH = ffi.new("float[?]", N),
    wHasRun = ffi.new("uint8_t[?]", N),
    wRunFront = ffi.new("int32_t[?]", N),
    wRunNorth = ffi.new("int32_t[?]", N),
    wUpright = ffi.new("uint8_t[?]", N),
    wShapeClass = ffi.new("uint16_t[?]", N),
    wSkipSideWall = ffi.new("uint8_t[?]", N),
    -- Agua.
    aWater = ffi.new("uint8_t[?]", N),
    aBed = ffi.new("uint8_t[?]", N),
    aBedH = ffi.new("float[?]", N),
    aBedTile = ffi.new("uint16_t[?]", N),
    aBedShade = ffi.new("float[?]", N),
    aShore = ffi.new("int32_t[?]", N),
    aClear = ffi.new("double[?]", N),
    aSurfTile = ffi.new("uint16_t[?]", N),
    -- Tejados.
    rHasRun = ffi.new("uint8_t[?]", N),
    rRunH = ffi.new("float[?]", N),
    rRise = ffi.new("float[?]", N),
    rExtent = ffi.new("float[?]", N),
    rFront = ffi.new("int32_t[?]", N),
    rNorth = ffi.new("int32_t[?]", N),
    rRoofRows = ffi.new("int32_t[?]", N),
    rTiles = ffi.new("uint16_t[?]", N),
    -- Salidas: pares (puntero, objeto) creados con ensurePair/newOut y
    -- reutilizados entre llamadas; nil hasta el primer uso en este tamano.
    bedV = nil, bedVObj = nil, bedI = nil, bedIObj = nil,
    surfV = nil, surfVObj = nil, surfI = nil, surfIObj = nil,
    roofV = nil, roofVObj = nil, roofI = nil, roofIObj = nil,
    wallV = nil, wallVObj = nil, wallI = nil, wallIObj = nil,
    wallVCap = 0, wallICap = 0, wallMaxBands = 0,
    -- Grupos de shade de terreno: shade -> slot (se crean bajo
    -- demanda; cada slot lleva sus entradas y su salida).
    groups = {},
    -- Salidas pequenas reutilizadas (las reescribe el nativo).
    nSkipped = ffi.new("uint32_t[1]"),
    nSurf = ffi.new("uint32_t[1]"),
  }
  _bufCache[key] = b
  return b
end

-- Slot de un grupo de shade de terreno (entradas + salida propias).

local function groupSlot(b, shade, ffi)
  local g = b.groups[shade]
  if not g then
    local N = b.N
    g = {
      shade = shade,
      tiles = ffi.new("uint16_t[?]", N),
      topH = ffi.new("float[?]", N),
      skip = ffi.new("uint8_t[?]", N),
      vOut = nil, vOutObj = nil, iOut = nil, iOutObj = nil,
      used = false,
    }
    b.groups[shade] = g
    ensurePair(g, "vOut", "iOut", ffi, N * 24, N * 6)
  end
  return g
end

-- Resetea un grupo de terreno al estado inicial (igual que el hook
-- viejo: tiles=TILE_NONE, topH=0, skip=1). memset de C, no bucle Lua.
local function resetGroup(ffi, g, N)
  ffi.fill(g.tiles, N * 2, 0xFF)
  ffi.fill(g.topH, N * 4, 0)
  ffi.fill(g.skip, N, 1)
  g.used = false
end

-- Asegura el par de salida de muros para `bands` bandas por lado.
-- Solo crece (nunca se achica); la primera vez se crea con las
-- bandas observadas en esa llamada.
local function ensureWalls(b, bands, ffi)
  if bands < 1 then bands = 1 end
  if b.wallVObj and bands <= b.wallMaxBands then return end
  local maxQ = b.W * b.H * 4 * bands
  local vObj, vPtr, iObj, iPtr = newOut(ffi, maxQ * 24, maxQ * 6)
  b.wallVObj, b.wallV, b.wallIObj, b.wallI = vObj, vPtr, iObj, iPtr
  b.wallVCap = maxQ * 24
  b.wallICap = maxQ * 6
  b.wallMaxBands = bands
end

-- Asegura el buffer de salida de muros para `bands` bandas por lado.

local function resolveChunkInner(spec)
  local okLib, libErr = checkLib()
  if not okLib then return nil, libErr end
  local lib = okLib
  local ffi = ffiOf()
  if type(spec) ~= "table" then return nil, "resolveChunk needs a spec table" end
  local map = spec.map
  local S = spec.S
  local tw, th, r = spec.tw, spec.th, spec.r
  local isUrban, isBeach = spec.isUrban, spec.isBeach
  local waterShore = spec.waterShore
  if type(map) ~= "table" or type(S) ~= "table" or type(waterShore) ~= "table" then
    return nil, "spec needs map, S and waterShore tables"
  end
  if type(tw) ~= "number" or type(th) ~= "number" or type(r) ~= "number"
      or math.floor(tw) ~= tw or math.floor(th) ~= th or math.floor(r) ~= r
      or tw < 1 or th < 1 or r < 0 then
    return nil, "spec needs integer tw, th >= 1 and r >= 0"
  end
  if type(S.shapeAt) ~= "table" or type(S.tileAt) ~= "table" then
    return nil, "spec.S needs shapeAt and tileAt tables"
  end
  local heightAt = waterShore.heightAt
  local bedAt = waterShore.bedAt
  if type(heightAt) ~= "function" or type(bedAt) ~= "function" then
    return nil, "spec.waterShore needs heightAt and bedAt functions"
  end
  if type(map.tileAt) ~= "function" or type(map.isGrassCell) ~= "function" then
    return nil, "spec.map needs tileAt and isGrassCell functions"
  end
  if type(map.tileset) ~= "table" then
    return nil, "spec.map needs a tileset table"
  end
  local DEEP = waterShore.DEEP or 6
  local spans = waterShore.spans or {}
  local SPAN = waterShore.SPAN
  local grassBaseShade = spec.grassBaseShade or GRASS_BASE_SHADE
  local waterBase = spec.waterBase or -2
  local tick = spec.tick or function() end

  -- defG / bosque / meseta: igual que en MeshTileGeometry.emit.
  local mapIdStr = (map and (map.id or (map.def and (map.def.id or map.def.name)))) or ""
  local tsId = (map and map.tileset and (map.tileset.id or (type(map.tileset) == "string" and map.tileset)))
             or (map and map.def and (map.def.tileset or map.def.tileset_id))
             or ((mapIdStr == "ROUTE_23" or mapIdStr == "INDIGO_PLATEAU") and "PLATEAU")
  local isForest = (tsId == "FOREST")
  local isPlateau = (tsId == "PLATEAU") or (mapIdStr == "ROUTE_23" or mapIdStr == "INDIGO_PLATEAU")
  local defG = isForest and 48 or (isPlateau and 35 or 44)

  local tileset = map.tileset
  local perRow = tileset.tilesPerRow or 16
  local atlasW = tileset.imageWidth or (perRow * 8)
  local atlasH = tileset.imageHeight or 48
  local masks = spec.masks
  local function masked(px0, pz0, px1, pz1)
    if not masks then return false end
    for i = 1, #masks do
      local mk = masks[i]
      if px1 > mk[1] and px0 < mk[3] and pz1 > mk[2] and pz0 < mk[4] then
        return true
      end
    end
    return false
  end

  -- Rejilla acolchada: W+2 x H+2, celda (dx, dy) = emision (tx, ty)
  -- con tx = dx - r - 1, ty = dy - r - 1. Origen (-(r+1), -(r+1)).
  local W, H = tw + 2 * r + 2, th + 2 * r + 2
  local N = W * H
  local origin = -(r + 1)

  -- Buffers reutilizables de esta rejilla (solo entradas cdata; las
  -- salidas son ByteData frescos por pase, ver newOut). La resolucion
  -- escribe AQUI, celda a celda: nada de tablas Lua intermedias ni
  -- copias al final.
  local b = buffersFor(W, H, ffi)
  local heights, tileMap = b.heights, b.tileMap
  local wTiles, wTopH = b.wTiles, b.wTopH
  local wHasRun, wRunFront, wRunNorth = b.wHasRun, b.wRunFront, b.wRunNorth
  local wUpright, wShapeClass, wSkipSideWall = b.wUpright, b.wShapeClass, b.wSkipSideWall
  local aWater, aBed, aBedH = b.aWater, b.aBed, b.aBedH
  local aBedTile, aBedShade = b.aBedTile, b.aBedShade
  local aShore, aClear, aSurfTile = b.aShore, b.aClear, b.aSurfTile
  local rHasRun, rRunH, rRise = b.rHasRun, b.rRunH, b.rRise
  local rExtent, rFront, rNorth = b.rExtent, b.rFront, b.rNorth
  local rRoofRows, rTiles = b.rRoofRows, b.rTiles

  -- Reseteos por llamada (solo lo que la resolucion NO reescribe en
  -- cada celda): las rejillas dispersas de orilla/agua clara (el
  -- resto de entradas tiene defaults escritos en cada celda del
  -- bucle). Los grupos de terreno se resetean en su primer uso en
  -- la llamada (topGroup); aqui solo se baja su flag `used`.
  -- aShore: TM_SHORE_NONE exacto (i32::MIN); el Rust solo trata
  -- ese valor como "sin dato". aClear: NaN (0xFF en los 8 bytes:
  -- exponente todo 1s + mantisa no nula); el Rust usa is_nan().
  -- Ojo: LuaJIT lee ese NaN de vuelta como nil (NaN-boxing), pero
  -- eso no importa: aClear solo lo lee el Rust, por bytes.
  for _, g in pairs(b.groups) do g.used = false end
  for j = 0, N - 1 do aShore[j] = SHORE_NONE end
  ffi.fill(aClear, N * 8, 0xFF)

  -- Defaults de las entradas (memset de C, no escrituras por celda):
  -- el bucle solo escribe los valores reales (alturas, tileMap,
  -- aBedShade) y los de cada rama. Los valores son los mismos que
  -- el hook viejo escribia por celda: wTiles/aBedTile/aSurfTile/
  -- rTiles = TILE_NONE (0xFF), wSkipSideWall = 1, el resto 0.
  -- aBedShade (1.0) no se puede hacer con memset (0x3F800000 no es
  -- un byte repetido) y se sigue escribiendo por celda, por seguridad
  -- (el core solo lo lee en celdas de agua, pero el default debe ser
  -- 1.0 en cada llamada, no un resto de la anterior).
  ffi.fill(wTiles, N * 2, 0xFF)
  ffi.fill(wTopH, N * 4, 0)
  ffi.fill(wHasRun, N, 0)
  ffi.fill(wRunFront, N * 4, 0)
  ffi.fill(wRunNorth, N * 4, 0)
  ffi.fill(wUpright, N, 0)
  ffi.fill(wShapeClass, N * 2, 0)
  ffi.fill(wSkipSideWall, N, 1)
  ffi.fill(aWater, N, 0)
  ffi.fill(aBed, N, 0)
  ffi.fill(aBedH, N * 4, 0)
  ffi.fill(aBedTile, N * 2, 0xFF)
  ffi.fill(aSurfTile, N * 2, 0xFF)
  ffi.fill(rHasRun, N, 0)
  ffi.fill(rRunH, N * 4, 0)
  ffi.fill(rRise, N * 4, 0)
  ffi.fill(rExtent, N * 4, 0)
  ffi.fill(rFront, N * 4, 0)
  ffi.fill(rNorth, N * 4, 0)
  ffi.fill(rRoofRows, N * 4, 0)
  ffi.fill(rTiles, N * 2, 0xFF)

  -- Terreno por grupos de shade (slots reutilizados; `usedGroups`
  -- recoge los usados en ESTA llamada, en orden de shade para una
  -- emision determinista).
  local usedGroups = {}
  local function topGroup(shade)
    local g = groupSlot(b, shade, ffi)
    if not g.used then
      -- Primer uso en esta llamada: inicializar (tiles=0xFFFF,
      -- topH=0, skip=1). Un slot nuevo nace a cero con ffi.new y un
      -- slot reutilizado trae datos de la llamada anterior.
      resetGroup(ffi, g, N)
      g.used = true
      usedGroups[#usedGroups + 1] = g
    end
    return g
  end

  -- Ids de clase para el escaneo upright (shapeClass del nativo).
  local classIds, nextClassId = {}, 0
  local function classId(class)
    local id = classIds[class]
    if not id then
      nextClassId = nextClassId + 1
      id = nextClassId
      classIds[class] = id
    end
    return id
  end

  -- Cota de bandas de muros: el core emite por lado entre
  -- floor(minH/8) y ceil(maxTop/8); se observa en la resolucion
  -- (alturas + tops de muros) y se anade 1 de margen.
  local hMin, hTopMax = math.huge, -math.huge

  local S_shapeAt = S.shapeAt
  local S_tileAt = S.tileAt
  local S_skip = S.skip
  local S_covered = S.covered
  local S_runs = S.runs
  local S_outdoor = S.outdoor
  local S_hideBareRing = S.hideBareRing
  local shoreTbl, clearTbl = waterShore.shore, waterShore.clear

  for dy = 0, H - 1 do
    local ty = dy - r - 1
    local rowBase = dy * W
    for dx = 0, W - 1 do
      local tx = dx - r - 1
      local ci = rowBase + dx -- indice cdata (base 0); las tablas Lua usaban i = ci + 1
      local k = keyOf(tx, ty)
      local s, tile = S_shapeAt[k], S_tileAt[k]
      local inBody = tx >= 0 and ty >= 0 and tx < tw and ty < th
      local inEmit = dx >= 1 and dy >= 1 and dx <= W - 2 and dy <= H - 2
      if not inBody and (masked(tx * 8, ty * 8, tx * 8 + 8, ty * 8 + 8) or (s and s.class == "void")) then
        s = nil
      end
      if not inBody and S_hideBareRing and not S_skip[k] then
        s = nil
      end
      if spans[k] and s then s, tile = SPAN, spans[k] end

      local hv = heightAt(tx, ty)
      heights[ci] = hv
      if hv < hMin then hMin = hv end
      local tm = map:tileAt(tx, ty)
      tileMap[ci] = (tm == nil) and TILE_NONE or tm
      -- Unico default por celda (ver reseteos con ffi.fill arriba).
      aBedShade[ci] = 1

      if inEmit and s then
        local isSkip = S_skip[k] and s ~= SPAN
        if isSkip then
          local g = skipTile(S, k, s, tile, defG, isUrban, isBeach, isForest, isPlateau)
          if g then
            if not (S_covered and S_covered[k]) then
              local grp = topGroup(1)
              grp.tiles[ci] = g
              grp.topH[ci] = 0
              grp.skip[ci] = 0
            end
            if not s.skipSideWall then
              wTiles[ci] = g
              wTopH[ci] = 0
              wSkipSideWall[ci] = 0
            end
          end
        else
          local run = S_runs[k]
          if S_outdoor and run and run.rise > 0 and ((tile >= 5 and tile <= 9) or (tile >= 21 and tile <= 25)) then
            run = nil
            tile = 44
          end
          local isWater = (not run) and s.class == "water"
          local h = run and run.h or (isWater and bedAt(tx, ty)) or s.h

          if run and run.rise > 0 then
            rHasRun[ci] = 1
            rRunH[ci] = run.h
            rRise[ci] = run.rise
            rExtent[ci] = run.extent
            rFront[ci] = run.front + r + 1
            rNorth[ci] = run.north + r + 1
            rRoofRows[ci] = run.roofRows
            rTiles[ci] = (type(tile) == "number") and tile or TILE_NONE
          elseif run then
            local m = min(2, run.extent)
            local topTile = tileMap[(run.north + r + 1 + ((ty - run.north) % m)) * W + dx]
            if topTile == nil or topTile == TILE_NONE then topTile = defG end
            topTile = outdoorRemap(topTile, S, defG, isUrban, isBeach, isForest)
            if not (h <= 0 and S_covered and S_covered[k] and not isWater) then
              local grp = topGroup(VOLUME_TOP_SHADE)
              grp.tiles[ci] = topTile
              grp.topH[ci] = h
              grp.skip[ci] = 0
            end
          else
            local topTile = normalTopTile(S, tx, ty, k, s, tile, defG, isUrban, isBeach, isForest, isPlateau)
            local shade = 1
            if s.art == "upright" then
              shade = VOLUME_TOP_SHADE
            elseif s.art == "grass" and inBody
               and map:isGrassCell(floor(tx * 0.5), floor(ty * 0.5)) then
              shade = grassBaseShade
            end
            if not s.waterSurfaceOnly and not (h <= 0 and S_covered and S_covered[k] and not isWater) then
              local grp = topGroup(shade)
              grp.tiles[ci] = topTile
              grp.topH[ci] = h
              grp.skip[ci] = 0
            end
            if isWater then
              aWater[ci] = 1
              aBed[ci] = s.waterSurfaceOnly and 0 or 1
              aBedH[ci] = bedAt(tx, ty)
              aBedTile[ci] = topTile
              aBedShade[ci] = shade
              aSurfTile[ci] = (type(tile) == "number") and tile or TILE_NONE
            end
          end

          -- Muros (salvo waterSurfaceOnly).
          if not s.waterSurfaceOnly then
            wTiles[ci] = (type(tile) == "number") and tile or TILE_NONE
            wTopH[ci] = h
            wSkipSideWall[ci] = 0
            if h > hTopMax then hTopMax = h end
            if run then
              wHasRun[ci] = 1
              wRunFront[ci] = run.front + r + 1
              wRunNorth[ci] = run.north + r + 1
            elseif s.art == "upright" then
              wUpright[ci] = 1
              if s.authored and s.class then
                wShapeClass[ci] = classId(s.class)
              end
            end
          end
        end
      end
      -- Orilla / agua clara: rejillas densas del nativo (el reset de
      -- arriba deja SHORE_NONE/NaN donde no hay dato).
      local sh = shoreTbl[k]
      if sh ~= nil then aShore[ci] = sh end
      local cl = clearTbl[k]
      if cl ~= nil then aClear[ci] = cl end
    end
    tick()
  end

  -- Bloques retenidos: no se devuelve nada hasta que los cuatro pases
  -- tengan exito (todo o nada por chunk). target 1 = sink principal,
  -- 2 = waterSink. Las salidas son ByteData reutilizados a la cota maxima
  -- (sin pase de conteo: el core corre una sola vez por pase).
  local maxQuads = W * H
  local blocks = {} -- { target, verts, idx, n }
  local function retain(target, vObj, iObj, n)
    if n > 0 then
      blocks[#blocks + 1] = { target = target, verts = vObj, idx = iObj, n = n }
    end
  end
  local nSkipped = b.nSkipped

  -- Parametros TmParams (struct pequena por llamada; el coste es
  -- despreciable frente a las copias que se eliminan).
  local baseOpts = { tileSize = 8, perRow = perRow, atlasW = atlasW, atlasH = atlasH,
                     defaultTile = defG, originX = origin, originZ = origin }

  -- 1. Terreno por grupos de shade, core SERIE (nada de _par: en
  -- estos tamanos despertar hilos cuesta mas que el propio pase).
  -- Orden determinista por shade (el hook viejo usaba pairs).
  table.sort(usedGroups, function(a, c) return a.shade < c.shade end)
  for gi = 1, #usedGroups do
    local g = usedGroups[gi]
    local groupOpts = { tileSize = 8, perRow = perRow, atlasW = atlasW, atlasH = atlasH,
                        defaultTile = defG, baseShade = g.shade,
                        originX = origin, originZ = origin }
    local params = makeParams(W, H, groupOpts)
    local rc = lib.tm_mesh_terrain_into(g.tiles, heights, g.topH, g.skip,
      params, g.vOut, g.iOut, nSkipped)
    if rc < 0 then return nil, ("tm_mesh_terrain_into devolvio %d"):format(rc) end
    retain(1, g.vOutObj, g.iOutObj, rc)
    tick()
  end

  -- 2. Muros (serie). El buffer se dimensiona por las alturas
  -- observadas; si el core dice que es corto (-3), se duplica y se
  -- reintenta UNA vez (no es un fallo: es crecimiento bajo demanda).
  if hTopMax == -math.huge then hTopMax = hMin end
  local wallBands = ceil(hTopMax / 8) - floor(hMin / 8) + 1
  if wallBands < 1 then wallBands = 1 end
  local wallParams = makeParams(W, H, baseOpts)
  local wallFlags = makeWallFlags({ outdoor = S_outdoor, isUrban = isUrban, isBeach = isBeach })
  ensureWalls(b, wallBands, ffi)
  local rcWalls = lib.tm_mesh_walls_into(
    heights, wTopH, wTiles, tileMap, wHasRun, nil, wRunFront, wRunNorth,
    wUpright, wShapeClass, wSkipSideWall, wallParams, wallFlags,
    b.wallV, b.wallVCap, b.wallI, b.wallICap, nSkipped)
  if rcWalls == -3 then
    ensureWalls(b, b.wallMaxBands * 2, ffi)
    rcWalls = lib.tm_mesh_walls_into(
      heights, wTopH, wTiles, tileMap, wHasRun, nil, wRunFront, wRunNorth,
      wUpright, wShapeClass, wSkipSideWall, wallParams, wallFlags,
      b.wallV, b.wallVCap, b.wallI, b.wallICap, nSkipped)
  end
  if rcWalls < 0 then return nil, ("tm_mesh_walls_into devolvio %d"):format(rcWalls) end
  retain(1, b.wallVObj, b.wallIObj, rcWalls)
  tick()

  -- 3. Agua: lecho al sink principal, lamina al waterSink.
  local waterParams = makeParams(W, H, baseOpts)
  ensurePair(b, "bedV", "bedI", ffi, maxQuads * 24, maxQuads * 6)
  ensurePair(b, "surfV", "surfI", ffi, maxQuads * 24, maxQuads * 6)
  local rcBed = lib.tm_mesh_water_into(
    aWater, aBed, aBedH, aBedTile, aBedShade, heights, aShore, aClear,
    aSurfTile, DEEP, waterBase, waterParams,
    b.bedV, maxQuads * 24, b.bedI, maxQuads * 6,
    b.surfV, maxQuads * 24, b.surfI, maxQuads * 6, b.nSurf)
  if rcBed < 0 then return nil, ("tm_mesh_water_into devolvio %d"):format(rcBed) end
  retain(1, b.bedVObj, b.bedIObj, rcBed)
  retain(2, b.surfVObj, b.surfIObj, tonumber(b.nSurf[0]))
  tick()

  -- 4. Tejados.
  local roofParams = makeParams(W, H, baseOpts)
  ensurePair(b, "roofV", "roofI", ffi, maxQuads * 3 * 24, maxQuads * 3 * 6)
  local rcRoofs = lib.tm_mesh_roofs_into(
    rHasRun, rRunH, rRise, rExtent, rFront, rNorth, rRoofRows,
    tileMap, rTiles, heights, roofParams,
    b.roofV, maxQuads * 3 * 24, b.roofI, maxQuads * 3 * 6)
  if rcRoofs < 0 then return nil, ("tm_mesh_roofs_into devolvio %d"):format(rcRoofs) end
  retain(1, b.roofVObj, b.roofIObj, rcRoofs)
  tick()

  -- Los cuatro pases OK: devolver los bloques (el mod los distribuye
  -- a sus sinks; aqui no se toca ningun sink).

  return blocks
end



-- resolveChunk con cancelacion cooperativa: spec.tick puede devolver
-- false (p. ej. el job fue cancelado por cambio de mapa/invalidacion) y la
-- resolucion aborta entre filas/pases sin devolver bloques. Sin tick o con
-- tick que no devuelve false, el comportamiento es el de siempre.
local CANCELLED = { cancelled = true }
local function resolveChunk(spec)
  if type(spec) == "table" and type(spec.tick) == "function" then
    local userTick = spec.tick
    local wrapped = {}
    for k, v in pairs(spec) do wrapped[k] = v end
    wrapped.tick = function()
      if userTick() == false then error(CANCELLED, 0) end
    end
    spec = wrapped
  end
  local ok, blocks, err = pcall(resolveChunkInner, spec)
  if not ok then
    if blocks == CANCELLED then return nil, "cancelled" end
    error(blocks, 0)
  end
  return blocks, err
end

-- Solo para el harness: expone la cache de buffers para comprobar
-- que se reutilizan entre llamadas (misma identidad de cdata).
local function _debugResolveBuffers()
  return _bufCache
end

-- Test-only: reuse check for the resolver input buffers.
NativeMesher._debugResolveBuffers = _debugResolveBuffers

-- ============================================================================
-- resolveFlat(flat, tick): paso 2+3 del ataque de base.
-- ============================================================================
-- `flat` es una cadena TSF1 (ver MeshFlat.lua del mod TERRARIUM): `S`
-- aplanado en registros fijos de 32 B/celda + diccionarios de prototipos
-- shape/run. Es un dato plano, asi que cruza el canal del pool a un hilo
-- worker (las tablas S con closures no pueden) y tambien se puede guardar
-- en disco/prehornear. Aqui se reconstruyen fachadas S/map/waterShore
-- equivalentes y se corre el MISMO resolveChunk: misma geometria que la
-- via por tablas, sin duplicar la logica de resolucion en Rust ni en Lua.
--
-- Devuelve bloques { target=1|2, n=quads, verts=<cadena de n*96 bytes> }
-- (cadenas, no ByteData: un ByteData es userdata y Job.plain lo rechazaria
-- al volver del worker; el hilo principal crea el ByteData y lo empuja al
-- sink pack, que regenera los indices). tick opcional: devolver false
-- cancela entre filas/pases -> nil, "cancelled". Todo o nada.
--
-- Formato TSF1 v1 (little-endian), espejo de MeshFlat.lua:
--   "TSF1" u16 ver u16 W u16 H i16 tw i16 th i16 r u8 flags u8 pad
--   f32 grassBaseShade f32 waterBase f32 DEEP
--   u16 perRow u16 atlasW u16 atlasH i32 voidTile
--   u16 nProto u16 nRun u16 nMask u16 spanProto
--   u8 mapIdLen+mapId u8 tilesetLen+tilesetId
--   proto[]: u8 artLen+art u8 classLen+class u8 flags f32 h
--   run[]:   f32 h f32 rise f32 extent i16 front i16 north i16 roofRows u16
--   mask[]:  i32 x0 i32 z0 i32 x1 i32 z1
--   celda[W*H] 32 B: u16 proto u16 run i16 tile i16 ground i16 mapTile
--     i16 spanTile u8 flags u8 pad f32 height f32 bed i32 shore f32 clear u16
-- Celda (dx,dy) = tesela (dx-r-1, dy-r-1), como en resolveChunk.

local function flatReader(flat)
  local pos = 1
  local R = {}
  function R.bytes(n)
    local s = flat:sub(pos, pos + n - 1)
    if #s < n then error("TSF1 truncado", 0) end
    pos = pos + n
    return s
  end
  function R.u8()
    local b = flat:byte(pos)
    if not b then error("TSF1 truncado", 0) end
    pos = pos + 1
    return b
  end
  function R.u16()
    local a, b = flat:byte(pos, pos + 1)
    if not a or not b then error("TSF1 truncado", 0) end
    pos = pos + 2
    return a + b * 256
  end
  function R.i16()
    local v = R.u16()
    if v >= 32768 then v = v - 65536 end
    return v
  end
  function R.i32()
    local a, b, c, d = flat:byte(pos, pos + 3)
    if not d then error("TSF1 truncado", 0) end
    pos = pos + 4
    local v = a + b * 256 + c * 65536 + d * 16777216
    if v >= 2147483648 then v = v - 4294967296 end
    return v
  end
  function R.f32()
    -- love.data.unpack si existe (motor/worker); si no, IEEE-754 manual
    -- (harness sin LOVE). Mismo resultado para los valores del formato.
    if love and love.data and love.data.unpack then
      local v = love.data.unpack("<f", flat, pos)
      pos = pos + 4
      return v
    end
    local bits = R.i32()
    if bits < 0 then bits = bits + 4294967296 end
    local sign = 1
    if bits >= 2147483648 then sign = -1; bits = bits - 2147483648 end
    local exp = math.floor(bits / 8388608)
    local frac = bits % 8388608
    if exp == 255 then
      return frac == 0 and sign * math.huge or (0 / 0)
    end
    if exp == 0 then return sign * (frac / 8388608) * 2 ^ -126 end
    return sign * (1 + frac / 8388608) * 2 ^ (exp - 127)
  end
  function R.str8()
    return R.bytes(R.u8())
  end
  function R.pos() return pos end
  return R
end

-- Firma del diseno: resolveFlat(flat, rect, opts). El blob TSF1 de esta
-- implementacion ya viene recortado al slot (body/full con su anillo), asi
-- que rect es opcional y, si viene, se valida contra las dims del blob en
-- vez de recortar de nuevo. opts.tick devuelve false para cancelar.
-- Tambien se acepta resolveFlat(flat, tickFn) y flat como ByteData.
local function resolveFlat(flat, rect, opts)
  local tick = nil
  if type(rect) == "function" then tick, rect = rect, nil end
  if type(opts) == "table" and type(opts.tick) == "function" then
    tick = opts.tick
  end
  if type(flat) == "userdata" and flat.getString then
    flat = flat:getString()
  end
  if type(flat) ~= "string" or flat:sub(1, 4) ~= "TSF1" then
    return nil, "resolveFlat needs a TSF1 string"
  end
  local ok, result, err = pcall(function()
    local R = flatReader(flat)
    R.bytes(4)
    local ver, W, H = R.u16(), R.u16(), R.u16()
    -- v2 = v1 + trailer TSX1 (QUADS/SPRITES/RETAINED del mod): al
    -- resolver solo celdas se valida y se salta el trailer entero.
    if ver ~= 1 and ver ~= 2 then
      error("TSF1 version no soportada: " .. ver, 0)
    end
    if W < 1 or H < 1 or W > 4096 or H > 4096 then
      error("TSF1 dimensiones invalidas", 0)
    end
    local tw, th, r = R.i16(), R.i16(), R.i16()
    local headFlags = R.u8(); R.u8()
    local grassBaseShade, waterBase, deep = R.f32(), R.f32(), R.f32()
    local perRow, atlasW, atlasH = R.u16(), R.u16(), R.u16()
    local voidTile = R.i32()
    local nProto, nRun, nMask, spanProto = R.u16(), R.u16(), R.u16(), R.u16()
    local mapId, tilesetId = R.str8(), R.str8()

    local protos = {}
    for i = 1, nProto do
      local art, class = R.str8(), R.str8()
      local flags, h = R.u8(), R.f32()
      protos[i] = {
        art = art ~= "" and art or nil,
        class = class ~= "" and class or nil,
        h = h,
        authored = flags % 2 == 1 or nil,
        skipSideWall = math.floor(flags / 2) % 2 == 1 or nil,
        waterSurfaceOnly = math.floor(flags / 4) % 2 == 1 or nil,
      }
    end
    local runs = {}
    for i = 1, nRun do
      local h, rise, extent = R.f32(), R.f32(), R.f32()
      local front, north, roofRows = R.i16(), R.i16(), R.i16()
      R.u16()
      runs[i] = { h = h, rise = rise, extent = extent, front = front,
                  north = north, roofRows = roofRows }
    end
    local masks = {}
    for i = 1, nMask do
      masks[i] = { R.i32(), R.i32(), R.i32(), R.i32() }
    end
    if nMask == 0 then masks = nil end

    -- Celdas: fachadas con la misma forma que consume resolveChunk.
    -- Las rejillas numericas quedan como arrays planos indexados por
    -- celda (W*H numeros, sin objetos por celda); shape/run se comparten
    -- por prototipo. En un worker esto es todo el estado del mapa.
    local N = W * H
    local heights, beds, mapTiles, grassCells = {}, {}, {}, {}
    local S = {
      shapeAt = {}, tileAt = {}, ground = {}, skip = {}, covered = {},
      runs = {},
      outdoor = headFlags % 2 == 1 or nil,
      hideBareRing = math.floor(headFlags / 8) % 2 == 1 or nil,
      voidTile = voidTile >= 0 and voidTile or nil,
    }
    local shore, clear, spans = {}, {}, {}
    for dy = 0, H - 1 do
      local ty = dy - r - 1
      for dx = 0, W - 1 do
        local tx = dx - r - 1
        local ci = dy * W + dx + 1
        local k = keyOf(tx, ty)
        local proto, run = R.u16(), R.u16()
        local tile, ground, mapTile, spanTile =
          R.i16(), R.i16(), R.i16(), R.i16()
        local flags = R.u8(); R.u8()
        heights[ci], beds[ci] = R.f32(), R.f32()
        local sh, cl = R.i32(), R.f32()
        R.u16()
        if proto > 0 then S.shapeAt[k] = protos[proto] end
        if run > 0 then S.runs[k] = runs[run] end
        if tile >= 0 then S.tileAt[k] = tile end
        if ground >= 0 then S.ground[k] = ground end
        if flags % 2 == 1 then S.skip[k] = true end
        if math.floor(flags / 2) % 2 == 1 then S.covered[k] = true end
        if math.floor(flags / 4) % 2 == 1 then grassCells[ci] = true end
        if math.floor(flags / 8) % 2 == 1 then shore[k] = sh end
        if math.floor(flags / 16) % 2 == 1 then clear[k] = cl end
        mapTiles[ci] = mapTile >= 0 and mapTile or nil
        if spanTile >= 0 then spans[k] = spanTile end
      end
    end
    if ver == 2 then
      local trailer = flat:sub(R.pos())
      if trailer:sub(1, 4) ~= "TSX1" then
        error("TSF1 v2 sin trailer TSX1", 0)
      end
      -- totalLen del trailer: tras magic+ver+flags+identidad
      local idLen = trailer:byte(9) + trailer:byte(10) * 256
      local tp = 11 + idLen
      local total = trailer:byte(tp) + trailer:byte(tp + 1) * 256
        + trailer:byte(tp + 2) * 65536 + trailer:byte(tp + 3) * 16777216
      if total ~= #trailer then
        error("TSX1 longitud no coincide", 0)
      end
    elseif R.pos() - 1 ~= #flat then
      error("TSF1 longitud no coincide con la cabecera", 0)
    end

    local function cellIndex(tx, ty)
      local dx, dy = tx + r + 1, ty + r + 1
      if dx < 0 or dy < 0 or dx >= W or dy >= H then return nil end
      return dy * W + dx + 1
    end
    local map = {
      id = mapId,
      tileset = { id = tilesetId ~= "" and tilesetId or nil,
                  tilesPerRow = perRow, imageWidth = atlasW,
                  imageHeight = atlasH },
      tileAt = function(_, tx, ty)
        local ci = cellIndex(tx, ty)
        return ci and mapTiles[ci] or nil
      end,
      isGrassCell = function(_, cx, cy)
        -- La bandera se guardo por tesela con el mismo floor(tx*0.5) que
        -- usa resolveChunk; aqui se responde por la tesela par de la
        -- celda consultada (cx,cy) -> tesela (2cx,2cy) tiene la misma
        -- bandera que cualquier tesela de esa celda.
        local ci = cellIndex(cx * 2, cy * 2)
        return ci ~= nil and grassCells[ci] == true
      end,
    }
    local waterShore = {
      heightAt = function(tx, ty)
        local ci = cellIndex(tx, ty)
        return ci and heights[ci] or 0
      end,
      bedAt = function(tx, ty)
        local ci = cellIndex(tx, ty)
        return ci and beds[ci] or 0
      end,
      shore = shore, clear = clear, spans = spans,
      SPAN = spanProto > 0 and protos[spanProto] or nil,
      DEEP = deep,
    }

    local blocks, rerr = resolveChunk({
      map = map, S = S, tw = tw, th = th, r = r,
      isUrban = math.floor(headFlags / 2) % 2 == 1,
      isBeach = math.floor(headFlags / 4) % 2 == 1,
      waterShore = waterShore, grassBaseShade = grassBaseShade,
      waterBase = waterBase, tick = tick, masks = masks,
    })
    if not blocks then return nil, rerr end

    -- ByteData -> cadena (dato plano para volver del worker). Los indices
    -- no viajan: el sink pack del hilo principal los regenera por quad.
    local out = {}
    for i = 1, #blocks do
      local b = blocks[i]
      local verts = b.verts
      local bytes
      if type(verts) == "string" then
        bytes = verts:sub(1, b.n * 96)
      elseif type(verts) == "userdata" and verts.getString then
        bytes = verts:getString():sub(1, b.n * 96)
      elseif type(verts) == "cdata" then
        bytes = ffi.string(verts, b.n * 96)
      else
        return nil, "bloque de geometria no serializable"
      end
      if #bytes ~= b.n * 96 then
        return nil, "bloque de geometria truncado"
      end
      out[i] = { target = b.target, n = b.n, verts = bytes }
    end
    return out
  end)
  if not ok then return nil, tostring(result) end
  return result, err
end

-- [pack-columnas] Transposicion por columnas (stride 24) de un marco
-- del pack/aux antes de comprimir, y su inversa exacta al hidratar.
-- Entrada y salida son cadenas Lua del mismo tamano: el mod nunca ve
-- punteros. Sin libreria o con stride invalido devuelve nil+motivo y
-- el mod degrada a su transposicion Lua (correcta, mas lenta).
local MAX_SHUFFLE_BYTES = 64 * 1024 * 1024
local function shuffleColumns(data, stride, inverse)
  local okLib, why = checkLib()
  if not okLib then return nil, why end
  if type(data) ~= "string" then return nil, "shuffleColumns: cadena esperada" end
  if #data > MAX_SHUFFLE_BYTES then return nil, "shuffleColumns: marco enorme" end
  stride = math.floor(tonumber(stride) or 0)
  if stride < 2 or stride > 256 then return nil, "shuffleColumns: stride invalido" end
  if #data == 0 then return "" end
  local ffi = ffiOf()
  local src = ffi.new("uint8_t[?]", #data)
  ffi.copy(src, data, #data)
  local out = ffi.new("uint8_t[?]", #data)
  local rc = okLib.tm_shuffle_columns(src, #data, stride,
    inverse and 1 or 0, out, #data)
  if rc ~= 0 then
    return nil, ("tm_shuffle_columns devolvio %d"):format(rc)
  end
  return ffi.string(out, #data)
end

-- ---------------------------------------------------------------------------
-- Lotes de dibujo (interno del motor, NO va en NativeMesher.api:
-- la fachada del mod es mod.mesher:drawBatch* en el Loader y la
-- ejecuta src/mods/DrawBatch.lua). Simbolo aditivo de la dylib:
-- si falta (dylib anterior), la sonda devuelve nil + motivo y la
-- compactacion va en Lua con la misma semantica. No se sube
-- VERSION a proposito: ensureLib exige version exacta y subirla
-- dejaria sin mesher entero a quien actualice el fork antes de
-- recompilar la dylib.
-- ---------------------------------------------------------------------------
local drawBatchFn, drawBatchReason = nil, nil
function NativeMesher.drawBatchCompactProbe()
  if drawBatchFn ~= nil then
    return drawBatchFn or nil, drawBatchReason
  end
  local okLib, err = checkLib()
  if not okLib then
    drawBatchFn, drawBatchReason = false,
      "sin libreria nativa (" .. tostring(err) .. ")"
    return nil, drawBatchReason
  end
  local ok, fn = pcall(function()
    return okLib.tm_draw_batch_compact
  end)
  if not ok or fn == nil then
    drawBatchFn, drawBatchReason = false,
      "dylib sin tm_draw_batch_compact (anterior a lotes)"
    return nil, drawBatchReason
  end
  drawBatchFn = function(batch, visible, overrideTexId, scratch)
    local ffi = ffiOf()
    local visPtr, visLen = nil, 0
    local visBuf = nil
    if type(visible) == "string" then
      visBuf = ffi.new("uint8_t[?]", #visible)
      ffi.copy(visBuf, visible, #visible)
      visPtr, visLen = visBuf, #visible
    elseif type(visible) == "table" then
      visBuf = ffi.new("uint8_t[?]", #visible)
      for i = 1, #visible do
        visBuf[i - 1] = visible[i] and visible[i] ~= 0 and 1 or 0
      end
      visPtr, visLen = visBuf, #visible
    elseif visible ~= nil then
      return nil, "visibilidad no empaquetable"
    end
    local entriesPtr = ffi.cast("TmDrawEntry *",
      batch.packed.entries:getFFIPointer())
    local outPtr = ffi.cast("TmDrawOut *",
      batch.packed.out:getFFIPointer())
    local statsBuf = ffi.new("uint32_t[5]")
    local flags = batch.orderIndependent and 1 or 0
    local rc = fn(entriesPtr, batch.n, visPtr, visLen, flags,
      overrideTexId or 0, outPtr, batch.n, statsBuf)
    if rc < 0 then
      return nil, ("tm_draw_batch_compact devolvio %d"):format(rc)
    end
    for d = 1, rc do
      local o = outPtr[d - 1]
      scratch.entry[d] = tonumber(o.entry)
      scratch.first[d] = tonumber(o.first)
      scratch.count[d] = tonumber(o.count)
      scratch.instances[d] = tonumber(o.instances)
      scratch.flags[d] = tonumber(o.flags)
      scratch.texId[d] = tonumber(o.texture_id)
      scratch.modelId[d] = tonumber(o.model_id)
    end
    return rc, { visible = tonumber(statsBuf[0]),
      draws = tonumber(statsBuf[1]),
      coalesced = tonumber(statsBuf[2]),
      binds = tonumber(statsBuf[3]),
      modelSends = tonumber(statsBuf[4]), via = "nativo" }
  end
  drawBatchReason = nil
  return drawBatchFn, nil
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
  resolveChunk = resolveChunk,
  resolveFlat = resolveFlat,
  meshTrees = meshTrees,
  scanChunkBounds = scanChunkBounds,
  evalPoseBind = evalPoseBind,
  skinPartVerts = skinPartVerts,
  frustumCullAabbs = frustumCullAabbs,
  packInstanceMatrices = packInstanceMatrices,
  shuffleColumns = shuffleColumns,
}

return NativeMesher
