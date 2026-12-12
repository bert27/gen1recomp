-- luajit tests/engine/ritmo_resto_cache_test.lua
-- Frente ritmo/resto: la fontanería del fork por fotograma no asigna
-- tablas ni relee el entorno, y las decisiones no cambian. Cubre:
-- gated() escalar, memo de applyFixedStepPeriod (y su invalidación),
-- gcStep sin holgura sin contar el montón, plan panel/software igual.
package.path = "./?.lua;./?/init.lua;" .. package.path

local fallos = 0
local function check(cond, msg)
  if cond then print("ok - " .. msg)
  else fallos = fallos + 1 print("FALLO - " .. msg) end
end
local function eq(got, want, msg)
  check(got == want, ("%s (got %s, want %s)")
    :format(msg, tostring(got), tostring(want)))
end

local t = 500
love = {
  timer = { getTime = function() return t end },
  window = {
    getMode = function() return 800, 600, { refreshrate = 60 } end,
    getVSync = function() return 1 end,
  },
  system = { getOS = function() return "OS X" end },
}
local FixedStep = { refreshPeriod = "sin-tocar" }
package.preload["src.core.FixedStep"] = function() return FixedStep end

local FramePacing = require("src.core.FramePacing")
local PresentSync = require("src.core.PresentSync")
local PresentProbe = require("src.core.PresentProbe")
local FrameCap = require("src.core.FrameCap")

-- gated() escalar coincide con status().gated en los tres veredictos.
for _, v in ipairs({ true, false }) do
  PresentProbe._testSetState({ ready = true, gated = v })
  eq(PresentSync.gated(), v, "gated() escalar = " .. tostring(v))
  eq(PresentSync.gated(), PresentSync.status().gated,
    "gated() coincide con status().gated")
end
PresentProbe._testSetState({ ready = true, clearGated = true })
eq(PresentSync.gated(), nil, "gated() nil sondando")
eq(PresentSync.probing(), true, "probing() con gated nil")

-- Memo: cap 60 = panel 60 y gated -> refreshPeriod 1/60; repetir no
-- reasigna (se pisa a mano y el memo lo respeta); cambiar el cap a 30
-- invalida y recalcula a nil; volver a 60 lo restaura.
PresentProbe._testSetState({ ready = true, gated = true })
FrameCap.apply(60)
PresentSync.reset()
PresentProbe._testSetState({ ready = true, gated = true })
FixedStep.refreshPeriod = "sin-tocar"
PresentSync.applyFixedStepPeriod()
eq(FixedStep.refreshPeriod, 1 / 60, "cap=panel gated: refreshPeriod 1/60")
FixedStep.refreshPeriod = "pisado"
PresentSync.applyFixedStepPeriod()
eq(FixedStep.refreshPeriod, "pisado",
  "sin cambios de entrada el memo no reasigna")
FrameCap.apply(30)
PresentSync.applyFixedStepPeriod()
check(FixedStep.refreshPeriod ~= "pisado",
  "cambio de cap invalida el memo y recalcula")
eq(FixedStep.refreshPeriod, nil, "cap 30 en panel 60: sin snap")
FrameCap.apply(60)
PresentSync.applyFixedStepPeriod()
eq(FixedStep.refreshPeriod, 1 / 60, "volver a cap 60 restaura el snap")
-- Re-sondeo (gated nil) invalida: DISPLAY sin confirmar no hace snap.
PresentProbe._testSetState({ ready = true, clearGated = true })
_G.POKEPORT_LOOP_PANEL_SYNC = true -- como love.run: DISPLAY es válido
FrameCap.apply(0)
PresentSync.applyFixedStepPeriod()
eq(FixedStep.refreshPeriod, nil, "DISPLAY sondando: sin snap")

-- gcStep sin holgura: cero gasto y ni un count del montón.
FramePacing.reset()
local counts, steps = 0, 0
local gc = function(what)
  if what == "count" then counts = counts + 1 return 170 * 1024 end
  if what == "step" then steps = steps + 1 return true end
end
local spent = FramePacing.gcStep(0, { gc = gc, clock = function() return t end })
eq(spent, 0, "gcStep holgura cero gasta cero")
eq(counts, 0, "gcStep holgura cero no cuenta el montón")
eq(steps, 0, "gcStep holgura cero no da pasos")
-- Con holgura sí trabaja (decisión intacta).
FramePacing.noteWork(0.0117)
spent = FramePacing.gcStep(0.005, { gc = gc, clock = function() return t end })
check(steps > 0, "gcStep con holgura da pasos")

-- plan() decisiones intactas: panel con gated, software con cap 30,
-- legacy con POKEPORT_FRAME_PACING=0 no se prueba aquí (entorno del
-- proceso); el panel empírico ya lo cubre ritmo_panel_empirico_test.
FramePacing.reset()
FramePacing.noteWork(0.0117)
local sleep, mode = FramePacing.plan({ paced = true, visible = true,
  cap = 60, hz = 60, vsyncOn = true, gated = true,
  now = t, presentEnd = t })
eq(mode, "panel", "gated cap=panel: panel")
eq(sleep, 0, "panel duerme cero")
sleep, mode = FramePacing.plan({ paced = true, visible = true,
  cap = 30, hz = 60, vsyncOn = true, gated = true,
  now = t, presentEnd = t })
eq(mode, "software", "cap 30 en panel 60: software respeta el cap")
check(sleep > 0, "software cap 30 duerme algo")
-- Repetir el mismo plan (logMode sin asignar) no rompe ni cambia.
local sleep2, mode2 = FramePacing.plan({ paced = true, visible = true,
  cap = 30, hz = 60, vsyncOn = true, gated = true,
  now = t, presentEnd = t })
eq(mode2, mode, "plan repetido mismo modo")
eq(sleep2, sleep, "plan repetido mismo sleep")

if fallos > 0 then
  print(("FALLOS: %d"):format(fallos))
  os.exit(1)
end
print("todo ok")
