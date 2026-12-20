-- Registro de lotes de dibujo: validacion y arrays paralelos.
-- ============================================================================
-- Mitad de registro de src/mods/DrawBatch.lua (ejecucion alli).
-- Todo lo que entrega un mod es no confiable: se valida entero
-- antes de guardar nada y update es atomico (si la lista nueva
-- falla, el lote anterior sigue intacto). Las mallas/texturas/
-- modelos se deduplican por identidad/valor exacto y quedan con
-- referencia fuerte mientras el lote vive: no pueden liberarse
-- por GC a mitad de fotograma; release del lote las suelta.
-- El empaquetado de 32 B/entrada es el formato que consume
-- tm_draw_batch_compact en Rust; sin FFI/love.data no se
-- empaqueta y la compactacion va en Lua (mismo resultado).
-- ============================================================================

local Compact = require("src.mods.DrawBatchCompact")

-- ffi capturado al cargar el modulo (main.lua lo carga en el
-- arranque via DrawBatch.install, antes de que corra ningun
-- mod): un require("ffi") perezoso dentro de register, con la
-- cadena de llamada pasando por el mod, lo deniega el sandbox
-- y el empaquetado nativo quedaria muerto en silencio.
local ffiOk, ffi = pcall(require, "ffi")
local ffiErr = nil
if not ffiOk or type(ffi) ~= "table" then
  ffiErr = ffiOk and "ffi no es tabla" or tostring(ffi)
  ffi = nil
end

local Registry = {}
local batches, nextId = {}, 0
local deps = nil -- costura de tests: { data=, env= }

local function disabled()
  local env = deps and deps.env
  if env then return env.POKEPORT_NO_DRAW_BATCH == "1" end
  return os and os.getenv
    and os.getenv("POKEPORT_NO_DRAW_BATCH") == "1"
end

local function isObject(v, methods)
  if type(v) ~= "userdata" and type(v) ~= "table" then
    return false
  end
  for _, m in ipairs(methods) do
    if type(v[m]) ~= "function" then return false end
  end
  return true
end

-- Valida entradas y construye los arrays paralelos + objetos
-- deduplicados. Todo o nada: ante un error no se toca el lote
-- anterior (update atomico).
local function buildEntries(entries)
  if type(entries) ~= "table" or #entries < 1
      or #entries > Compact.MAX_ENTRIES then
    return nil, "entradas: tabla de 1 a "
      .. Compact.MAX_ENTRIES .. " esperada"
  end
  local b = { n = #entries, meshId = {}, texId = {},
    first = {}, count = {}, instances = {}, modelId = {},
    meshes = {}, textures = {}, models = {} }
  local meshIds, texIds, modelKeys = {}, {}, {}
  local anyModel, allModel = false, true
  for i, e in ipairs(entries) do
    if type(e) ~= "table"
        or not isObject(e.mesh, { "setDrawRange" }) then
      return nil, "entrada " .. i .. ": malla invalida"
    end
    if e.texture ~= nil
        and not isObject(e.texture, { "getWidth" }) then
      return nil, "entrada " .. i .. ": textura invalida"
    end
    -- NaN/inf/>u32: math.floor(NaN) pasa toda comparacion y el
    -- empaquetado u32 truncaba en silencio (nativo != Lua).
    local function enteroU32(v, defecto)
      local n = tonumber(v)
      if n == nil then return defecto end
      if n ~= n or n == math.huge or n == -math.huge
          or n < 0 or n > 4294967295 or n ~= math.floor(n) then
        return nil
      end
      return n
    end
    local first = enteroU32(e.first, 1)
    local count = enteroU32(e.count, 0)
    local inst = enteroU32(e.instances, 0)
    if not first or not count or not inst or first < 1
        or (count > 0 and first + count - 1 > 4294967295) then
      return nil, "entrada " .. i .. ": rango invalido"
    end
    if not meshIds[e.mesh] then
      b.meshes[#b.meshes + 1] = e.mesh
      meshIds[e.mesh] = #b.meshes
    end
    local texId = 0
    if e.texture then
      if not texIds[e.texture] then
        b.textures[#b.textures + 1] = e.texture
        texIds[e.texture] = #b.textures
      end
      texId = texIds[e.texture]
    end
    local modelId = 0
    if e.model ~= nil then
      anyModel = true
      if type(e.model) ~= "table" or #e.model < 16 then
        return nil, "entrada " .. i
          .. ": modelo de 16 numeros esperado"
      end
      local parts = {}
      for j = 1, 16 do
        if type(e.model[j]) ~= "number"
            or e.model[j] ~= e.model[j]
            or e.model[j] == math.huge
            or e.model[j] == -math.huge then
          return nil, "entrada " .. i
            .. ": modelo de 16 numeros esperado"
        end
        parts[j] = string.format("%.17g", e.model[j])
      end
      local key = table.concat(parts, ",")
      if not modelKeys[key] then
        local copy = {}
        for j = 1, 16 do copy[j] = e.model[j] end
        b.models[#b.models + 1] = copy
        modelKeys[key] = #b.models
      end
      modelId = modelKeys[key]
    else
      allModel = false
    end
    b.meshId[i], b.texId[i] = meshIds[e.mesh], texId
    b.first[i], b.count[i] = first, count
    b.instances[i], b.modelId[i] = inst, modelId
  end
  if anyModel and not allModel then
    return nil, "modelo: todas las entradas o ninguna"
  end
  b.hasModel = anyModel
  return b
end

-- Empaqueta las entradas para Rust (32 B/entrada). Sin FFI o sin
-- love.data queda packed=nil y la compactacion va en Lua, pero
-- SIEMPRE con motivo: packed=nil mudo dejaba el log en via=lua
-- motivo=- aunque la sonda nativa estuviera en verde.
local function causa(err)
  return tostring(err):gsub("%s+", "_"):sub(1, 80)
end
local function packEntries(b)
  local data = (deps and deps.data)
    or (love and love.data) or nil
  if not ffi then
    return nil, "sin-ffi (" .. causa(ffiErr or "sin detalle") .. ")"
  end
  if not data or not data.newByteData then
    return nil, "sin-love.data.newByteData"
  end
  local ok, bd = pcall(data.newByteData, b.n * 32)
  if not ok then
    return nil, "newByteData-entradas-fallo: " .. causa(bd)
  end
  if not bd then return nil, "newByteData-entradas-devolvio-nil" end
  if not bd.getFFIPointer then
    return nil, "ByteData-sin-getFFIPointer"
  end
  local okPtr, ptr = pcall(bd.getFFIPointer, bd)
  if not okPtr then
    return nil, "getFFIPointer-fallo: " .. causa(ptr)
  end
  if not ptr then return nil, "getFFIPointer-devolvio-nil" end
  local okOut, out = pcall(data.newByteData, b.n * 32)
  if okOut and out and not out.getFFIPointer then
    return nil, "ByteData-salida-sin-getFFIPointer"
  end
  if not okOut then
    return nil, "newByteData-salida-fallo: " .. causa(out)
  end
  if not out then return nil, "newByteData-salida-devolvio-nil" end
  local u32 = ffi.cast("uint32_t *", ptr)
  for i = 1, b.n do
    local o = (i - 1) * 8
    u32[o], u32[o + 1] = b.meshId[i], b.texId[i]
    u32[o + 2], u32[o + 3] = b.first[i], b.count[i]
    u32[o + 4], u32[o + 5] = b.instances[i], b.modelId[i]
    u32[o + 6], u32[o + 7] = 0, 0
  end
  return { entries = bd, out = out }
end

--- Registra un lote. spec: { name=, shader=|nil,
--- orderIndependent=bool, entries={...} }. Devuelve id|nil,err.
function Registry.register(modId, spec)
  if disabled() then
    return nil, ("apagado por POKEPORT_NO_DRAW_BATCH=1")
  end
  if type(spec) ~= "table" then return nil, ("spec invalida") end
  local name = spec.name
  if type(name) ~= "string" or #name < 1 or #name > 48
      or not name:match("^[%w_%-]+$") then
    return nil, ("nombre de lote invalido")
  end
  if spec.shader ~= nil
      and not isObject(spec.shader, { "send" }) then
    return nil, ("shader invalido")
  end
  local b, err = buildEntries(spec.entries)
  if not b then return nil, (err) end
  if b.hasModel and not spec.shader then
    return nil, ("modelo por entrada sin shader en el lote")
  end
  b.name, b.modId = name, modId
  b.shader = spec.shader
  b.orderIndependent = spec.orderIndependent == true
  b.packed, b.packedReason = packEntries(b)
  b.generation = 1
  nextId = nextId + 1
  batches[nextId] = b
  return nextId
end

--- Sustituye las entradas de un lote (atomico). true|nil,err.
function Registry.update(modId, batchId, entries)
  local b = batches[batchId]
  if not b or b.modId ~= modId then
    return nil, ("lote desconocido")
  end
  local nb, err = buildEntries(entries)
  if not nb then return nil, (err) end
  if nb.hasModel and not b.shader then
    return nil, ("modelo por entrada sin shader en el lote")
  end
  nb.name, nb.modId, nb.shader = b.name, b.modId, b.shader
  nb.orderIndependent = b.orderIndependent
  nb.packed, nb.packedReason = packEntries(nb)
  nb.generation = b.generation + 1
  batches[batchId] = nb
  return true
end

function Registry.release(modId, batchId)
  local b = batches[batchId]
  if not b or b.modId ~= modId then return false end
  batches[batchId] = nil
  return true
end


function Registry.get(modId, batchId)
  local b = batches[batchId]
  if not b or b.modId ~= modId then return nil end
  return b
end

function Registry.counts()
  local nBatches, nEntries = 0, 0
  for _, b in pairs(batches) do
    nBatches = nBatches + 1
    nEntries = nEntries + b.n
  end
  return nBatches, nEntries
end

function Registry._setDepsForTest(d)
  deps = d
  batches, nextId = {}, 0
end

return Registry
