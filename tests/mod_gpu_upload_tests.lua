-- Cola de subida GPU del motor (src/mods/GpuUpload.lua): batch troceado,
-- prioridades, cancelacion por epoca, indices quad cacheados y pool.
-- Sin LÖVE real: graficos/datos/reloj falsos inyectados; el reloj avanza
-- 1 ms por trozo de subida para comprobar el presupuesto.
-- Ejecutar desde la raiz del repo: luajit tests/mod_gpu_upload_tests.lua
package.path = "./?.lua;./?/init.lua;" .. package.path

local GpuUpload = require("src.mods.GpuUpload")

local checks, failures = 0, 0
local function check(cond, msg)
  checks = checks + 1
  if not cond then
    failures = failures + 1
    print("FALLO: " .. msg)
  end
end

-- ------- LÖVE falso
local now = 0
local meshesCreated = 0

local function newByteData(a, off, size)
  local str
  if type(a) == "number" then
    str = string.rep("\0", a)
  elseif type(a) == "string" then
    str = a
  elseif type(a) == "table" and a._str then
    str = a._str:sub((off or 0) + 1, (off or 0) + (size or #a._str))
  else
    error("newByteData falso: argumento no soportado")
  end
  -- userdata no se puede fabricar en Lua puro; la cola acepta tablas con
  -- getSize via blockSize solo si son userdata, asi que en el test los
  -- bloques entran como string y el ByteData falso es una tabla marcada.
  return { _str = str, _fake = true,
           getSize = function(self) return #self._str end,
           release = function() end }
end

-- blockSize exige userdata; para el test envolvemos: los bloques string
-- se convierten dentro de la cola con newByteData(string).
local fakeData = {
  newByteData = newByteData,
  newDataView = function(data, off, size)
    return { _str = data._str:sub(off + 1, off + size), _fake = true,
             getSize = function(self) return #self._str end,
             release = function() end }
  end,
  pack = function(_, fmt, ...)
    local vals = { ... }
    local out = {}
    local code = fmt:match("I(%d)")
    local n = tonumber(code)
    for _, v in ipairs(vals) do
      for i = 0, n - 1 do
        out[#out + 1] = string.char(math.floor(v / 256 ^ i) % 256)
      end
    end
    return table.concat(out)
  end,
}

local function newMesh(format, nVerts, mode, usage)
  meshesCreated = meshesCreated + 1
  local mesh = {
    format = format, nVerts = nVerts, mode = mode, usage = usage,
    verts = {}, vertexMap = nil, drawRange = nil, flushed = false,
    released = false, texture = "sentinel",
  }
  function mesh:setVertices(view, startVert, count)
    now = now + 0.001 -- 1 ms por trozo: el reloj del presupuesto
    local str = view._str or view
    self.verts[#self.verts + 1] =
      { start = startVert, count = count, bytes = #str, data = str }
  end
  function mesh:setVertexMap(view, dtype, count)
    self.vertexMap = { data = view._str, dtype = dtype, count = count }
  end
  function mesh:setDrawRange(a, b) self.drawRange = { a, b } end
  function mesh:setTexture(t) self.texture = t end
  function mesh:getVertexCount() return self.nVerts end
  function mesh:flush() self.flushed = true end
  function mesh:release() self.released = true end
  return mesh
end

local function reset()
  GpuUpload._resetForTest()
  now = 0
  meshesCreated = 0
  GpuUpload._setDepsForTest({
    graphics = { newMesh = newMesh },
    data = fakeData,
    clock = function() return now end,
    ffi = false, -- camino pack, determinista en el harness
  })
end

local FORMAT = {
  { "VertexPosition", "float", 3 },
  { "VertexTexCoord", "float", 2 },
  { "VertexShade", "float", 1 },
} -- stride 24, el de TERRARIUM

local function quadBlock(nQuads, fillByte)
  return { data = string.rep(fillByte or "v", nQuads * 96),
           nVerts = nQuads * 4 }
end

local function drainAll()
  for _ = 1, 10000 do
    if not GpuUpload.hasWork() then return end
    GpuUpload.pump(1000)
  end
  error("la cola no se vacia")
end

-- ------- subida basica troceada + indices
reset()
check(GpuUpload.available(), "available con graficos falsos")
local h = assert(GpuUpload.submit("terrarium", "chunk1",
  { format = FORMAT, blocks = { quadBlock(2000) }, quadIndices = true },
  { class = "visible" }))
check(GpuUpload.poll("terrarium", h).status == "pending", "pendiente al enviar")
-- Presupuesto 1 ms: crear es gratis en el reloj falso y dobla el
-- trozo adaptativo a 128 KiB, el primer trozo de vertices cuesta
-- 1 ms y el deadline corta antes de terminar los 8000 vertices.
-- (Con 2 ms ya terminaba entera: el test quedo rojo al llegar el
-- trozo adaptativo global.)
GpuUpload.pump(1)
check(GpuUpload.poll("terrarium", h).status == "pending",
  "el presupuesto trocea la subida")
drainAll()
local res = GpuUpload.poll("terrarium", h)
check(res.status == "ok" and res.mesh ~= nil, "malla lista tras drenar")
local mesh = res.mesh
check(mesh.nVerts == 8000, "vertices exactos, sin cubeta si no hay pool")
local covered = 0
for _, v in ipairs(mesh.verts) do
  check(v.start == covered + 1, "rangos contiguos desde 1")
  check(v.bytes == v.count * 24, "bytes = vertices * stride")
  covered = covered + v.count
end
check(covered == 8000, "todos los vertices subidos una vez")
check(mesh.vertexMap ~= nil and mesh.vertexMap.dtype == "uint16",
  "8000 vertices <= 65535: indices uint16")
check(mesh.vertexMap.count == 12000, "indices = quads * 6")
check(mesh.flushed, "flush al terminar")
check(GpuUpload.poll("terrarium", h).mesh == nil,
  "poll consume la malla una sola vez")

-- Patron de indices exacto (uint16 para esta malla).
local function readIdx(data, i, dtype)
  local n = dtype == "uint16" and 2 or 4
  local v = 0
  for b = n, 1, -1 do
    v = v * 256 + data:byte(i * n + b)
  end
  return v
end
local expect = { 0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7 }
for i, e in ipairs(expect) do
  check(readIdx(mesh.vertexMap.data, i - 1, mesh.vertexMap.dtype) == e,
    "indice quad " .. i)
end
local last = 2000 * 4 - 4
check(readIdx(mesh.vertexMap.data, 11999, mesh.vertexMap.dtype) == last + 3,
  "ultimo indice quad")

-- ------- prioridad: visible antes que prefetch aunque llegue despues
reset()
local hPre = assert(GpuUpload.submit("m", "pre",
  { format = FORMAT, blocks = { quadBlock(10) } },
  { class = "prefetch", priority = 0 }))
local hVis = assert(GpuUpload.submit("m", "vis",
  { format = FORMAT, blocks = { quadBlock(10) } },
  { class = "visible", priority = 99 }))
GpuUpload.pump(0) -- un solo trozo: crear la primera malla
check(GpuUpload.stats("m").running == 1, "una malla en curso")
drainAll()
check(GpuUpload.poll("m", hVis).status == "ok", "visible termina")
check(GpuUpload.poll("m", hPre).status == "ok", "prefetch termina despues")

-- ------- dedupe y cancelacion por epoca
reset()
local h1 = assert(GpuUpload.submit("m", "k",
  { format = FORMAT, blocks = { quadBlock(5000) } }, {}))
local h1b = assert(GpuUpload.submit("m", "k",
  { format = FORMAT, blocks = { quadBlock(5000) } }, {}))
check(h1 == h1b, "dedupe por clave devuelve el mismo trabajo")
GpuUpload.pump(1) -- empieza (crear + primer trozo)
GpuUpload.bumpEpoch("m")
drainAll()
check(GpuUpload.poll("m", h1).status == "cancelled",
  "bumpEpoch cancela lo en curso en el siguiente trozo")
local h2 = assert(GpuUpload.submit("m", "k2",
  { format = FORMAT, blocks = { quadBlock(4) } }, {}))
GpuUpload.cancel("m", h2)
check(GpuUpload.poll("m", h2).status == "cancelled",
  "cancel en cola es inmediato")

-- ------- validacion: errores blandos, nunca crash
reset()
local bad, badErr = GpuUpload.submit("m", "bad",
  { format = FORMAT, blocks = { { data = "xx", nVerts = 100 } } }, {})
check(bad == nil and type(badErr) == "string",
  "bloque mas pequeno que nVerts*stride se rechaza")
bad = GpuUpload.submit("m", "bad2",
  { format = { { "X", "float", 9 } }, blocks = { quadBlock(1) } }, {})
check(bad == nil, "formato invalido se rechaza")
bad = GpuUpload.submit("m", "",
  { format = FORMAT, blocks = { quadBlock(1) } }, {})
check(bad == nil, "clave vacia se rechaza")
check(GpuUpload.poll("m", {}).status == "error",
  "poll de handle ajeno es error blando")
check(GpuUpload.poll("otro", h2).status == "error",
  "poll de otro mod es error blando")

-- ------- pool opt-in: reutiliza y acota el rango de dibujo
reset()
local hp = assert(GpuUpload.submit("m", "pool1",
  { format = FORMAT, blocks = { quadBlock(100) }, quadIndices = true,
    pool = true }, {}))
drainAll()
local pooled = GpuUpload.poll("m", hp).mesh
check(pooled.nVerts == 1024, "pool crea en cubeta potencia de dos")
check(pooled.drawRange[1] == 1 and pooled.drawRange[2] == 600,
  "drawRange = indices reales, no la cubeta")
check(GpuUpload.releaseMesh("m", pooled, FORMAT, "static"),
  "releaseMesh acepta la malla en el pool")
check(pooled.texture == nil, "el pool suelta la textura")
local createdBefore = meshesCreated
local hp2 = assert(GpuUpload.submit("m", "pool2",
  { format = FORMAT, blocks = { quadBlock(50) }, quadIndices = true,
    pool = true }, {}))
drainAll()
local reused = GpuUpload.poll("m", hp2).mesh
check(reused == pooled and meshesCreated == createdBefore,
  "la segunda malla reutiliza la del pool sin crear otra")
check(GpuUpload.stats("m").poolHits == 1, "poolHits cuenta la reutilizacion")
check(reused.drawRange[2] == 300, "drawRange se reajusta al reutilizar")

-- Sin pool, releaseMesh libera de verdad si el tamano no es cubeta.
reset()
local hn = assert(GpuUpload.submit("m", "exact",
  { format = FORMAT, blocks = { quadBlock(100) } }, {}))
drainAll()
local exact = GpuUpload.poll("m", hn).mesh
check(not GpuUpload.releaseMesh("m", exact, FORMAT, "static")
  and exact.released, "malla exacta no entra en el pool: release real")

-- ------- uploadNow sincrono y pumpSlack acotado
reset()
local nowMesh, nowErr = GpuUpload.uploadNow("m",
  { format = FORMAT, blocks = { quadBlock(3000) }, quadIndices = true })
check(nowMesh ~= nil and nowMesh.nVerts == 12000,
  "uploadNow devuelve la malla terminada: " .. tostring(nowErr))
reset()
local hs = assert(GpuUpload.submit("m", "slack",
  { format = FORMAT, blocks = { quadBlock(20000) } }, {}))
local spent = GpuUpload.pumpSlack(0.0005) -- 0,5 ms: por debajo del minimo
check(spent == 0 and GpuUpload.poll("m", hs).status == "pending",
  "pumpSlack no arranca con holgura ridicula")
spent = GpuUpload.pumpSlack(0.016) -- 16 ms de holgura, techo 4 ms
check(spent > 0 and spent <= 5,
  "pumpSlack gasta como mucho el techo + un trozo: " .. spent)
check(GpuUpload.stats("m").slackMsTotal == spent,
  "slackMsTotal acumula lo gastado en holgura")
drainAll()
check(GpuUpload.poll("m", hs).status == "ok", "la malla de slack termina")

-- ------- indices uint32 al pasar de 65535 vertices, y crecimiento cache
reset()
local big = assert(GpuUpload.submit("m", "big",
  { format = FORMAT, blocks = { quadBlock(20000) }, quadIndices = true }, {}))
drainAll()
local bigMesh = GpuUpload.poll("m", big).mesh
check(bigMesh.vertexMap.dtype == "uint32"
  and bigMesh.vertexMap.count == 120000, "uint32 sobre 65535 vertices")
check(readIdx(bigMesh.vertexMap.data, 119999, "uint32") == 79999,
  "ultimo indice uint32 exacto")
local small = assert(GpuUpload.submit("m", "small",
  { format = FORMAT, blocks = { quadBlock(3) }, quadIndices = true }, {}))
drainAll()
local smallMesh = GpuUpload.poll("m", small).mesh
check(smallMesh.vertexMap.dtype == "uint16"
  and smallMesh.vertexMap.count == 18, "uint16 en malla pequena tras la grande")

-- ------- [fuga-memoria] terminales no retienen spec; lapidas acotadas
reset()
local handles = {}
for i = 1, 600 do
  handles[i] = assert(GpuUpload.submit("m", "fuga" .. i,
    { format = FORMAT, blocks = { quadBlock(4) }, quadIndices = true }, {}))
  drainAll()
  check(GpuUpload.poll("m", handles[i]).status == "ok", "fuga termina " .. i)
end
local stFuga = GpuUpload.stats("m")
check(stFuga.retainedJobs == 0,
  "ningun trabajo terminal retiene spec: " .. stFuga.retainedJobs)
check(stFuga.tombstones <= 256,
  "lapidas acotadas a 256: " .. stFuga.tombstones)
check(handles[600].spec == nil, "handle terminal sin spec")
check(GpuUpload.poll("m", handles[600]).status == "ok",
  "segundo poll de lapida reciente sigue ok")
check(GpuUpload.poll("m", handles[1]).status == "error",
  "lapida expulsada es error blando, no retencion eterna")
-- cancelado en cola tampoco retiene
reset()
local hc = assert(GpuUpload.submit("m", "cancel-fuga",
  { format = FORMAT, blocks = { quadBlock(4) } }, {}))
GpuUpload.cancel("m", hc)
check(hc.spec == nil and GpuUpload.stats("m").retainedJobs == 0,
  "cancelado en cola suelta la spec")
check(GpuUpload.poll("m", hc).status == "cancelled", "cancelado responde")

print(string.format("%d checks, %d fallos", checks, failures))
os.exit(failures == 0 and 0 or 1)
