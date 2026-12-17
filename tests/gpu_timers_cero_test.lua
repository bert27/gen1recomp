-- Sesion 213859: marcas a cero no dan verde. Ejecutar desde
-- la raiz del fork: lua tests/gpu_timers_cero_test.lua
local root = arg and arg[0] and arg[0]:match("^(.*)/tests/[^/]+$") or "."
local GpuTimers = assert(loadfile(root .. "/src/core/GpuTimers.lua"))()
local fallos = 0
local function check(nombre, cond)
  print((cond and "ok - " or "FAIL - ") .. nombre)
  if not cond then fallos = fallos + 1 end
end
local function glCero()
  return { ext = false,
    counter = function(id) end,
    getIv = function(id, pname, buf) return 1 end,
    getUi64 = function(id, pname, buf) return 0 end,
    bufInt = { 0 }, bufU64 = { 0 } }
end
GpuTimers._setDepsForTest({ gl = glCero() })
for f = 1, 30 do
  GpuTimers.beginPhase("dibujo"); GpuTimers.endPhase("dibujo")
  GpuTimers.poll()
end
local linea = GpuTimers.lineaLog()
print(linea)
check("estado sin-medir", linea:find("estado=sin-medir", 1, true) ~= nil)
check("fase sin-dato marcas-a-cero",
  linea:find("dibujo=sin-dato(marcas-a-cero", 1, true) ~= nil)
check("sin 0.00ms en verde", linea:find("0.00ms", 1, true) == nil)
check("marcasCeroVentana>0",
  linea:match("marcasCeroVentana=(%d+)") ~= "0")
if fallos > 0 then os.exit(1) end
print("TODO OK gpu_timers_cero")
