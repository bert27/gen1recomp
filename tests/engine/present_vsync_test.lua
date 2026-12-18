-- Present/vsync (frente C): guarda GC tras paso atómico,
-- bombeo estricto en solape, poll de queries acotado y
-- escritura incremental de ritmo.log. Cada bloque discrimina
-- contra la base fec245df (falla ahí, pasa con el arreglo).
-- Ejecutar desde la raíz del fork:
--   luajit tests/engine/present_vsync_test.lua
package.path = "./?.lua;./?/init.lua;" .. package.path

local checks, failures = 0, 0
local function check(cond, msg)
  checks = checks + 1
  if cond then
    print("ok " .. checks .. " - " .. msg)
  else
    failures = failures + 1
    print("FALLO " .. checks .. " - " .. msg)
  end
end

-- 1. Guarda GC: un paso atómico de 10 ms deja guarda de 6 ms
-- (antes capada a 3, por debajo del atómico real de 9-12 ms
-- de la sesión 20261218_141922) y el solape no entra con
-- restante de 5 ms; con restante ancho (8 ms) sí entra.
local GcSolape = require("src.core.GcSolape")
GcSolape.reset()
local ahora = 0
local reloj = function() return ahora end
local gcAtomico = function()
  ahora = ahora + 0.010 -- paso atómico de 10 ms
  return false
end
GcSolape.ejecutarPresupuesto(1.2, gcAtomico, reloj)
check(GcSolape.stats().guardaMs >= 5.9,
  "guarda tras atómico 10ms = 6ms (got "
    .. tostring(GcSolape.stats().guardaMs) .. ")")
local gcBarato = function()
  ahora = ahora + 0.0001
  return false
end
-- Fase 11,67 de 16,67: restante 5,0 ms < guarda 6 + 0,8.
ahora = 100.01167
local gastado, _, motivo = GcSolape.ejecutar({
  ahora = ahora, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 7, presentUltimoMs = 7,
  gc = gcBarato, clock = reloj,
})
check(gastado == 0 and motivo == "peor-paso-no-cabe",
  "solape estrecho tras atómico: cero (got "
    .. tostring(gastado) .. "/" .. tostring(motivo) .. ")")
-- Fase 8,67: restante 8,0 ms >= 6,8, entra con techo.
ahora = 100.00867
gastado = GcSolape.ejecutar({
  ahora = ahora, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 7, presentUltimoMs = 7,
  gc = gcBarato, clock = reloj,
})
check(gastado > 0, "solape ancho tras atómico: entra")

-- 2. Poll de queries acotado a 32 lecturas: 60 segmentos
-- disponibles se leen en dos polls, no de golpe tras present.
local GpuTimers = require("src.core.GpuTimers")
local relojGpu, activa, duraciones = 0, nil, {}
local gl = { ext = false, modo = "elapsed",
  bufInt = { [0] = 0 }, bufU64 = { [0] = 0 } }
function gl.beginQuery(_, id) activa = { id = id, ini = relojGpu } end
function gl.endQuery()
  duraciones[activa.id] = relojGpu - activa.ini
  activa = nil
end
function gl.getIv() return 1 end
function gl.getUi64(id) return duraciones[id] or 0 end
GpuTimers._setDepsForTest({ gl = gl })
for _ = 1, 60 do
  GpuTimers.beginPhase("dibujo")
  relojGpu = relojGpu + 1000000
  GpuTimers.endPhase("dibujo")
end
local leidas1 = GpuTimers.poll()
check(leidas1 <= 32,
  "poll acotado a 32 lecturas (got " .. tostring(leidas1) .. ")")
local leidas2 = GpuTimers.poll()
check(leidas1 + leidas2 == 60,
  "el atraso se lee en el poll siguiente (got "
    .. tostring(leidas1 + leidas2) .. ")")

-- 3. Bombeo estricto en solape: con trozo medio medido de
-- ~1 ms y presupuesto de 0,01 ms no empieza ni el primer
-- trozo; sin estricto (tras present) sí progresa.
local GpuUpload = require("src.mods.GpuUpload")
local now = 0
local fakeData = {
  newByteData = function(a)
    local str = type(a) == "string" and a or string.rep("\0", a)
    return { _str = str, _fake = true,
      getSize = function(self) return #self._str end,
      release = function() end }
  end,
  newDataView = function(data, off, size)
    return { _str = data._str:sub(off + 1, off + size),
      _fake = true,
      getSize = function(self) return #self._str end,
      release = function() end }
  end,
  pack = function(_, fmt, ...)
    local vals = { ... }
    local out = {}
    local n = tonumber(fmt:match("I(%d)"))
    for _, v in ipairs(vals) do
      for i = 0, n - 1 do
        out[#out + 1] = string.char(math.floor(v / 256 ^ i) % 256)
      end
    end
    return table.concat(out)
  end,
}
local function newMesh(_, nVerts)
  local mesh = { nVerts = nVerts, verts = {}, texture = "s" }
  function mesh:setVertices(_, startVert, count)
    now = now + 0.001 -- 1 ms por trozo
    self.verts[#self.verts + 1] = { start = startVert, count = count }
  end
  function mesh:setVertexMap() end
  function mesh:setDrawRange() end
  function mesh:setTexture(t) self.texture = t end
  function mesh:getVertexCount() return self.nVerts end
  function mesh:flush() end
  function mesh:release() end
  return mesh
end
GpuUpload._resetForTest()
GpuUpload._setDepsForTest({
  graphics = { newMesh = newMesh }, data = fakeData,
  clock = function() return now end, ffi = false,
})
local FORMAT = {
  { "VertexPosition", "float", 3 },
  { "VertexTexCoord", "float", 2 },
  { "VertexShade", "float", 1 },
}
local h = assert(GpuUpload.submit("m", "k",
  { format = FORMAT,
    blocks = { { data = string.rep("v", 20000 * 96),
      nVerts = 80000 } },
    quadIndices = true },
  { class = "visible" }))
GpuUpload.pump(2) -- trozos de 1 ms: sliceMsEma queda ~1
check(GpuUpload.poll("m", h).status == "pending",
  "bombeo inicial trocea la subida")
local antes = now
local gastadoEstricto = GpuUpload.pump(0.01, { estricto = true })
check(gastadoEstricto == 0 and now == antes,
  "estricto: trozo que no cabe no empieza (got "
    .. tostring(gastadoEstricto) .. ")")
local gastadoLibre = GpuUpload.pump(0.01)
check(gastadoLibre > 0 and now > antes,
  "sin estricto: el progreso sigue garantizado")

-- 4. ritmo.log incremental: la primera línea trunca con
-- write; las siguientes van por append de una línea, sin
-- reescribir el buffer entero en cada logLine.
local FramePacing = require("src.core.FramePacing")
local fichero, writes, appends, bytesWrite = nil, 0, 0, 0
love = { filesystem = {
  createDirectory = function() return true end,
  read = function() return fichero end,
  write = function(_, contenido)
    writes = writes + 1
    bytesWrite = bytesWrite + #contenido
    fichero = contenido
    return true
  end,
  append = function(_, contenido)
    appends = appends + 1
    fichero = (fichero or "") .. contenido
    return true
  end,
} }
FramePacing.reset()
for i, cap in ipairs({ 30, 60, 75, 90, 100, 120 }) do
  FramePacing.plan({ paced = true, visible = true, cap = cap,
    hz = 60, vsyncOn = true, gated = true,
    now = 500 + i, presentEnd = 500 + i })
end
check(writes == 1 and appends >= 5,
  "ritmo.log: 1 write inicial + appends (writes="
    .. writes .. " appends=" .. appends
    .. " bytesWrite=" .. bytesWrite .. ")")
check(fichero ~= nil
    and fichero:find("cap=30", 1, true) ~= nil
    and fichero:find("cap=120", 1, true) ~= nil
    and fichero:find("arranque del motor", 1, true) ~= nil,
  "ritmo.log conserva marcador y todas las líneas")
love = nil

-- 5. Regresión cap>panel / cap<panel (ya en motor-fps, se
-- fija aquí): cap120/panel60 duerme 0 en panel; cap60/
-- panel120 con trabajo ligero duerme por software.
FramePacing.reset()
local sleep, mode = FramePacing.plan({ paced = true,
  visible = true, cap = 120, hz = 60, vsyncOn = true,
  gated = true, now = 10, presentEnd = 10 })
check(sleep == 0 and mode == "panel",
  "cap120/panel60: panel, sin sleep software")
FramePacing.reset()
FramePacing.noteWork(0.006)
sleep, mode = FramePacing.plan({ paced = true, visible = true,
  cap = 60, hz = 120, vsyncOn = true, gated = true,
  now = 10, presentEnd = 10 })
check(mode == "software" and sleep > 0,
  "cap60/panel120 ligero: sleep software acotado")

if failures > 0 then
  print(failures .. " fallos de " .. checks)
  os.exit(1)
end
print("todo OK (" .. checks .. " comprobaciones)")
