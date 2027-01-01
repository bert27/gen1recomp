-- Cola de subida GPU del motor (batch nativo de mallas para mods "mesh").
-- ============================================================================
-- Por que existe: los workers (MeshWorker) ya construyen la geometria fuera
-- del hilo principal y la entregan como ByteData, pero love.graphics solo
-- existe en el hilo principal (restriccion de LÖVE, no de este fork), asi
-- que newMesh/setVertices/setVertexMap caen siempre en el hilo que dibuja.
-- Hasta ahora ese coste lo pagaba el mod dentro de su pump en update,
-- troceado con su propio presupuesto, compitiendo con el trabajo del
-- fotograma aunque el cap/vsync dejara hueco libre despues de present().
--
-- Esto NO es un contexto GL compartido ni un VBO adoptable: LÖVE no expone
-- el VBO de un Mesh ni permite crear objetos graficos en un worker, y un
-- dibujo GL crudo obligaria a replicar shader/estado/canvas por plataforma
-- (OpenGL en escritorio, GLES en Android/Anbernic, sin GL en iOS/LÖVE 12).
-- Lo que si puede hacer el fork, y el mod no, es bombear la subida en la
-- holgura del cap (main.lua, tras present(), sin tocar love.run) y
-- ofrecer un batch unico con prioridades, cancelacion por epoca, indices
-- quad cacheados y pool opcional de mallas.
--
-- Contrato: el mod envia bloques ByteData/string ya terminados (mismo
-- formato de vertice que usaria en newMesh) y recoge el Mesh listo con
-- poll(). Nada se recorta: mismos vertices, mismos indices, mismo usage.
-- Ante cualquier error el trabajo termina en "error" y el mod cae a su
-- finish() sincrono de siempre; POKEPORT_NO_GPU_UPLOAD=1 apaga la cola
-- entera (available() == false) para bisectar en campo.
--
-- Seguridad: detras del permiso "mesh" (Loader), validacion de tamanos
-- antes de tocar la GPU, sin ffi/cdata/punteros hacia el mod. La FFI, si
-- esta, solo se usa aqui dentro para rellenar el buffer de indices quad
-- cacheado; sin FFI se genera con love.data.pack como hasta ahora.
-- ============================================================================

local GpuUpload = {}

local CLASS_RANK = { visible = 0, neighbor = 1, prefetch = 2 }
local MAX_QUEUED_PER_MOD = 512
local MAX_BLOCKS = 4096
local MAX_VERTS = 4 * 1024 * 1024
local MAX_BYTES = 128 * 1024 * 1024
local MAX_ATTRIBS = 8
local MAX_STRIDE = 64
-- Trozo de subida por llamada a setVertices: acota el exceso sobre el
-- presupuesto a UN trozo (64 KiB ~ 2730 vertices de 24 B). El mod troceaba
-- a 2048 vertices con un Budget.check() (reloj) entre trozos; aqui el
-- reloj solo se mira entre trozos y el presupuesto manda el motor.
local SLICE_BYTES = 64 * 1024
local SLICE_BYTES_MAX = 512 * 1024 -- crece si el trozo sale barato
local INDEX_SLICE_QUADS = 16384
local SLACK_FRACTION = 0.35  -- el slice de GC gasta de la misma holgura
local SLACK_MAX_MS = 4       -- techo por fotograma aunque sobre hueco
local SLACK_MIN_MS = 0.8     -- por debajo no merece la pena ni empezar

local deps = nil -- costura de tests: { graphics=, data=, clock=, ffi= }

local function graphics()
  if deps and deps.graphics then return deps.graphics end
  return love and love.graphics or nil
end

local function loveData()
  if deps and deps.data then return deps.data end
  return love and love.data or nil
end

local function clock()
  if deps and deps.clock then return deps.clock() end
  if love and love.timer and love.timer.getTime then
    return love.timer.getTime()
  end
  return os.clock()
end

local ffiMod = nil
local ffiTried = false
local function ffi()
  if deps and deps.ffi ~= nil then return deps.ffi or nil end
  if not ffiTried then
    ffiTried = true
    local ok, mod = pcall(require, "ffi")
    if ok and type(mod) == "table" then ffiMod = mod end
  end
  return ffiMod
end

local state = nil
local function freshState()
  return {
    queue = {}, jobs = {}, byKey = {}, epochs = {},
    nextId = 0, seq = 0, current = nil,
    done = 0, failed = 0, cancelled = 0, slices = 0,
    preemptions = 0,
    -- [mesher-present] Trozo aprendido GLOBAL (antes por trabajo:
    -- cada job nuevo empezaba en 64 KiB, doblaba en ~3 trozos
    -- baratos hasta 512 KiB y repetia el atomico de sincronizacion
    -- de 28-64 ms de la sesion 20261218_105955; el aprendizaje se
    -- perdia al terminar el trabajo). Techo aprendido tras un
    -- trozo caro y prediccion EMA para no empezar un paso que no
    -- cabe en el presupuesto restante.
    tombstones = {}, -- trabajos terminales (lapida sin spec), FIFO acotada
    sliceBytes = SLICE_BYTES, sliceTecho = SLICE_BYTES_MAX,
    sliceMsEma = nil, pasosDiferidos = 0, conversiones = 0,
    baratosDesdeTecho = 0,
    bytes = 0, msTotal = 0, msWorstSlice = 0, slackMsTotal = 0,
    pool = {}, poolBytes = 0, poolHits = 0, poolMisses = 0,
    indexCache = {}, -- dtype -> { data=ByteData, filledQuads=n }
  }
end
local function ensureState()
  if not state then state = freshState() end
  return state
end

local envDisabled = nil -- entorno inmutable en el proceso
local function disabled()
  if envDisabled == nil then
    envDisabled = os.getenv
      and os.getenv("POKEPORT_NO_GPU_UPLOAD") ~= nil or false
  end
  return envDisabled
end

function GpuUpload.available()
  if disabled() then return false end
  local g, d = graphics(), loveData()
  return g ~= nil and type(g.newMesh) == "function"
    and d ~= nil and type(d.newByteData) == "function"
end

function GpuUpload.hasWork()
  return state ~= nil and (state.current ~= nil or #state.queue > 0)
end

-- ------- validacion de la especificacion

local TYPE_BYTES = { float = 4, byte = 1, short = 2, ushort = 2, int = 4 }

local function formatInfo(format)
  if type(format) ~= "table" or #format == 0 or #format > MAX_ATTRIBS then
    return nil, "formato de vertice invalido"
  end
  local stride, parts = 0, {}
  for i, attr in ipairs(format) do
    if type(attr) ~= "table" or type(attr[1]) ~= "string"
       or not TYPE_BYTES[attr[2]]
       or type(attr[3]) ~= "number" or attr[3] < 1 or attr[3] > 4
       or attr[3] ~= math.floor(attr[3]) then
      return nil, "atributo de vertice invalido"
    end
    stride = stride + TYPE_BYTES[attr[2]] * attr[3]
    parts[i] = attr[1] .. ":" .. attr[2] .. ":" .. attr[3]
  end
  if stride <= 0 or stride > MAX_STRIDE then
    return nil, "stride de vertice fuera de rango"
  end
  return stride, table.concat(parts, ",")
end

local function blockSize(data)
  if type(data) == "string" then return #data end
  if type(data) == "userdata" and type(data.getSize) == "function" then
    local ok, size = pcall(data.getSize, data)
    if ok and type(size) == "number" then return size end
  end
  return nil
end

local function validateSpec(spec)
  if type(spec) ~= "table" then return nil, "falta la especificacion" end
  local stride, sigOrErr = formatInfo(spec.format)
  if not stride then return nil, sigOrErr end
  if type(spec.blocks) ~= "table" or #spec.blocks == 0
     or #spec.blocks > MAX_BLOCKS then
    return nil, "bloques invalidos"
  end
  local blocks, totalVerts, totalBytes = {}, 0, 0
  for i, b in ipairs(spec.blocks) do
    if type(b) ~= "table" then return nil, "bloque invalido" end
    local size = blockSize(b.data)
    local nVerts = tonumber(b.nVerts)
    local byteOffset = tonumber(b.byteOffset) or 0
    if not size or not nVerts or nVerts <= 0
       or nVerts ~= math.floor(nVerts)
       or byteOffset < 0 or byteOffset ~= math.floor(byteOffset)
       or byteOffset + nVerts * stride > size then
      return nil, "bloque fuera de rango"
    end
    totalVerts = totalVerts + nVerts
    totalBytes = totalBytes + nVerts * stride
    if totalVerts > MAX_VERTS or totalBytes > MAX_BYTES then
      return nil, "malla demasiado grande para la cola"
    end
    blocks[i] = { data = b.data, byteOffset = byteOffset, nVerts = nVerts }
  end
  -- Índices de blob (hidratación prebuilt: el blob trae sus
  -- índices uint32 arbitrarios, no el patrón quad): sin esto la
  -- hidratación no podía usar la cola y pagaba setVertices/
  -- setVertexMap síncronos en el hilo principal (12-43 ms por
  -- llamada con la cola GPU llena, sesión 10:56). spec.index =
  -- { data=ByteData|string, byteOffset=, count=, dtype= }.
  -- Excluyente con quadIndices. Los valores no se validan uno a
  -- uno (sería recorrer el blob en CPU, lo que se evita): es el
  -- mismo contrato que el setVertexMap directo del mod.
  local index = nil
  if spec.index ~= nil then
    if spec.quadIndices then
      return nil, "quadIndices e index son excluyentes"
    end
    local idx = spec.index
    if type(idx) ~= "table" then return nil, "index invalido" end
    local dtype = idx.dtype or "uint32"
    if dtype ~= "uint16" and dtype ~= "uint32" then
      return nil, "dtype de indices invalido"
    end
    local elemBytes = dtype == "uint16" and 2 or 4
    local size = blockSize(idx.data)
    local count = tonumber(idx.count)
    local byteOffset = tonumber(idx.byteOffset) or 0
    if not size or not count or count <= 0
       or count ~= math.floor(count)
       or byteOffset < 0 or byteOffset ~= math.floor(byteOffset)
       or byteOffset + count * elemBytes > size
       or count * elemBytes > MAX_BYTES then
      return nil, "indices fuera de rango"
    end
    index = { data = idx.data, byteOffset = byteOffset,
      count = count, dtype = dtype, bytes = count * elemBytes }
  end
  local usage = spec.usage or "static"
  if usage ~= "static" and usage ~= "dynamic" and usage ~= "stream" then
    return nil, "usage invalido"
  end
  return {
    format = spec.format, stride = stride, sig = sigOrErr,
    blocks = blocks, nVerts = totalVerts, bytes = totalBytes,
    quadIndices = spec.quadIndices == true, index = index,
    usage = usage, pool = spec.pool == true,
  }
end

-- ------- pool opcional de mallas (opt-in por trabajo: spec.pool)
-- Reutilizar evita glGenBuffers/glDeleteBuffers y la asignacion del VBO al
-- desalojar/reentrar en un mapa. Cubeta potencia de dos con setDrawRange;
-- techo de bytes para no retener VRAM sin limite. Apagado por defecto
-- porque sobrescribir un Mesh "static" puede salir mas caro que crear uno
-- nuevo segun el driver: se activa y se mide en juego, no se impone.

local function poolCapBytes()
  local mb = os.getenv and tonumber(os.getenv("POKEPORT_GPU_POOL_MB"))
  if mb and mb >= 0 then return mb * 1024 * 1024 end
  return 24 * 1024 * 1024
end

local function bucketVerts(nVerts)
  local b = 1024
  while b < nVerts do b = b * 2 end
  return b
end

local function poolTake(job)
  local st = ensureState()
  local bucket = bucketVerts(job.spec.nVerts)
  local key = job.spec.sig .. "|" .. bucket .. "|" .. job.spec.usage
  local list = st.pool[key]
  if list and #list > 0 then
    local mesh = table.remove(list)
    st.poolBytes = math.max(0, st.poolBytes - bucket * job.spec.stride)
    st.poolHits = st.poolHits + 1
    return mesh, bucket
  end
  st.poolMisses = st.poolMisses + 1
  return nil, bucket
end

--- Devuelve una malla a la cola para reutilizarla (en vez de release()).
--- format es el mismo que se envio en el trabajo; sin el no se puede
--- saber la firma y la malla se libera como siempre.
function GpuUpload.releaseMesh(modId, mesh, format, usage)
  if not mesh then return false end
  local stride, sig = formatInfo(format)
  local okCount, count = false, nil
  if mesh.getVertexCount then
    okCount, count = pcall(mesh.getVertexCount, mesh)
  end
  if not stride or not okCount or type(count) ~= "number" or count <= 0
     or bucketVerts(count) ~= count then
    if mesh.release then pcall(mesh.release, mesh) end
    return false
  end
  local st = ensureState()
  local bytes = count * stride
  if st.poolBytes + bytes > poolCapBytes() then
    if mesh.release then pcall(mesh.release, mesh) end
    return false
  end
  if mesh.setTexture then pcall(mesh.setTexture, mesh, nil) end
  local key = sig .. "|" .. count .. "|" .. (usage or "static")
  st.pool[key] = st.pool[key] or {}
  st.pool[key][#st.pool[key] + 1] = mesh
  st.poolBytes = st.poolBytes + bytes
  return true
end

-- ------- indices quad cacheados (patron 0,1,2,0,2,3)
-- Un solo ByteData creciente por tipo; el prefijo ya rellenado es valido
-- para cualquier malla menor, asi que setVertexMap copia desde una vista
-- sin regenerar indices por malla (el mod ya cacheaba uint16; aqui tambien
-- uint32 y el relleno va troceado dentro del presupuesto).

local function indexDtype(nVerts)
  return nVerts <= 65535 and "uint16" or "uint32"
end

local function fillIndexSlice(job, dtype, fromQuad, toQuad)
  local st = ensureState()
  local cache = st.indexCache[dtype]
  local d = loveData()
  local elemBytes = dtype == "uint16" and 2 or 4
  local needBytes = toQuad * 6 * elemBytes
  if not cache then
    cache = { data = nil, filledQuads = 0, parts = nil }
    st.indexCache[dtype] = cache
  end
  local f = ffi()
  if f and cache.data and cache.data.getFFIPointer
     and (cache.capQuads or 0) >= toQuad then
    local ptr = f.cast(dtype == "uint16" and "uint16_t *" or "uint32_t *",
      cache.data:getFFIPointer())
    for q = fromQuad, toQuad - 1 do
      local base, o = q * 4, q * 6
      ptr[o] = base; ptr[o + 1] = base + 1; ptr[o + 2] = base + 2
      ptr[o + 3] = base; ptr[o + 4] = base + 2; ptr[o + 5] = base + 3
    end
    cache.filledQuads = toQuad
    return true
  end
  if f and d and d.newByteData then
    -- Primera vez o crecimiento: ByteData nuevo del tamano exacto pedido
    -- (crece al doble para amortizar) y relleno completo en este trozo;
    -- el llamador acota toQuad por presupuesto antes de llegar aqui solo
    -- cuando ya hay buffer, asi que el crecimiento se hace de una vez
    -- pero su coste es memcpy/FFI, no Lua por indice.
    local quadsCap = math.max(toQuad, (cache.filledQuads or 0) * 2)
    local data = d.newByteData(quadsCap * 6 * elemBytes)
    if not data or not data.getFFIPointer then return false end
    local ptr = f.cast(dtype == "uint16" and "uint16_t *" or "uint32_t *",
      data:getFFIPointer())
    for q = 0, toQuad - 1 do
      local base, o = q * 4, q * 6
      ptr[o] = base; ptr[o + 1] = base + 1; ptr[o + 2] = base + 2
      ptr[o + 3] = base; ptr[o + 4] = base + 2; ptr[o + 5] = base + 3
    end
    if cache.data and cache.data.release then
      pcall(cache.data.release, cache.data)
    end
    cache.data = data
    cache.filledQuads = toQuad
    cache.capQuads = quadsCap
    return true
  end
  -- Sin FFI: generar por partes con pack (camino viejo del mod). Si el
  -- cache ya se materializo para una malla menor, las partes viejas ya no
  -- estan: se regenera desde cero hasta toQuad (solo al crecer).
  if not (d and d.pack and d.newByteData) then return false end
  if cache.data and not cache.parts and fromQuad > 0 then
    fromQuad = 0
    cache.filledQuads = 0
  end
  local code = dtype == "uint16" and "I2" or "I4"
  local fmt = "<" .. string.rep(code, 6 * 256)
  cache.parts = cache.parts or {}
  local q = fromQuad
  while q < toQuad do
    local take = math.min(256, toQuad - q)
    local vals = {}
    for i = 0, take - 1 do
      local base = (q + i) * 4
      local o = i * 6
      vals[o + 1] = base; vals[o + 2] = base + 1; vals[o + 3] = base + 2
      vals[o + 4] = base; vals[o + 5] = base + 2; vals[o + 6] = base + 3
    end
    local useFmt = take == 256 and fmt
      or ("<" .. string.rep(code, 6 * take))
    cache.parts[#cache.parts + 1] = d.pack("string", useFmt,
      (table.unpack or unpack)(vals))
    q = q + take
  end
  cache.filledQuads = toQuad
  if toQuad >= job.indexQuads then
    cache.data = d.newByteData(table.concat(cache.parts))
    cache.parts = nil
    cache.capQuads = toQuad
  end
  return true
end

-- ------- maquina de estados de un trabajo (un trozo por llamada)

-- [fuga-memoria] Un trabajo terminal no puede retener su spec:
-- blocks[].data/index.data son los blobs enteros de la malla y
-- jobs/byKey nunca se podaban, asi que cada subida de la sesion
-- dejaba su blob residente para siempre (GB en sesiones largas,
-- invisible en collectgarbage si es ByteData). Al terminar se
-- suelta la spec y queda una lapida pequena (status/err/conteos)
-- para que poll siga respondiendo; las lapidas se acotan FIFO.
local MAX_TOMBSTONES = 256
local function retireJob(job)
  if job.retired then return end
  job.retired = true
  local spec = job.spec
  if spec then
    job.doneBytes = spec.bytes
    job.doneVerts = spec.nVerts
    job.doneIndices = spec.index and spec.index.count
      or (spec.quadIndices
        and math.floor(spec.nVerts / 4) * 6 or nil)
  end
  job.spec = nil
  local st = ensureState()
  local dedupeKey = job.modId .. "\0" .. job.key
  if st.byKey[dedupeKey] == job then st.byKey[dedupeKey] = nil end
  st.tombstones[#st.tombstones + 1] = job
  while #st.tombstones > MAX_TOMBSTONES do
    local old = table.remove(st.tombstones, 1)
    if st.jobs[old.id] == old then st.jobs[old.id] = nil end
  end
end

local function failJob(job, err)
  local st = ensureState()
  if job.mesh then
    if job.spec.pool then
      GpuUpload.releaseMesh(job.modId, job.mesh, job.spec.format,
        job.spec.usage)
    elseif job.mesh.release then
      pcall(job.mesh.release, job.mesh)
    end
    job.mesh = nil
  end
  job.status = "error"
  job.err = tostring(err)
  st.failed = st.failed + 1
  if st.current == job then st.current = nil end
  retireJob(job)
end

local function cancelJob(job)
  local st = ensureState()
  if job.mesh then
    if job.spec.pool then
      GpuUpload.releaseMesh(job.modId, job.mesh, job.spec.format,
        job.spec.usage)
    elseif job.mesh.release then
      pcall(job.mesh.release, job.mesh)
    end
    job.mesh = nil
  end
  job.status = "cancelled"
  st.cancelled = st.cancelled + 1
  if st.current == job then st.current = nil end
  retireJob(job)
end

-- Devuelve true si el trabajo termino (ok/error/cancelado).
local function stepJob(job)
  local st = ensureState()
  if job.cancelled or job.epoch ~= (st.epochs[job.modId] or 0) then
    cancelJob(job)
    return true
  end
  local g, d = graphics(), loveData()
  local spec = job.spec

  if job.phase == "create" then
    local mesh, bucket
    if spec.pool then mesh, bucket = poolTake(job) end
    if not mesh then
      local verts = spec.pool and bucket or spec.nVerts
      local ok, created = pcall(g.newMesh, spec.format, verts,
        "triangles", spec.usage)
      if not ok or not created then
        failJob(job, created or "newMesh fallo")
        return true
      end
      mesh = created
    end
    job.mesh = mesh
    job.phase = "verts"
    job.blockIdx, job.blockDone, job.atVert = 1, 0, 0
    return false
  end

  if job.phase == "verts" then
    local block = spec.blocks[job.blockIdx]
    if not block then
      job.phase = (spec.quadIndices or spec.index)
        and "indices" or "finish"
      if spec.quadIndices then
        job.indexQuads = math.floor(spec.nVerts / 4)
        job.indexDone = 0
      end
      return false
    end
    -- String -> ByteData una sola vez, como paso PROPIO: antes la
    -- conversion del bloque entero y el setVertices del trozo
    -- caian en el mismo paso atomico y el presupuesto no podia
    -- parar entre ambos. El bucle de pump sigue en el mismo
    -- presupuesto si queda hueco: no se pierde un fotograma.
    if type(block.data) == "string" then
      local ok, bd = pcall(d.newByteData, block.data)
      if not ok or not bd then
        failJob(job, bd or "newByteData fallo")
        return true
      end
      block.data = bd
      block.owned = true
      st.conversiones = st.conversiones + 1
      return false
    end
    local remaining = block.nVerts - job.blockDone
    local sliceVerts = math.max(1,
      math.floor((st.sliceBytes or SLICE_BYTES) / spec.stride))
    local take = math.min(sliceVerts, remaining)
    local byteOff = block.byteOffset + job.blockDone * spec.stride
    local bytes = take * spec.stride
    local view, releaseView = nil, false
    if byteOff == 0 and take == block.nVerts then
      view = block.data
    elseif d.newDataView then
      local ok, v = pcall(d.newDataView, block.data, byteOff, bytes)
      if not ok or not v then failJob(job, v or "newDataView fallo"); return true end
      view, releaseView = v, true
    else
      local ok, v = pcall(d.newByteData, block.data, byteOff, bytes)
      if not ok or not v then failJob(job, v or "newByteData fallo"); return true end
      view, releaseView = v, true
    end
    local ok, err = pcall(job.mesh.setVertices, job.mesh, view,
      job.atVert + 1, take)
    if releaseView and view.release then pcall(view.release, view) end
    if not ok then failJob(job, err); return true end
    st.bytes = st.bytes + bytes
    job.blockDone = job.blockDone + take
    job.atVert = job.atVert + take
    if job.blockDone >= block.nVerts then
      if block.owned and block.data.release then
        pcall(block.data.release, block.data)
      end
      job.blockIdx = job.blockIdx + 1
      job.blockDone = 0
    end
    return false
  end

  if job.phase == "indices" and spec.index then
    -- setVertexMap es atómico (sin offset que trocear): una
    -- llamada con vista sobre el blob, dentro del presupuesto
    -- del bombeo y en la ventana de solape/tras present, no en
    -- mitad del update del mod. String -> ByteData una vez.
    local idx = spec.index
    if type(idx.data) == "string" then
      local ok, bd = pcall(d.newByteData, idx.data)
      if not ok or not bd then
        failJob(job, bd or "newByteData de indices fallo")
        return true
      end
      idx.data, idx.owned = bd, true
      st.conversiones = st.conversiones + 1
      return false -- conversion y setVertexMap, pasos separados
    end
    local view, releaseView = idx.data, false
    if idx.byteOffset > 0 or idx.bytes < (blockSize(idx.data) or 0) then
      if d.newDataView then
        local ok, v = pcall(d.newDataView, idx.data,
          idx.byteOffset, idx.bytes)
        if not ok or not v then failJob(job, v or "newDataView de indices fallo"); return true end
        view, releaseView = v, true
      else
        local ok, v = pcall(d.newByteData, idx.data,
          idx.byteOffset, idx.bytes)
        if not ok or not v then failJob(job, v or "newByteData de indices fallo"); return true end
        view, releaseView = v, true
      end
    end
    local ok, err = pcall(job.mesh.setVertexMap, job.mesh, view,
      idx.dtype, idx.count)
    if releaseView and view.release then pcall(view.release, view) end
    if idx.owned and idx.data.release then
      pcall(idx.data.release, idx.data)
      idx.owned = false
    end
    if not ok then failJob(job, err); return true end
    st.bytes = st.bytes + idx.bytes
    job.phase = "finish"
    return false
  end

  if job.phase == "indices" then
    local dtype = indexDtype(spec.nVerts)
    local cache = st.indexCache[dtype]
    local filled = cache and cache.filledQuads or 0
    if filled < job.indexQuads then
      local toQuad = math.min(job.indexQuads,
        math.max(filled, job.indexDone) + INDEX_SLICE_QUADS)
      local ok, err = pcall(fillIndexSlice, job, dtype,
        math.max(filled, job.indexDone), toQuad)
      if not ok or err == false then
        failJob(job, err or "indices quad no disponibles")
        return true
      end
      job.indexDone = toQuad
      return false
    end
    cache = st.indexCache[dtype]
    local nIdx = job.indexQuads * 6
    local elemBytes = dtype == "uint16" and 2 or 4
    local view, releaseView = cache.data, false
    if cache.capQuads and cache.capQuads > job.indexQuads
       and d.newDataView then
      local ok, v = pcall(d.newDataView, cache.data, 0, nIdx * elemBytes)
      if ok and v then view, releaseView = v, true end
    end
    local ok, err = pcall(job.mesh.setVertexMap, job.mesh, view, dtype, nIdx)
    if releaseView and view.release then pcall(view.release, view) end
    if not ok then failJob(job, err); return true end
    st.bytes = st.bytes + nIdx * elemBytes
    job.phase = "finish"
    return false
  end

  -- finish: rango de dibujo (pool) y flush para que la subida no caiga
  -- en el primer dibujo si el driver la difiere.
  if spec.pool and job.mesh.setDrawRange then
    local count = spec.index and spec.index.count
      or spec.quadIndices and (math.floor(spec.nVerts / 4) * 6)
      or spec.nVerts
    -- [falsos-verdes] Si setDrawRange falla, la malla dibuja el
    -- rango entero del pool (vertices de otro trabajo) y el job se
    -- daba por ok. Fallo = job fallido con motivo, como el resto.
    local okRange, errRange = pcall(job.mesh.setDrawRange, job.mesh, 1, count)
    if not okRange then failJob(job, errRange); return true end
  end
  if job.mesh.flush and not job.flushHecho then
    -- Flush como paso propio: si el presupuesto se agoto en el
    -- paso anterior, pump para antes del flush y este cae en la
    -- holgura tras present, no pegado al setVertexMap atomico.
    local okFlush, errFlush = pcall(job.mesh.flush, job.mesh)
    if not okFlush then
      -- No marcar hecho ni ok: se re-sondea en el siguiente pump y
      -- se nombra una vez por job.
      if not job.flushWarned then
        job.flushWarned = true
        print("[gpu-upload] flush=no motivo=" .. tostring(errFlush)
          .. " se re-sondea")
      end
      return false
    end
    job.flushHecho = true
    return false
  end
  job.status = "ok"
  job.resultMesh = job.mesh
  job.mesh = nil
  st.done = st.done + 1
  if st.current == job then st.current = nil end
  retireJob(job)
  return true
end

local function jobLess(a, b, now)
  local ra, rb = CLASS_RANK[a.class] or 1, CLASS_RANK[b.class] or 1
  if ra == 2 and now - a.queuedAt > 5 then ra = 1 end
  if rb == 2 and now - b.queuedAt > 5 then rb = 1 end
  if ra ~= rb then return ra < rb end
  if a.priority ~= b.priority then return a.priority < b.priority end
  return a.seq < b.seq
end

--- submit(modId, key, spec, opts) -> handle | nil, err
--- spec: { format=, blocks={{data=ByteData|string, byteOffset=, nVerts=}},
---         quadIndices=bool | index={data=, byteOffset=, count=,
---         dtype="uint32"|"uint16"}, usage="static", pool=bool }
--- opts: { priority=number (menor primero), class="visible"|"neighbor"|"prefetch" }
function GpuUpload.submit(modId, key, spec, opts)
  if not GpuUpload.available() then
    return nil, "cola de subida GPU no disponible"
  end
  if type(key) ~= "string" or key == "" or #key > 128 then
    return nil, "la subida necesita una clave acotada"
  end
  local clean, err = validateSpec(spec)
  if not clean then return nil, err end
  opts = type(opts) == "table" and opts or {}
  local st = ensureState()
  local dedupeKey = modId .. "\0" .. key
  local existing = st.byKey[dedupeKey]
  if existing and (existing.status == "queued"
     or existing.status == "running") then
    existing.priority = tonumber(opts.priority) or existing.priority
    if CLASS_RANK[opts.class] then existing.class = opts.class end
    return existing
  end
  local queued = 0
  for _, job in ipairs(st.queue) do
    if job.modId == modId then queued = queued + 1 end
  end
  if queued >= MAX_QUEUED_PER_MOD then
    return nil, "cuota de cola de subida superada"
  end
  st.nextId = st.nextId + 1
  st.seq = st.seq + 1
  local job = {
    id = st.nextId, seq = st.seq, modId = modId, key = key,
    spec = clean, status = "queued", phase = "create",
    priority = tonumber(opts.priority) or 0,
    class = CLASS_RANK[opts.class] and opts.class or "neighbor",
    epoch = st.epochs[modId] or 0, queuedAt = clock(),
  }
  st.jobs[job.id] = job
  st.byKey[dedupeKey] = job
  st.queue[#st.queue + 1] = job
  return job
end

function GpuUpload.poll(modId, handle)
  local st = state
  if not st or type(handle) ~= "table" or handle.modId ~= modId
     or st.jobs[handle.id] ~= handle then
    return { status = "error", err = "trabajo de subida desconocido" }
  end
  if handle.status == "ok" then
    local mesh = handle.resultMesh
    handle.resultMesh = nil -- consumo unico, como MeshWorker.poll
    -- [mesher-present] Conteos sin tabla: el mod contaba indices
    -- con mesh:getVertexMap(), que copia el mapa entero a una
    -- tabla Lua por malla (deuda GC de la sesion 105955: hasta
    -- 121924 KB y paso GC peor de 42,71 ms) solo para hacer #mapa.
    -- El motor sabe el count que paso a setVertexMap y los
    -- vertices validados; el mod los contrasta con lo esperado
    -- y solo cae a getVertexMap con un fork viejo sin estos
    -- campos (motivo en su log, re-sondeo en cada subida).
    return { status = "ok", mesh = mesh, bytes = handle.doneBytes,
      nVerts = handle.doneVerts, nIndices = handle.doneIndices }
  elseif handle.status == "error" then
    return { status = "error", err = handle.err }
  elseif handle.status == "cancelled" then
    return { status = "cancelled" }
  end
  return { status = "pending" }
end

function GpuUpload.cancel(modId, handle)
  if not state or type(handle) ~= "table" or handle.modId ~= modId then
    return false
  end
  if handle.status == "queued" then
    for i, job in ipairs(state.queue) do
      if job == handle then table.remove(state.queue, i) break end
    end
    -- Un trabajo preemptado vuelve a la cola ya con Mesh creado:
    -- cancelar debe liberarlo (cancelJob), no solo marcarlo.
    cancelJob(handle)
  elseif handle.status == "running" then
    handle.cancelled = true -- se aborta en el siguiente trozo
  end
  return true
end

--- Invalida lo encolado/en curso del mod (cambio de mapa), como MeshWorker.
function GpuUpload.bumpEpoch(modId)
  local st = ensureState()
  st.epochs[modId] = (st.epochs[modId] or 0) + 1
  for i = #st.queue, 1, -1 do
    if st.queue[i].modId == modId then
      local job = table.remove(st.queue, i)
      cancelJob(job) -- libera el Mesh si venía preemptado
    end
  end
  if st.current and st.current.modId == modId then
    st.current.cancelled = true
  end
  return st.epochs[modId]
end

--- Bombea la cola hasta budgetMs (hilo principal). Siempre avanza al
--- menos un trozo si hay trabajo: sin eso, un presupuesto ridiculo
--- dejaria lo visible sin subir para siempre. Devuelve ms gastados y
--- trabajos terminados en esta llamada.
-- opts.estricto (bombeo en solape antes de present): si el
-- trozo medio ya medido no cabe en el presupuesto, no se
-- empieza ni el primer trozo. Sin esto el primer trozo corre
-- siempre (progreso garantizado) y un trozo atómico de
-- sincronización con la cola GPU llena (12-34 ms en el
-- episodio proxy) empujaba present un vblank entero. El
-- progreso sigue garantizado fuera del solape: pumpSlack
-- tras present y uploadNow llaman sin estricto.
function GpuUpload.pump(budgetMs, opts)
  if not GpuUpload.hasWork() then return 0, 0 end
  if not GpuUpload.available() then return 0, 0 end
  local st = ensureState()
  if opts and opts.estricto and st.sliceMsEma
      and st.sliceMsEma > math.max(0, tonumber(budgetMs) or 0) then
    st.pasosDiferidos = st.pasosDiferidos + 1
    return 0, 0
  end
  -- Preempción por clase: la cola ordena por clase/prioridad
  -- (jobLess), pero el trabajo en curso nunca cedía: un visible
  -- enviado mientras un prefetch grande estaba a medias esperaba
  -- a que terminara entero, inversión de prioridad a grano de
  -- trabajo. Al entrar a bombear, si lo mejor encolado es de
  -- clase estrictamente mejor que lo en curso, lo en curso
  -- vuelve a la cola con su fase/trozo intactos y se retoma
  -- después. Solo por clase (no por prioridad dentro de la
  -- clase) para no oscilar entre trabajos visibles.
  if st.current and #st.queue > 0 then
    local ahora = clock()
    local mejor = nil
    for _, job in ipairs(st.queue) do
      if not mejor or jobLess(job, mejor, ahora) then mejor = job end
    end
    local rango = function(job)
      local r = CLASS_RANK[job.class] or 1
      if r == 2 and ahora - job.queuedAt > 5 then r = 1 end
      return r
    end
    if mejor and rango(mejor) < rango(st.current) then
      st.current.status = "queued"
      st.queue[#st.queue + 1] = st.current
      st.current = nil
      st.preemptions = st.preemptions + 1
    end
  end
  local start = clock()
  local deadline = start + math.max(0, tonumber(budgetMs) or 0) / 1000
  local finished = 0
  local pasosEstePump = 0
  -- Ordenar UNA vez por pump con el mismo `now`: antes cada
  -- trabajo que terminaba reordenaba la cola entera con un
  -- comparador que llamaba clock() en cada comparacion (orden
  -- inconsistente ademas) y table.remove(queue,1) desplazaba
  -- O(n) por trabajo. Cabeza local + compactacion al salir;
  -- nadie encola durante el pump (hilo principal, stepJob
  -- interno), la preempcion de arriba ya dejo la cola cerrada.
  local queueHead, queueLen = 1, #st.queue
  if queueLen > 1 then
    local ahora = clock()
    table.sort(st.queue, function(a, b)
      return jobLess(a, b, ahora) end)
  end
  while true do
    -- [mesher-present] No empezar un paso que no cabe: antes el
    -- deadline solo se miraba DESPUES del paso, asi un paso
    -- empezado a epsilon del limite pagaba su atomico entero
    -- (presupuesto visible 2 ms, resumes de 28-64 ms). Con la
    -- prediccion EMA del paso, el exceso queda acotado al primer
    -- paso del pump (sin el no avanzaria nunca lo visible).
    if pasosEstePump > 0 and st.sliceMsEma
        and clock() + st.sliceMsEma / 1000 > deadline then
      st.pasosDiferidos = st.pasosDiferidos + 1
      break
    end
    if not st.current then
      local job = st.queue[queueHead]
      if not job then break end
      st.queue[queueHead] = nil
      queueHead = queueHead + 1
      if job.cancelled or job.epoch ~= (st.epochs[job.modId] or 0) then
        job.status = "cancelled"
        st.cancelled = st.cancelled + 1
        finished = finished + 1
      else
        job.status = "running"
        st.current = job
      end
    end
    if st.current then
      local sliceStart = clock()
      local done = stepJob(st.current)
      local sliceMs = (clock() - sliceStart) * 1000
      st.slices = st.slices + 1
      pasosEstePump = pasosEstePump + 1
      st.sliceMsEma = st.sliceMsEma
        and st.sliceMsEma + (sliceMs - st.sliceMsEma) * 0.3
        or sliceMs
      -- Trozo adaptativo GLOBAL con techo aprendido: si subir sale
      -- casi gratis, trozos mayores ahorran DataViews; si un trozo
      -- duele (>2 ms: sincronizacion con la cola GPU llena), el
      -- trozo cae a un cuarto y el techo a la mitad, y el techo
      -- solo se re-sondea de 16 KiB en 16 KiB con trozos baratos.
      -- Antes era por trabajo y sin techo: cada mapa repetia la
      -- subida a 512 KiB y el mismo atomico.
      local cur = st.sliceBytes or SLICE_BYTES
      if sliceMs < 0.25 then
        -- Re-sondeo del techo lento (1 de cada 32 trozos
        -- baratos): subirlo en cada trozo barato volvia a cruzar
        -- el muro de sincronizacion en el mismo trabajo.
        st.baratosDesdeTecho = (st.baratosDesdeTecho or 0) + 1
        if st.baratosDesdeTecho >= 32 then
          st.baratosDesdeTecho = 0
          st.sliceTecho = math.min(SLICE_BYTES_MAX,
            (st.sliceTecho or SLICE_BYTES_MAX) + 16 * 1024)
        end
        if cur < st.sliceTecho then
          st.sliceBytes = math.min(st.sliceTecho, cur * 2)
        end
      elseif sliceMs > 2 and cur > 16 * 1024 then
        st.baratosDesdeTecho = 0
        st.sliceTecho = math.max(16 * 1024, math.floor(cur / 2))
        st.sliceBytes = math.max(16 * 1024, math.floor(cur / 4))
      end
      if sliceMs > st.msWorstSlice then st.msWorstSlice = sliceMs end
      if done then finished = finished + 1 end
    end
    if clock() >= deadline then break end
    if not st.current and queueHead > queueLen then break end
  end
  if queueHead > 1 then
    local resto = {}
    for i = queueHead, queueLen do resto[#resto + 1] = st.queue[i] end
    st.queue = resto
  end
  local spentMs = (clock() - start) * 1000
  st.msTotal = st.msTotal + spentMs
  return spentMs, finished
end

--- Bombeo en la holgura del cap (main.lua tras present): fraccion de la
--- holgura con techo y reserva, para no comerse el vblank ni el slice de
--- GC que love.run ejecuta despues de la misma holgura. Devuelve ms.
function GpuUpload.pumpSlack(slackSeconds)
  local slackMs = math.max(0, (tonumber(slackSeconds) or 0) * 1000)
  if slackMs < SLACK_MIN_MS or not GpuUpload.hasWork() then return 0 end
  local budgetMs = math.min(SLACK_MAX_MS, slackMs * SLACK_FRACTION)
  local spent = GpuUpload.pump(budgetMs)
  if state then state.slackMsTotal = state.slackMsTotal + spent end
  return spent
end

--- Batch sincrono: mismo camino, sin ceder. Para pantallas de carga o
--- mallas pequenas donde encolar solo anadiria un fotograma de espera.
function GpuUpload.uploadNow(modId, spec)
  local handle, err = GpuUpload.submit(modId,
    "now:" .. tostring(ensureState().nextId + 1), spec,
    { class = "visible", priority = -1e9 })
  if not handle then return nil, err end
  -- Bombear hasta que ESTE trabajo termine; los de delante en la cola
  -- (mas prioritarios o ya en curso) terminan antes, que es lo correcto.
  while handle.status == "queued" or handle.status == "running" do
    GpuUpload.pump(1e9)
  end
  local res = GpuUpload.poll(modId, handle)
  if res.status == "ok" then return res.mesh end
  return nil, res.err or res.status
end

function GpuUpload.stats(modId)
  local st = state
  local s = {
    available = GpuUpload.available(),
    queued = 0, running = 0,
    done = st and st.done or 0, failed = st and st.failed or 0,
    cancelled = st and st.cancelled or 0,
    slices = st and st.slices or 0, bytes = st and st.bytes or 0,
    msTotal = st and st.msTotal or 0,
    msWorstSlice = st and st.msWorstSlice or 0,
    slackMsTotal = st and st.slackMsTotal or 0,
    poolBytes = st and st.poolBytes or 0,
    poolHits = st and st.poolHits or 0,
    poolMisses = st and st.poolMisses or 0,
    preemptions = st and st.preemptions or 0,
    sliceBytes = st and st.sliceBytes or SLICE_BYTES,
    sliceTecho = st and st.sliceTecho or SLICE_BYTES_MAX,
    sliceMsEma = st and st.sliceMsEma or 0,
    pasosDiferidos = st and st.pasosDiferidos or 0,
    conversiones = st and st.conversiones or 0,
    queuedVisible = 0, queuedNeighbor = 0, queuedPrefetch = 0,
    retainedJobs = 0, tombstones = st and #st.tombstones or 0,
  }
  if st then
    for _, job in ipairs(st.queue) do
      if not modId or job.modId == modId then
        s.queued = s.queued + 1
        if job.class == "visible" then
          s.queuedVisible = s.queuedVisible + 1
        elseif job.class == "prefetch" then
          s.queuedPrefetch = s.queuedPrefetch + 1
        else
          s.queuedNeighbor = s.queuedNeighbor + 1
        end
      end
    end
    if st.current and (not modId or st.current.modId == modId) then
      s.running = 1
    end
    for _, job in pairs(st.jobs) do
      if job.spec and (not modId or job.modId == modId) then
        s.retainedJobs = s.retainedJobs + 1
      end
    end
  end
  return s
end

-- Costuras de test (sin LÖVE real): inyectar graficos/datos/reloj falsos.
function GpuUpload._setDepsForTest(d) deps = d end
function GpuUpload._resetForTest()
  state = nil
  deps = nil
  envDisabled = nil
end

return GpuUpload
