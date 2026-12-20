-- Harness puro: agregación de repetidas por patrón/ventana en
-- src/core/Logger.lua (sesión 20261219_044547: [secciones-terreno]
-- x821, TIRÓN x577, [hierba-vecinos] nacimiento x392 en stdout).
-- Ejecutar desde la raíz del fork:
-- lua tests/logger_aggregation_test.lua
local root = arg[0]:match("^(.*)/tests/[^/]+$") or "."

local failures, total = 0, 0
local function check(name, cond)
  total = total + 1
  if cond then
    io.write("ok " .. total .. " - " .. name .. "\n")
  else
    failures = failures + 1
    io.write("FAIL " .. total .. " - " .. name .. "\n")
  end
end

local printed = {}
local realPrint = print
_G.print = function(line) printed[#printed + 1] = tostring(line) end
local Logger = assert(loadfile(root .. "/src/core/Logger.lua"))()

local clock = 0
Logger.now = function() return clock end
local sinkLines = {}
Logger.addSink(function(level, line)
  sinkLines[#sinkLines + 1] = level .. " " .. line
end)

-- Primera línea entera e inmediata; repeticiones contadas.
Logger.info("[TERRARIUM] [secciones-terreno] draws=%d plan=si", 10)
clock = 1
Logger.info("[TERRARIUM] [secciones-terreno] draws=%d plan=si", 11)
clock = 2
Logger.info("[TERRARIUM] [secciones-terreno] draws=%d plan=si", 12)
check("primera inmediata, repetidas no impresas", #printed == 1)

-- plan=no es otro patrón (texto): no se mezcla con plan=si.
Logger.info("[TERRARIUM] [secciones-terreno] draws=%d plan=no", 3)
check("motivo distinto, línea distinta", #printed == 2)

-- Dígitos pegados a palabra son identidad: ROUTE_24 != ROUTE_4.
Logger.warn("[PERF MON] TIRÓN (%.1fms) Mapa=ROUTE_24", 30.0)
Logger.warn("[PERF MON] TIRÓN (%.1fms) Mapa=ROUTE_4", 31.0)
check("mapa distinto no se agrega junto", #printed == 4)

-- Al cerrar la ventana: un resumen con conteo y último ejemplo.
clock = 6
Logger.flushRepeats()
local summary = printed[#printed]
check("resumen al cerrar ventana", #printed == 5
  and summary:find("%[repetidas%] ventana=5s veces=3", 1, false) ~= nil
  and summary:find("draws=12", 1, true) ~= nil)

-- Tras la ventana, el patrón vuelve a salir entero.
Logger.info("[TERRARIUM] [secciones-terreno] draws=%d plan=si", 20)
check("ventana nueva, línea entera otra vez",
  printed[#printed]:find("draws=20", 1, true) ~= nil)

-- error nunca se agrega.
Logger.error("fallo %d", 1)
Logger.error("fallo %d", 1)
check("error siempre entero",
  printed[#printed] == "[error] fallo 1"
  and printed[#printed - 1] == "[error] fallo 1")

-- El sink recibe exactamente lo impreso, una vez por línea.
check("sink = stdout, sin duplicar", #sinkLines == #printed)

_G.print = realPrint
if failures > 0 then
  print(failures .. " FAIL de " .. total)
  os.exit(1)
end
print("todo ok (" .. total .. ")")
