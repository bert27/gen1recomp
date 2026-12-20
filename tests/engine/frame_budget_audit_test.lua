-- Auditoría del presupuesto de fotograma cap/panel/lógica/GC.
-- Uso: luajit tests/engine/frame_budget_audit_test.lua [raíz]
-- Sin raíz usa "." (el repo). Apuntando a una copia anterior del
-- código debe FALLAR (control viejo) y con el arreglo pasar:
--   luajit tests/engine/frame_budget_audit_test.lua /ruta/base
--   luajit tests/engine/frame_budget_audit_test.lua /ruta/stage
-- Comprueba el comportamiento correcto, no la implementación:
-- rejilla cap<panel sin voltear en el vblank anterior, snap de
-- lógica con la cadencia real, fotograma perdido por presupuesto
-- y holgura que descuenta el bombeo tras present ya gastado.

local raiz = (arg and arg[1]) or "."
package.path = raiz .. "/?.lua;" .. package.path

local fallos, total = 0, 0
local function check(cond, msg)
  total = total + 1
  if cond then
    print("ok   - " .. msg)
  else
    fallos = fallos + 1
    print("FALLO- " .. msg)
  end
end
local function aprox(got, want, eps, msg)
  check(type(got) == "number" and math.abs(got - want) <= eps,
    ("%s (got %s, want ~%s)"):format(msg, tostring(got),
      tostring(want)))
end

-- Módulos controlados para PresentSync/FramePacing: el veredicto
-- de la sonda, el cap, el vsync y el panel se fijan por caso.
local sonda = { gated = true, needsCap = false }
local capStub = { DISPLAY = 0, current = 60, origen = "stub",
  selectedValue = 60 }
function capStub.selected() return capStub.selectedValue end
function capStub.refresh() return capStub.current end
local vsyncStub = { on = true }
function vsyncStub.isOn() return vsyncStub.on end
local panelStub = { hzValue = 120 }
function panelStub.hz() return panelStub.hzValue end
function panelStub.period()
  return panelStub.hzValue and 1 / panelStub.hzValue or nil
end
package.preload["src.core.PresentProbe"] = function()
  return {
    gated = function() return sonda.gated end,
    needsSoftwareCap = function() return sonda.needsCap end,
    waitBeforePresent = function() end,
    notePresent = function() end,
    onDisplayChange = function() end,
    reprobe = function() end,
    reset = function() end,
    status = function() return { gated = sonda.gated } end,
  }
end
package.preload["src.core.FrameCap"] = function() return capStub end
package.preload["src.core.VSync"] = function() return vsyncStub end
package.preload["src.core.RefreshRate"] = function()
  return panelStub
end
-- GcSolape solo se sustituye si la raíz no lo trae (copia parcial
-- de auditoría); en el repo se carga el de verdad.
local f = io.open(raiz .. "/src/core/GcSolape.lua", "r")
if f then f:close() else
  package.preload["src.core.GcSolape"] = function()
    return { reset = function() end,
      ejecutar = function() return 0, false end,
      presupuestoPump = function() return 0 end,
      ultimoMs = function() return 0 end,
      lineaLog = function() return nil end,
      stats = function() return {} end }
  end
end

local FP = require("src.core.FramePacing")
local PS = require("src.core.PresentSync")
local FS = require("src.core.FixedStep")

local function alimentarTrabajo(mediaMs, devMs)
  FP.reset()
  for i = 1, 80 do
    FP.noteWork(((i % 2 == 0) and mediaMs + devMs
      or mediaMs - devMs) / 1000)
  end
end

-- 1) Rejilla cap60/panel120, trabajo ligero con varianza: el fin
-- esperado del trabajo debe caer TRAS el vblank anterior al debido
-- (8,33 ms) con colchón, y un fotograma ligero (EMA-desviación)
-- también; si no, present voltea a 120 Hz y el cap no se respeta.
alimentarTrabajo(6.1, 2.0)
local sleep, mode = FP.plan({ paced = true, visible = true,
  cap = 60, hz = 120, vsyncOn = true, gated = true,
  now = 100, presentEnd = 100 })
check(mode == "software", "cap60/panel120 es software (rejilla)")
local finEsperado = (sleep + FP.workEma()) * 1000
local finLigero = finEsperado - FP.workDevEmaMs()
check(finEsperado > 1000 / 120 + 0.4,
  ("rejilla: fin esperado %.2f ms tras el vblank anterior 8,33")
  :format(finEsperado))
check(finLigero > 1000 / 120,
  ("rejilla: fin ligero %.2f ms también tras el vblank anterior")
  :format(finLigero))
check(finEsperado < 1000 / 60 - 2,
  "rejilla: fin esperado lejos del vencimiento debido")

-- Trabajo pesado en rejilla: sleep cero, como antes (no regresión).
alimentarTrabajo(12, 0.5)
sleep = FP.plan({ paced = true, visible = true, cap = 60,
  hz = 120, vsyncOn = true, gated = true, now = 100,
  presentEnd = 100 })
check(sleep == 0, "rejilla trabajo pesado: sleep cero")

-- 2) Rejilla cap30/panel60: mismo borde en 16,67 ms.
alimentarTrabajo(10.6, 2.0)
sleep, mode = FP.plan({ paced = true, visible = true, cap = 30,
  hz = 60, vsyncOn = true, gated = true, now = 100,
  presentEnd = 100 })
finEsperado = (sleep + FP.workEma()) * 1000
check(finEsperado > 1000 / 60 + 0.4,
  ("cap30/panel60: fin esperado %.2f ms tras el vblank 16,67")
  :format(finEsperado))

-- 3) Panel cap60/panel60 y clásico sin freno: sin cambio.
FP.reset(); FP.noteWork(0.015)
sleep, mode = FP.plan({ paced = true, visible = true, cap = 60,
  hz = 60, vsyncOn = true, gated = true, now = 100,
  presentEnd = 100 })
check(mode == "panel" and sleep == 0,
  "cap60/panel60 gated: panel sin sleep")
FP.reset(); FP.noteWork(0.015)
sleep, mode = FP.plan({ paced = true, visible = true, cap = 60,
  hz = 60, vsyncOn = true, gated = false, now = 100,
  presentEnd = 100 })
aprox(sleep, 1 / 60 - 0.015 - 0.0005, 1e-9,
  "clásico ungated: objetivo de siempre")

-- 4) Cadencia de lógica = cadencia real de present.
local function periodoLogica(cap, hz, vsyncOn)
  capStub.selectedValue, capStub.current = cap, cap
  panelStub.hzValue, vsyncStub.on = hz, vsyncOn
  sonda.gated, sonda.needsCap = true, false
  return PS.logicRefreshPeriod()
end
aprox(periodoLogica(60, 60, true), 1 / 60, 1e-12,
  "lógica cap60/panel60 snap 1/60")
aprox(periodoLogica(60, 120, true), 1 / 60, 1e-12,
  "lógica cap60/panel120 snap 1/60 (rejilla exacta)")
aprox(periodoLogica(30, 60, true), 1 / 30, 1e-12,
  "lógica cap30/panel60 snap 1/30")
aprox(periodoLogica(120, 60, true), 1 / 60, 1e-12,
  "lógica cap120/panel60 snap al panel 1/60")
check(periodoLogica(60, 90, true) == nil,
  "lógica cap60/panel90 sin divisor: sin snap inventado")
check(periodoLogica(120, 60, false) == nil,
  "lógica cap120/panel60 sin vsync: cadencia software, sin snap")

-- 5) Con ese snap, jitter normal no da fotogramas de 0/2 pasos y
-- un pico de 33,3 ms paga su paso extra en el mismo fotograma.
local function simular(periodo)
  FS.refreshPeriod, FS.STEP = periodo, 1 / 60
  local pasos = 0
  local fs = setmetatable({}, { __index = FS })
  fs:init(function() pasos = pasos + 1 end)
  local semilla, ceros, dobles = 12345, 0, 0
  local function rnd()
    semilla = (semilla * 1103515245 + 12345) % 2147483648
    return semilla / 2147483648
  end
  for _ = 1, 600 do
    pasos = 0
    fs:update(1 / 60 + (rnd() - 0.5) * 0.003, 1)
    if pasos == 0 then ceros = ceros + 1 end
    if pasos >= 2 then dobles = dobles + 1 end
  end
  for _ = 1, 30 do fs:update(1 / 60, 1) end
  pasos = 0; fs:update(2 / 60, 1)
  local enPico = pasos
  local despues = {}
  for i = 1, 4 do
    pasos = 0; fs:update(1 / 60, 1); despues[i] = pasos
  end
  return ceros, dobles, enPico, despues
end
local ceros, dobles, enPico, despues =
  simular(periodoLogica(60, 120, true))
check(ceros == 0 and dobles == 0,
  ("FixedStep cap60/panel120 jitter: 0 pasos=%d, 2+=%d en 600")
  :format(ceros, dobles))
check(enPico == 2 and despues[1] == 1 and despues[2] == 1
  and despues[3] == 1 and despues[4] == 1,
  ("FixedStep pico 33,3: pasos %d y luego %s (sin paso diferido)")
  :format(enPico, table.concat(despues, ",")))

-- 6) Fotograma perdido por presupuesto, no por periodo del panel.
check(type(FP.missedFrame) == "function",
  "FramePacing.missedFrame existe")
if FP.missedFrame then
  check(FP.missedFrame(1 / 60, 60, 120) == false,
    "dt 16,7 cap60/panel120 no es fotograma perdido")
  check(FP.missedFrame(1 / 30, 30, 60) == false,
    "dt 33,3 cap30/panel60 no es fotograma perdido")
  check(FP.missedFrame(2 / 60, 60, 60) == true,
    "dt 33,3 cap60/panel60 sí es fotograma perdido")
  check(FP.missedFrame(2 / 60, 60, 120) == true,
    "dt 33,3 cap60/panel120 sí es fotograma perdido")
end

-- 7) El GC tras present no dobla techo en un fotograma normal
-- cap60/panel120 (antes main.lua marcaba perdido siempre).
local function gastoGc(perdido)
  FP.reset(); FP.noteWork(0.010)
  local ahora = 0
  local falso = function(que)
    if que == "count" then return 100 * 1024 end
    if que == "step" then ahora = ahora + 0.0001 return false end
    return 200
  end
  return FP.gcStep(0.004, { clock = function() return ahora end,
    gc = falso, missedFrame = perdido })
end
local perdidoNormal = true -- código viejo: main.lua marcaba perdido
if FP.missedFrame then
  perdidoNormal = FP.missedFrame(1 / 60, 60, 120)
end
check(gastoGc(perdidoNormal) <= 0.65,
  "GC fotograma normal cap60/panel120 dentro del techo 0,6 ms")

-- 8) Holgura: el bombeo tras present ya gastado se descuenta
-- entero de lo que queda para el GC, y no infla la EMA de trabajo.
FP.reset(); FP.noteWork(0.012)
local holguraAntes = FP.slack({ sleep = 0, cap = 60, hz = 60 })
local emaAntes = FP.workEma()
FP.noteTrabajoExtra(2.0)
local holguraDespues = FP.slack({ sleep = 0, cap = 60, hz = 60 })
aprox((holguraAntes - holguraDespues) * 1000, 2.0, 0.01,
  "slack descuenta entero el bombeo tras present (2 ms)")
aprox(FP.workEma(), emaAntes, 1e-12,
  "el bombeo tras present no infla la EMA de trabajo")
aprox(FP.slack({ sleep = 0.006, cap = 60, hz = 60 }),
  0.004, 1e-9, "slack de sleep también descuenta el bombeo")

print(("== %d/%d comprobaciones, %d fallos (raíz %s) ==")
  :format(total - fallos, total, fallos, raiz))
os.exit(fallos == 0 and 0 or 1)
