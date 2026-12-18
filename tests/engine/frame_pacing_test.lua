--   luajit tests/engine/frame_pacing_test.lua
-- FramePacing planning math + bounded GC + DrawBatch coalescing, with
-- injected clock/gc/graphics so no love runtime is needed.

package.path = "./?.lua;./?/init.lua;" .. package.path

local T = require("tests.harness")
local check, eq = T.check, T.eq

local FramePacing = require("src.core.FramePacing")

local function approx(got, want, eps, msg)
  check(type(got) == "number" and math.abs(got - want) <= eps,
    ("%s (got %s, want ~%s)"):format(msg, tostring(got), tostring(want)))
end

-- Panel-paced: vsync on, gated, cap == panel Hz -> zero sleep.  This is
-- the regression that mattered: the old loop slept 1 ms here.
FramePacing.reset()
FramePacing.noteWork(0.015)
local sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = true, now = 100, presentEnd = 100,
})
eq(mode, "panel", "gated cap==hz is panel-paced")
eq(sleep, 0, "panel-paced sleep is zero, not 1 ms")

-- Probe isolation for numeric caps: gated == nil still panel-paced, so
-- calibration never grades the software limiter's own jitter.
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = nil, now = 100, presentEnd = 100,
})
eq(mode, "panel", "probing numeric cap is panel-paced")
eq(sleep, 0, "probing sleep is zero")

-- DISPLAY follows the panel while gated or probing.
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 0, hz = 120, vsyncOn = true,
  gated = nil, now = 100, presentEnd = 100,
})
eq(mode, "panel", "DISPLAY probing is panel-paced")

-- Ungated probe verdict -> software pacing anchored to present return:
-- start = presentEnd + budget - work - guard.
FramePacing.reset()
FramePacing.noteWork(0.015)
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = false, now = 100, presentEnd = 100,
})
eq(mode, "software", "ungated verdict falls back to software pacing")
approx(sleep, 1 / 60 - 0.015 - 0.0005, 1e-9,
  "software sleep anchors to presentEnd, not a carried phase")

-- Cap por debajo del panel (60 en 120) con vsync confirmado y trabajo
-- pesado: NO dormir hasta el vencimiento. Dormir para acabar justo
-- antes del vblank debido pierde el vblank entero en cuanto el trabajo
-- supera la EMA o el sleep se pasa, aunque cupiera empezando al volver
-- present() (sesión 2026-12-12 15:49: resto ~10 ms, 20-35 % de
-- fotogramas en 25-50 ms). present() espera en la rejilla.
FramePacing.reset()
FramePacing.noteWork(0.012)
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 120, vsyncOn = true,
  gated = true, now = 100, presentEnd = 100,
})
eq(mode, "software", "cap below panel Hz is software-paced")
eq(sleep, 0, "trabajo pesado en rejilla 120: sleep cero, espera present")

-- Con trabajo ligero sí se duerme, solo para no voltear antes del
-- vencimiento: el trabajo debe acabar tras el vblank anterior al
-- debido (100 + 16,7 - 8,3 - 2 = sleep de 6,3 ms), y present voltea
-- en el debido. El cap se respeta en escenas ligeras.
FramePacing.reset()
FramePacing.noteWork(0.002)
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 120, vsyncOn = true,
  gated = true, now = 100, presentEnd = 100,
})
approx(sleep, 1 / 60 - 1 / 120 - 0.002, 1e-9,
  "trabajo ligero duerme solo hasta pasar el vblank anterior")

-- Sin vsync confirmado (ungated) se mantiene el objetivo clásico:
-- acabar justo antes del vencimiento, porque present no gatea.
FramePacing.reset()
FramePacing.noteWork(0.012)
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 120, vsyncOn = true,
  gated = false, now = 100, presentEnd = 100,
})
approx(sleep, 1 / 60 - 0.012 - 0.0005, 1e-9,
  "ungated mantiene el objetivo clasico de sleep")

-- Work already over budget: never sleep, never burst to catch up.
FramePacing.reset()
FramePacing.noteWork(0.030)
sleep = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = false,
  gated = false, now = 100.01, presentEnd = 100,
})
eq(sleep, 0, "over-budget work sleeps zero")

-- Hidden window (cap forced to 10 by the loop) paces in software even
-- with vsync on, and the sleep never exceeds the budget.
FramePacing.reset()
FramePacing.noteWork(0.001)
sleep, mode = FramePacing.plan({
  paced = true, visible = false, cap = 10, hz = 60, vsyncOn = true,
  gated = true, now = 100, presentEnd = 100,
})
eq(mode, "software", "hidden window is software-paced")
check(sleep > 0 and sleep <= 0.1, "hidden sleep within budget")

-- Unknown panel rate never trusts hardware pacing for a numeric cap.
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = nil, vsyncOn = true,
  gated = true, now = 100, presentEnd = 100,
})
eq(mode, "software", "unknown Hz does not guess panel pacing")

-- Slack: software sleep is the slack; panel slack is period - work.
FramePacing.reset()
FramePacing.noteWork(0.015)
approx(FramePacing.slack({ sleep = 0.004, cap = 60, hz = 60 }),
  0.004, 1e-9, "software slack is the sleep")
approx(FramePacing.slack({ sleep = 0, cap = 60, hz = 60 }),
  1 / 60 - 0.015, 1e-9, "panel slack is period minus work")

-- Hueco con cap 60 en panel 120: el presupuesto es 16,7 ms (cap), no
-- 8,3 (panel). Antes daba cero siempre y el GC acotado nunca corría
-- en ese régimen.
FramePacing.reset()
FramePacing.noteWork(0.012)
approx(FramePacing.slack({ sleep = 0, cap = 60, hz = 120 }),
  1 / 60 - 0.012, 1e-9, "hueco cap60/panel120 usa el presupuesto del cap")
-- DISPLAY en panel 120: presupuesto 8,3 ms, sin inventar 16,7.
FramePacing.reset()
FramePacing.noteWork(0.005)
approx(FramePacing.slack({ sleep = 0, cap = 0, hz = 120 }),
  1 / 120 - 0.005, 1e-9, "hueco DISPLAY/panel120 usa el periodo del panel")

-- Bounded GC: injected clock advances 0.2 ms per step slice; a 1 ms
-- slack budget (60% -> 0.6 ms) must stop within one slice of budget.
FramePacing.reset()
local now = 0
local steps = 0
local fakeGc = function(what, arg)
  if what == "count" then return 170 * 1024 end
  if what == "step" then
    steps = steps + 1
    now = now + 0.0002
    return false
  end
  return 200
end
local spent, done = FramePacing.gcStep(0.001, {
  clock = function() return now end, gc = fakeGc,
})
eq(done, false, "gc slice does not claim a finished cycle")
check(spent <= 0.85, "gc slice bounded by slack budget (spent "
  .. tostring(spent) .. " ms)")
check(steps >= 2, "gc slice does real steps")

-- A finished cycle is reported and stops immediately.
steps = 0
local finishingGc = function(what)
  if what == "count" then return 100 * 1024 end
  if what == "step" then steps = steps + 1 return true end
  return 200
end
spent, done = FramePacing.gcStep(0.01, {
  clock = function() return now end, gc = finishingGc,
})
eq(done, true, "finished gc cycle reported")
eq(steps, 1, "finished gc cycle stops at once")

-- Sin hueco real no hay GC, aunque el fotograma anterior perdiera
-- vblank: tras present el periodo siguiente ya corre y un suelo o un
-- duplicado retrasa el fotograma que ya va tarde (sesión 15:37).
FramePacing.reset()
steps = 0
spent, done = FramePacing.gcStep(0, {
  clock = function() return now end, gc = fakeGc, missedFrame = true,
})
eq(spent, 0, "sin hueco el GC gasta cero aunque se perdiera vblank")
eq(steps, 0, "sin hueco no se da ni un paso de GC")

-- Con hueco pequeño el presupuesto es fracción del hueco, nunca más:
-- 0,4 ms de hueco -> 0,2 ms de presupuesto (un paso de 0,2 ms).
steps = 0
spent = FramePacing.gcStep(0.0004, {
  clock = function() return now end, gc = fakeGc,
})
check(spent <= 0.45, "GC dentro de la fracción del hueco (gastado "
  .. tostring(spent) .. " ms)")
check(steps >= 1, "con hueco el GC sí avanza")

-- Perder vblank solo sube la fracción del hueco que haya (80 %),
-- no crea hueco: 1 ms de hueco -> 0,8 ms de presupuesto.
steps = 0
spent = FramePacing.gcStep(0.001, {
  clock = function() return now end, gc = fakeGc, missedFrame = true,
})
check(spent <= 1.05, "deuda/vblank no supera el hueco (gastado "
  .. tostring(spent) .. " ms)")

-- [resto-1294] Reparto del resto con línea de tiempo sintética tipo
-- sesión 17:01: update 1,25 + hueco 0,25 + dibujo 8,00 + espera antes
-- de present 0,10 + present 9,00 + tras present 0,10 + GC ~1,20 +
-- sleep/eventos hasta el siguiente update a los 21,65 ms.
FramePacing.reset()
FramePacing.noteWork(0.0095)
local t0 = 100
FramePacing.noteRestoUpdate(t0, t0 + 0.00125, true)
FramePacing.noteRestoDraw(t0 + 0.0015, t0 + 0.0095)
FramePacing.noteRestoWaitBeforePresent(t0 + 0.0095, t0 + 0.0096)
FramePacing.noteRestoPresent(t0 + 0.0096, t0 + 0.0186)
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 120, vsyncOn = true,
  gated = true, now = t0 + 0.0187, presentEnd = t0 + 0.0186,
})
eq(mode, "software", "resto: cap60/panel120 es software")
eq(sleep, 0, "resto: trabajo pesado no duerme (rejilla)")
now = t0 + 0.0187
steps = 0
spent = FramePacing.gcStep(0.008, {
  clock = function() return now end, gc = fakeGc,
})
check(spent > 0.9 and spent <= 1.45,
  "resto: GC acotado gasta ~1,2 ms (gastado " .. tostring(spent) .. ")")
-- Siguiente update a los 21,65 ms del anterior: sleepYEventos es lo
-- que queda tras el fin del GC, y el cuadro cierra la suma.
FramePacing.noteRestoUpdate(t0 + 0.02165, t0 + 0.0229, true)
FramePacing.noteRestoDraw(t0 + 0.02315, t0 + 0.03115)
FramePacing.noteRestoWaitBeforePresent(t0 + 0.03115, t0 + 0.03125)
FramePacing.noteRestoPresent(t0 + 0.03125, t0 + 0.04025)
local restoStats = FramePacing.stats().resto
check(restoStats ~= nil, "resto: hay medias de ventana")
approx(restoStats.cuadroMs, 21.65, 0.01, "resto: cuadro medido")
approx(restoStats.updateMotorMs, 1.25, 0.01, "resto: update del motor")
approx(restoStats.dibujoMotorMs, 8.0, 0.01, "resto: dibujo del motor")
approx(restoStats.presentMs, 9.0, 0.01, "resto: present")
approx(restoStats.esperaAntesPresentMs, 0.1, 0.01,
  "resto: espera antes de present")
approx(restoStats.trasPresentMs, 0.1, 0.01, "resto: tras present")
check(restoStats.gcMotorMs > 0.9, "resto: GC del motor medido")
eq(restoStats.present83, 2, "resto: presents >8,3 ms contados")
eq(restoStats.perdidosATiempo, 0,
  "resto: 21,65 ms no es vblank perdido (1,4 presupuestos = 23,3)")
eq(restoStats.perdidosTarde, 0, "resto: ninguno llegando tarde")
check(restoStats.sleepYEventosMs > 0,
  "resto: sleep+eventos medido tras el GC")
local restoLinea = FramePacing.stats().restoLinea
check(restoLinea ~= nil and restoLinea:find("%[resto%]", 1, false) ~= nil,
  "resto: línea [resto] en español")
check(restoLinea:find("present=", 1, true) ~= nil
  and restoLinea:find("gcMotor=", 1, true) ~= nil
  and restoLinea:find("sleepYEventos=", 1, true) ~= nil,
  "resto: la línea nombra present/GC/sleep")

-- Tercer fotograma: fase buena (12,65 < 16,7) pero present tarda
-- 12 ms y el intervalo (24,65) supera 1,4 presupuestos: perdido
-- llegando a tiempo, la firma de espera GPU/compositor.
FramePacing.noteRestoUpdate(t0 + 0.0433, t0 + 0.04455, true)
FramePacing.noteRestoDraw(t0 + 0.0448, t0 + 0.0528)
FramePacing.noteRestoPresent(t0 + 0.0529, t0 + 0.0649)
restoStats = FramePacing.stats().resto
eq(restoStats.perdidosATiempo, 1,
  "resto: vblank perdido llegando a tiempo (fase 12,65 < 16,7)")
eq(restoStats.perdidosTarde, 0, "resto: sigue ninguno llegando tarde")
eq(restoStats.lostPresentFrames, 1,
  "vblanks: a tiempo se agrega como present/GPU/compositor")

-- Llegando tarde: fase por encima del presupuesto e intervalo de dos
-- presupuestos cuenta como perdido tarde, no a tiempo.
FramePacing.reset()
FramePacing.noteWork(0.02)
FramePacing.noteRestoUpdate(200, 200.01, true)
FramePacing.noteRestoDraw(200.01, 200.02)
FramePacing.noteRestoPresent(200.02, 200.021)
FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = true, now = 200.021, presentEnd = 200.021,
})
FramePacing.noteRestoUpdate(200.0334, 200.0434, true)
FramePacing.noteRestoDraw(200.0434, 200.0534)
FramePacing.noteRestoPresent(200.0534, 200.0544)
restoStats = FramePacing.stats().resto
eq(restoStats.perdidosTarde, 1, "resto: vblank perdido llegando tarde")
eq(restoStats.perdidosATiempo, 0, "resto: ninguno a tiempo llegando tarde")
eq(restoStats.lostWorkFrames, 1,
  "vblanks: tarde con update+dibujo sobre presupuesto = trabajo")
eq(restoStats.lostWaitFrames, 0,
  "vblanks: trabajo no se cuenta como espera antes")
local vblankLine = FramePacing.stats().vblankLine
check(vblankLine ~= nil
  and vblankLine:find("[vblanks]", 1, true) ~= nil
  and vblankLine:find("causa(trabajo=1f/1v", 1, true) ~= nil
  and vblankLine:find("gpuEscenaSpan=sin-dato", 1, true) ~= nil,
  "vblanks: una línea agregada con causa y GPU sin dato nombrada")

-- Llegando tarde con trabajo dentro del presupuesto: la fase se
-- perdió antes de update (sleep/eventos/GC/tras present), no en
-- trabajo ni en present. Sin esta separación todo era "tarde".
FramePacing.reset()
FramePacing.noteWork(0.010)
FramePacing.noteRestoUpdate(200, 200.005, true)
FramePacing.noteRestoDraw(200.005, 200.010)
FramePacing.noteRestoPresent(200.010, 200.011)
FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = true, now = 200.011, presentEnd = 200.011,
})
FramePacing.noteRestoUpdate(200.021, 200.026, true)
FramePacing.noteRestoDraw(200.026, 200.031)
FramePacing.noteRestoPresent(200.031, 200.0444)
restoStats = FramePacing.stats().resto
eq(restoStats.lostWaitFrames, 1,
  "vblanks: tarde con trabajo dentro = espera antes")
eq(restoStats.lostWorkFrames, 0,
  "vblanks: espera antes no culpa al trabajo")
eq(restoStats.lostPresentFrames, 0,
  "vblanks: espera antes no culpa a present/GPU")
check(FramePacing.stats().vblankLine:find(
  "esperaAntes=1f/1v", 1, true) ~= nil,
  "vblanks: la línea agregada nombra esperaAntes")

-- Clasificador directo: present solo si se llegó a tiempo;
-- sin pérdida no hay causa que inventar.
local cause, lost = FramePacing.classifyLostVblank(33.4, 12, 16.7, 10)
eq(cause, "present", "vblanks: a tiempo = present/GPU/compositor")
eq(lost, 1, "vblanks: dos presupuestos = un vblank perdido")
cause, lost = FramePacing.classifyLostVblank(16.7, 12, 16.7, 10)
eq(cause, nil, "vblanks: sin pérdida no hay causa")
eq(lost, 0, "vblanks: sin pérdida cero vblanks")

-- Fuera de juego (lanzador) no se cuenta y la cadena se corta: el
-- hueco hasta el primer fotograma de juego no es resto.
FramePacing.reset()
FramePacing.noteRestoUpdate(300, 300.005, false)
FramePacing.noteRestoDraw(300.005, 300.01)
FramePacing.noteRestoPresent(300.01, 300.02)
check(FramePacing.stats().resto == nil,
  "resto: lanzador no alimenta la ventana")

-- [cap-1718] Origen del cap y migración única pedida: el 30 guardado
-- pasa a 60 una sola vez y queda marcado; una elección futura de 30
-- con la marca se respeta. El defecto sin fpsCap es 60.
local FrameCap = require("src.core.FrameCap")
local opcionesMigracion = { fpsCap = 30 }
eq(FrameCap.applyOptions(opcionesMigracion), 60,
  "cap-1718: fpsCap guardado 30 migra a 60 una vez")
check(opcionesMigracion.fpsCap == 60
  and opcionesMigracion.fpsCap60Migrado == true,
  "cap-1718: migración deja fpsCap=60 y marca en opciones")
check(FrameCap.origen:find("migrado de 30 a 60", 1, true) ~= nil,
  "cap-1718: origen = migración única (got "
  .. tostring(FrameCap.origen) .. ")")
eq(FrameCap.applyOptions({ fpsCap = 30, fpsCap60Migrado = true }), 30,
  "cap-1718: 30 elegido tras la migración se respeta")
check(FrameCap.origen:find("opción guardada MAX FPS fpsCap=30", 1, true)
  ~= nil, "cap-1718: origen = opción guardada (got "
  .. tostring(FrameCap.origen) .. ")")
eq(FrameCap.clampToPerformance(60), 30,
  "cap-1718: techo low fpsMax=60 no baja un cap 30 ni lo sube")
eq(FrameCap.applyOptions({}), 60,
  "cap-1718: sin fpsCap guardado, defecto 60 (no 30)")
check(FrameCap.origen:find("defecto 60", 1, true) ~= nil,
  "cap-1718: origen defecto anotado")
eq(FrameCap.applyOptions({ fpsCap = 120 }), 120,
  "cap-1718: fpsCap guardado 120 se respeta")
eq(FrameCap.clampToPerformance(60), 60,
  "cap-1718: techo de rendimiento sí baja 120 a 60")
check(FrameCap.origen:find("techo de rendimiento fpsMax=60", 1, true)
  ~= nil, "cap-1718: origen techo anotado (got "
  .. tostring(FrameCap.origen) .. ")")
FrameCap.applyOptions({ fpsCap = 30, fpsCap60Migrado = true })

-- [cap-1718] Sesión 17:18 sintética: cap 30 (opción guardada), panel
-- 60, trabajo motor ~10,6 ms. plan duerme ~6,07 ms para acabar el
-- trabajo en el vblank anterior al debido; el GC gasta ~1,2 dentro
-- de esa ventana, quedan ~4,87 de sleep y ~0,3 de eventos/exceso.
-- El hueco interior debe partirse en sleepTrasGc/eventos/present/GC
-- y la lectura debe culpar al cap, no a CPU/GC, sin cambiar el cap.
FramePacing.reset()
FramePacing.noteWork(0.0106)
local c0 = 400
FramePacing.noteRestoUpdate(c0, c0 + 0.0023, true)
FramePacing.noteRestoDraw(c0 + 0.00255, c0 + 0.0106)
FramePacing.noteRestoWaitBeforePresent(c0 + 0.0106, c0 + 0.0107)
FramePacing.noteRestoPresent(c0 + 0.0107, c0 + 0.0109)
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 30, hz = 60, vsyncOn = true,
  gated = true, now = c0 + 0.011, presentEnd = c0 + 0.0109,
})
eq(mode, "software", "cap-1718: cap30/panel60 es software")
approx(sleep, 1 / 30 - 1 / 60 - 0.0106 - 0.0001, 1e-9,
  "cap-1718: sleep apunta al vblank anterior al debido")
now = c0 + 0.011
steps = 0
spent = FramePacing.gcStep(sleep, {
  clock = function() return now end, gc = fakeGc,
})
check(spent > 0.9 and spent <= 1.45,
  "cap-1718: GC dentro del sleep (gastado " .. tostring(spent) .. ")")
-- Despertar previsto c0+0,011+sleep; eventos/exceso 0,3 ms más.
local despertar = c0 + 0.011 + sleep + 0.0003
FramePacing.noteRestoUpdate(despertar, despertar + 0.0023, true)
FramePacing.noteRestoDraw(despertar + 0.00255, despertar + 0.0106)
FramePacing.noteRestoPresent(despertar + 0.0107, despertar + 0.0167)
restoStats = FramePacing.stats().resto
check(restoStats ~= nil, "cap-1718: hay medias del hueco")
approx(restoStats.sleepTrasGcMs, sleep * 1000 - spent, 0.05,
  "cap-1718: sleepTrasGc = previsto menos GC")
approx(restoStats.eventosYExcesoMs, 0.3, 0.05,
  "cap-1718: eventos/exceso separados del sleep")
check(restoStats.huecoMotorMs > restoStats.sleepTrasGcMs,
  "cap-1718: huecoMotorAprox suma los tramos interiores")
check(tostring(restoStats.capOrigen):find(
  "opción guardada MAX FPS fpsCap=30", 1, true) ~= nil,
  "cap-1718: la ventana anota el origen del cap (got "
  .. tostring(restoStats.capOrigen) .. ")")
restoLinea = FramePacing.stats().restoLinea
check(restoLinea:find("sleepTrasGc=", 1, true) ~= nil
  and restoLinea:find("eventosYExceso=", 1, true) ~= nil
  and restoLinea:find("huecoMotorAprox=", 1, true) ~= nil
  and restoLinea:find("origenCap=", 1, true) ~= nil,
  "cap-1718: la línea parte el hueco interior")
check(restoLinea:find("manda el cap 30 por debajo del panel 60Hz",
  1, true) ~= nil,
  "cap-1718: lectura culpa al cap, no a CPU/GC")

-- [cap-1718] ritmo.log no se trunca al reiniciar el proceso ni
-- depende de append: filesystem falso con append roto, solo
-- read/write. Dos arranques deben conservar ambas líneas de modo.
local ficheroRitmo = nil
love = { filesystem = {
  createDirectory = function() return true end,
  read = function() return ficheroRitmo end,
  write = function(_, contenido) ficheroRitmo = contenido return true end,
  append = function() error("append roto a propósito") end,
} }
FramePacing.reset()
FramePacing.plan({ paced = true, visible = true, cap = 30, hz = 60,
  vsyncOn = true, gated = true, now = 500, presentEnd = 500 })
check(ficheroRitmo ~= nil
  and ficheroRitmo:find("cap=30", 1, true) ~= nil
  and ficheroRitmo:find("origenCap=opción guardada", 1, true) ~= nil,
  "cap-1718: primera línea con origen llega a ritmo.log sin append")
FramePacing.reset() -- reinicio del proceso (volver al lanzador)
FrameCap.applyOptions({ fpsCap = 60 })
FramePacing.plan({ paced = true, visible = true, cap = 60, hz = 60,
  vsyncOn = true, gated = true, now = 600, presentEnd = 600 })
check(ficheroRitmo:find("cap=30", 1, true) ~= nil
  and ficheroRitmo:find("cap=60", 1, true) ~= nil
  and ficheroRitmo:find("arranque del motor", 1, true) ~= nil,
  "cap-1718: el reinicio conserva la cola anterior de ritmo.log")
love = nil
FrameCap.applyOptions({ fpsCap = 60 })

-- DrawBatch: many adds, one submission, state captured/restored,
-- capacity overflow flushes and restarts.
local draws, batches = 0, 0
love = {
  graphics = {
    newSpriteBatch = function(_, capacity)
      batches = batches + 1
      return {
        capacity = capacity, n = 0,
        add = function(self) self.n = self.n + 1 end,
        clear = function(self) self.n = 0 end,
      }
    end,
    draw = function() draws = draws + 1 end,
    getShader = function() return "shader" end,
    setShader = function() end,
    getBlendMode = function() return "alpha", "alphamultiply" end,
    setBlendMode = function() end,
    getCanvas = function() return nil end,
    setCanvas = function() end,
    getColor = function() return 1, 1, 1, 1 end,
    setColor = function() end,
  },
}
local DrawBatch = require("src.core.DrawBatch")
local batch = DrawBatch.new({}, 4)
batch:begin()
for i = 1, 10 do batch:add(nil, i, i) end
batch:flush()
eq(batch.added, 10, "batch counted every add")
eq(draws, 3, "10 adds at capacity 4 coalesce to 3 submissions")
eq(batch.submissions, 3, "batch reports its submissions")
check(batches >= 1, "batch allocated a SpriteBatch")

T.finish("frame_pacing_test")
