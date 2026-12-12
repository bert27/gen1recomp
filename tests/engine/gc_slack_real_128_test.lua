-- Reparación #128: slack GC real y GC=0 tras present largo.
-- Uso: lua gc_slack_real_128_test.lua <ruta FramePacing.lua>
local ruta = arg and arg[1]
assert(ruta, "falta ruta de FramePacing.lua")
local FramePacing = dofile(ruta)
if FramePacing.reset then FramePacing.reset() end

-- Trabajo 12 ms en periodo 16,67: slack real = 16,67-12-2 = 2,67 ms.
if FramePacing.noteWork then FramePacing.noteWork(0.012) end
local slack = FramePacing.slack({ cap = 60, hz = 60 })
assert(slack > 0.002 and slack < 0.0035,
  "slack sin margen de varianza: " .. tostring(slack))

-- Present largo (>8,3 ms): gcStep no gasta nada este fotograma.
FramePacing.noteRestoPresent(0, 0.010)
local pasos = 0
local gc = function(accion)
  if accion == "count" then return 102400 end
  if accion == "step" then pasos = pasos + 1 return false end
  return true
end
local gastado = FramePacing.gcStep(0.010,
  { gc = gc, clock = function() return 0 end })
assert(gastado == 0 and pasos == 0,
  "GC tras present largo: gastado=" .. tostring(gastado))
print("OK slack GC real y GC=0 tras present largo")
