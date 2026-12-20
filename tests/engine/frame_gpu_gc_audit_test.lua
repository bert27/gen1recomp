-- Auditoría fork rust: temporizadores GPU diferidos, GC
-- adaptativo de dueño único, clasificador de vblanks contra
-- presupuesto, ritmo.log por sesión y cola de subida GPU con
-- índices de blob + preempción por clase.
-- Uso: luajit tests/engine/frame_gpu_gc_audit_test.lua [raíz]
-- Apuntando a la base 36526af6 debe FALLAR (control viejo) y
-- con el staging pasar. Comprueba comportamiento, no detalles.

local raiz = (arg and arg[1]) or "."
package.path = raiz .. "/?.lua;" .. package.path

local fallos, total = 0, 0
local function check(cond, msg)
  total = total + 1
  if cond then print("ok   - " .. msg)
  else fallos = fallos + 1 print("FALLO- " .. msg) end
end
local function aprox(got, want, eps, msg)
  check(type(got) == "number" and math.abs(got - want) <= eps,
    ("%s (got %s, want ~%s)"):format(msg, tostring(got),
      tostring(want)))
end

-- love mínimo para FramePacing (ritmo.log en memoria).
local escrito = {}
_G.love = {
  timer = { getTime = function() return 100 end },
  filesystem = {
    createDirectory = function() end,
    read = function() return "[ritmo] sesion vieja cap=15\n" end,
    write = function(_, contenido) escrito[#escrito + 1] = contenido end,
  },
}

local FP = require("src.core.FramePacing")
local GcSolape = require("src.core.GcSolape")
-- Control viejo: sin las piezas nuevas, fallos contados, no crash.
FP.presupuestoSegundos = FP.presupuestoSegundos
  or function() return 0 end
FP.clasificaVblank = FP.clasificaVblank
  or function() return nil, 0 end
GcSolape.ejecutarPresupuesto = GcSolape.ejecutarPresupuesto
  or function() return 0, false, 0 end

-- Presupuesto que manda: mayor de cap y panel.
aprox(FP.presupuestoSegundos(120, 60), 1 / 60, 1e-9,
  "cap120/panel60: presupuesto 16,7 ms, no 8,3")
aprox(FP.presupuestoSegundos(30, 60), 1 / 30, 1e-9,
  "cap30/panel60: presupuesto 33,3 ms")
aprox(FP.presupuestoSegundos(60, 120), 1 / 60, 1e-9,
  "cap60/panel120: presupuesto 16,7 ms")
aprox(FP.presupuestoSegundos(0, 60), 1 / 60, 1e-9,
  "DISPLAY/panel60: presupuesto del panel")

-- Clasificador: fotograma normal cap>panel no es pérdida.
local clase, n = FP.clasificaVblank(16.7, 10, 1000 / 60)
check(clase == nil and n == 0,
  "intervalo = presupuesto: sin vblank perdido")
clase, n = FP.clasificaVblank(33.4, 10, 1000 / 60)
check(clase == "aTiempo" and n == 1,
  "33,4 ms llegando a los 10: perdido a tiempo (GPU/compositor)")
clase, n = FP.clasificaVblank(33.4, 20, 1000 / 60)
check(clase == "tarde" and n == 1,
  "33,4 ms llegando a los 20: perdido tarde (trabajo/sleep)")
clase, n = FP.clasificaVblank(50.1, 10, 1000 / 60)
check(clase == "aTiempo" and n == 2,
  "50,1 ms: dos vblanks perdidos contados")

-- ritmo.log por sesión: la primera línea trunca la sesión
-- anterior (no la siembra) y el marcador sale una sola vez.
FP.reset()
escrito = {}
FP.plan({ paced = true, visible = true, cap = 60, hz = 60,
  vsyncOn = true, gated = true, now = 100, presentEnd = 100 })
FP.plan({ paced = true, visible = true, cap = 30, hz = 60,
  vsyncOn = true, gated = true, now = 100, presentEnd = 100 })
local ultimo = escrito[#escrito] or ""
check(not ultimo:find("sesion vieja", 1, true),
  "ritmo.log: la sesión anterior no se mezcla")
check(ultimo:find("arranque del motor", 1, true) ~= nil
  and ultimo:find("truncado", 1, true) ~= nil,
  "ritmo.log: marcador de arranque fechado de la sesión")
local _, marcadores = ultimo:gsub("arranque del motor", "")
check(marcadores == 1, "ritmo.log: un solo marcador por sesión")

-- GC adaptativo: paso barato -> el trozo crece y caben menos
-- pasos; el gasto respeta el presupuesto más un paso.
GcSolape.reset()
local reloj = 0
local function relojFn() return reloj end
local pasosBaratos = 0
local gcBarato = function(_, trozo)
  pasosBaratos = pasosBaratos + 1
  reloj = reloj + trozo * 0.00002 -- 0,02 ms por KB
  return false
end
local gastado = GcSolape.ejecutarPresupuesto(0.6, gcBarato, relojFn)
check(gastado <= 0.75,
  ("GC barato: gasto acotado (%.2f ms)"):format(gastado))
check((GcSolape.stats().trozoKB or 0) > 2,
  "GC barato: el trozo crece desde 2 KB")
check(pasosBaratos < 15,
  ("GC barato: menos pasos que trozo fijo (%d)"):format(pasosBaratos))

-- GC caro: un paso atómico de 2 ms parte el trozo, sube la
-- guarda acotada y no se empieza otro paso que no cabe.
GcSolape.reset()
reloj = 0
local pasosCaros = 0
local gcCaro = function()
  pasosCaros = pasosCaros + 1
  reloj = reloj + 0.002
  return false
end
GcSolape.ejecutarPresupuesto(0.6, gcCaro, relojFn)
check(pasosCaros == 1, "GC caro: no empieza un segundo paso atómico")
check((GcSolape.stats().trozoKB or 0) == 1, "GC caro: trozo partido a 1 KB")
aprox((GcSolape.stats().guardaMs or 0), 2, 1e-9,
  "GC caro: guarda = peor paso reciente acotado")
-- La guarda decae con pasos baratos: no bloquea para siempre.
for _ = 1, 200 do
  reloj = reloj + 0.00001
  GcSolape.ejecutarPresupuesto(0.01, function()
    reloj = reloj + 0.00001 return true
  end, relojFn)
end
check((GcSolape.stats().guardaMs or 0) < 0.5,
  "GC: la guarda decae, no es el peor de la sesión")

-- Temporizadores GPU: lectura diferida sin sincronizar.
local okGT, GT = pcall(require, "src.core.GpuTimers")
check(okGT, "GpuTimers existe")
if okGT then
  local ahoraNs, disponible = 0, false
  local marcas = {}
  GT._setDepsForTest({ gl = {
    counter = function(id) marcas[id] = ahoraNs end,
    getIv = function() return disponible and 1 or 0 end,
    getUi64 = function(id) return marcas[id] end,
  } })
  GT.beginPhase("dibujo")
  GT.beginPhase("sombras") -- anidada dentro de dibujo
  ahoraNs = 3000000
  GT.endPhase("sombras")
  ahoraNs = 8000000
  GT.endPhase("dibujo")
  check(GT.poll() == 0, "GPU: sin resultado disponible no se lee")
  check(GT.lineaLog():find("sin-dato", 1, true) ~= nil,
    "GPU: sin lectura, sin-dato (no 0 inventado)")
  disponible = true
  check(GT.poll() == 2, "GPU: lectura diferida al estar disponible")
  local linea = GT.lineaLog()
  check(linea:find("dibujo=8.00ms", 1, true) ~= nil,
    "GPU: span dibujo 8 ms en [gpu]: " .. linea)
  check(linea:find("sombras=3.00ms", 1, true) ~= nil,
    "GPU: fase anidada sombras 3 ms")
  GT.beginPhase("nombre con espacios!")
  check(GT.stats().descartadas == 0,
    "GPU: nombre inválido ignorado sin contar descarte de pool")
end

-- Cola de subida: índices de blob + preempción por clase.
local okGU, GU = pcall(require, "src.mods.GpuUpload")
check(okGU, "GpuUpload existe")
if okGU then
  local mapas = {}
  local function nuevoMesh()
    return {
      setVertices = function() end,
      setVertexMap = function(_, view, dtype, count)
        mapas[#mapas + 1] = { view = view, dtype = dtype, count = count }
      end,
      flush = function() end, release = function() end,
      getVertexCount = function() return 8 end,
    }
  end
  local function byteData(data, off, len)
    if type(data) == "string" then
      return { _s = data, getSize = function() return #data end,
        release = function() end }
    end
    return { _off = off, _len = len,
      getSize = function() return len end, release = function() end }
  end
  GU._resetForTest()
  GU._setDepsForTest({
    graphics = { newMesh = function() return nuevoMesh() end },
    data = { newByteData = byteData, newDataView = byteData,
      pack = function(_, _, ...) return string.rep("\0", select("#", ...) * 2) end },
    clock = function() return 0 end,
  })
  local formato = { { "VertexPosition", "float", 3 } }
  local verts = string.rep("\0", 8 * 12)
  -- Índices blob con offset: uint32 x6 desde el byte 8.
  local hIdx, errIdx = GU.submit("mod", "blob", {
    format = formato, blocks = { { data = verts, nVerts = 8 } },
    index = { data = string.rep("\0", 32), byteOffset = 8,
      count = 6, dtype = "uint32" },
  }, { class = "visible" })
  check(hIdx ~= nil, "upload: índice de blob aceptado " .. tostring(errIdx))
  GU.pump(1e9)
  check(GU.poll("mod", hIdx).status == "ok",
    "upload: trabajo con índice blob termina ok")
  check(#mapas == 1 and mapas[1].dtype == "uint32"
    and mapas[1].count == 6 and mapas[1].view._off == 8,
    "upload: setVertexMap con vista/dtype/count del blob")
  local hMal = GU.submit("mod", "mal", {
    format = formato, blocks = { { data = verts, nVerts = 8 } },
    quadIndices = true,
    index = { data = string.rep("\0", 24), count = 6 },
  })
  check(hMal == nil, "upload: quadIndices+index excluyentes")
  local hFuera = GU.submit("mod", "fuera", {
    format = formato, blocks = { { data = verts, nVerts = 8 } },
    index = { data = string.rep("\0", 8), count = 6 },
  })
  check(hFuera == nil, "upload: índice fuera de rango rechazado")

  -- Preempción: prefetch en curso cede ante un visible.
  GU._resetForTest()
  GU._setDepsForTest({
    graphics = { newMesh = function() return nuevoMesh() end },
    data = { newByteData = byteData, newDataView = byteData,
      pack = function(_, _, ...) return string.rep("\0", select("#", ...) * 2) end },
    clock = function() return 0 end,
  })
  local vertsGrandes = string.rep("\0", 8000 * 12)
  local hPre = GU.submit("mod", "pre", {
    format = formato, blocks = { { data = vertsGrandes, nVerts = 8000 } },
    quadIndices = true,
  }, { class = "prefetch" })
  GU.pump(0) GU.pump(0) -- prefetch ya en curso
  local hVis = GU.submit("mod", "vis", {
    format = formato, blocks = { { data = verts, nVerts = 8 } },
    quadIndices = true,
  }, { class = "visible" })
  for _ = 1, 20 do
    GU.pump(0)
    if GU.poll("mod", hVis).status == "ok" then break end
  end
  check((GU.stats().preemptions or 0) >= 1,
    "upload: el prefetch en curso cede ante el visible")
  check(GU.poll("mod", hPre).status == "pending",
    "upload: el visible termina antes que el prefetch")
  check((GU.stats().queuedPrefetch or 0) == 1,
    "upload: stats por clase (prefetch en cola)")
end

print(("%d/%d ok, %d fallos"):format(total - fallos, total, fallos))
os.exit(fallos == 0 and 0 or 1)
