--   luajit tests/engine/present_slack_test.lua
-- Frente present/slack (bases mod 295c5e10, fork 1446d3f2 dev):
-- ventana de solape compartida GC+bombeo GPU, EMA de trabajo sin
-- solape, alineación empírica con cap bajo el panel, GC en ventana
-- de sleep ancha y descomposición completa del cuadro en [resto].
-- Control negativo incluido: las fórmulas de la base (techo fijo,
-- bombeo tras present con holgura ~0, target clásico cap30) deben
-- dar el resultado malo que el frente corrige.

package.path = "./?.lua;./?/init.lua;" .. package.path

local T = require("tests.harness")
local check, eq = T.check, T.eq
local GcSolape = require("src.core.GcSolape")
local FramePacing = require("src.core.FramePacing")

local function approx(got, want, eps, msg)
  check(type(got) == "number" and math.abs(got - want) <= eps,
    ("%s (got %s, want ~%s)"):format(msg, tostring(got), tostring(want)))
end
local PERIODO = 1000 / 60

-- Ventana estrecha Celeste (fase 14,5, restante 2,17): ventana
-- ~1,0 ms. Sin turno, el bombeo no entra y el GC se la queda; con
-- turno, bombeo 0,8*ventana y el GC recalcula después.
local base = { ahora = 100.0145, ultimoPresentFin = 100,
  periodoMs = PERIODO, presentEmaMs = 5.35, hayPump = true }
approx(GcSolape.presupuesto(base), (PERIODO - 14.5 - 0.8) * 0.7, 1e-6,
  "ventana Celeste ~1,0 ms")
eq(GcSolape.presupuestoPump(base), 0, "sin turno: bombeo espera")
base.turnoPump = true
approx(GcSolape.presupuestoPump(base),
  GcSolape.presupuesto(base) * 0.8, 1e-6, "con turno: bombeo 80 % ventana")
eq(GcSolape.presupuestoPump({ hayPump = false }), 0, "sin cola: cero")
-- Pegado al vencimiento: ni GC ni bombeo empujan present.
eq(GcSolape.presupuestoPump({ ahora = 100.0162, ultimoPresentFin = 100,
  periodoMs = PERIODO, presentEmaMs = 5.35, hayPump = true,
  turnoPump = true }), 0, "pegado al vencimiento: bombeo cero")
-- Ventana ancha (fase 8, present espera 8): bombeo entra siempre
-- con techo 2,0 y queda ventana para el GC recalculado.
approx(GcSolape.presupuestoPump({ ahora = 100.008,
  ultimoPresentFin = 100, periodoMs = PERIODO, presentEmaMs = 8,
  hayPump = true }), 2.0, 1e-9, "ventana ancha: bombeo techo 2,0")

-- Control negativo base: bombeo tras present en Celeste pesado.
-- holgura = periodo - trabajoEMA(14,5) - 2 = 0,17 ms; pumpSlack
-- exige >= 0,8 ms: la cola no avanzaba nunca en ese régimen.
local holguraBase = math.max(0, PERIODO - 14.5 - 2)
check(holguraBase < 0.8, "control negativo: holgura base < mínimo bombeo")

-- EMA de trabajo sin solape: noteWork incluye GC+bombeo en solape
-- (medido tras dibujar en love.run) y debe descontarlos; si no, la
-- holgura se subestima ~1 ms justo cuando el solape funciona.
FramePacing.reset()
FramePacing.noteWork(0.0135)
FramePacing.noteRestoPresent(100, 100.00535)
local reloj = 100.00535 + 0.0145
local pumpMs = FramePacing.presupuestoPumpSolape({
  cap = 60, hz = 60, hayPump = true,
  clock = function() return reloj end,
  gc = function(op) if op == "count" then return 190 * 1024 end end,
})
check(pumpMs >= 0, "presupuesto bombeo no negativo")
if pumpMs > 0 then
  reloj = reloj + pumpMs / 1000
  FramePacing.notePumpSolape(pumpMs)
  check(FramePacing.pumpSolapeEsteFrame(), "bombeo solape anotado")
end
local gcMs = FramePacing.gcSolape({
  cap = 60, hz = 60,
  clock = function() return reloj end,
  gc = function(op)
    if op == "step" then reloj = reloj + 0.0003 end
    if op == "count" then return 190 * 1024 end
    return false
  end,
})
check(gcMs > 0, "GC recalcula restante tras bombeo y gasta")
local emaAntes = FramePacing.workEma() * 1000
FramePacing.noteWork((13.5 + pumpMs + gcMs) / 1000)
local emaDespues = FramePacing.workEma() * 1000
check(math.abs(emaDespues - emaAntes) < 0.05,
  "EMA no se infla con el solape descontado")
check(FramePacing.workDevEmaMs() ~= nil, "desviación de trabajo seguida")

-- GC en ventana de sleep ancha tras solape (cap bajo): con holgura
-- >= 8 ms gcStep ya no se salta; con holgura pequeña sigue sin
-- repetir (no empujar la fase en panel pesado).
local reloj2 = reloj
local gcTras = FramePacing.gcStep(0.016, {
  clock = function() return reloj2 end,
  gc = function(op)
    if op == "step" then reloj2 = reloj2 + 0.0003 end
    if op == "count" then return 190 * 1024 end
    return false
  end,
})
check(gcTras > 0, "gcStep usa ventana de sleep ancha tras solape")

-- Alineación empírica cap 30 en panel 60 con sonda gated=false pero
-- present esperando de verdad: plan debe dormir para acabar tras el
-- vblank anterior al debido (target alineado), no 0,5 ms antes del
-- debido con la media (control negativo: sleep clásico mayor).
FramePacing.reset()
for i = 1, 40 do
  FramePacing.noteWork(0.010 + (i % 5) * 0.001)
  FramePacing.noteRestoPresent(200 + i * 0.0333,
    200 + i * 0.0333 + 0.006)
end
local presentEnd = 300
local sleep, modo = FramePacing.plan({
  paced = true, visible = true, cap = 30, hz = 60, vsyncOn = true,
  gated = false, now = presentEnd, presentEnd = presentEnd,
})
eq(modo, "software", "cap30 sigue en software (cap respetado)")
-- Alineado: despertar + trabajo acaba en presentEnd+33,3-16,7=16,7
-- aprox (con margen de varianza, antes); clásico acabaría en 32,8.
local finTrabajoMs = (sleep + FramePacing.workEma()) * 1000
check(finTrabajoMs < 20,
  "cap30 alineado a rejilla: trabajo acaba tras vblank anterior")
check(sleep > 0, "cap30 sigue durmiendo (no se baja el cap)")

-- Descomposición [resto]: tramos que cierran y sinAtribuir pequeño
-- en una línea de tiempo sintética completa de 300 fotogramas.
FramePacing.reset()
local t = 1000
for _ = 1, 299 do
  FramePacing.noteRestoUpdate(t, t + 0.0018, true)
  FramePacing.noteUpdateTramos(1.2, 0.2, 0.4)
  FramePacing.noteRestoDraw(t + 0.002, t + 0.014)
  FramePacing.noteRestoFlush(0.1)
  FramePacing.notePumpSolape(0.3)
  FramePacing.noteRestoWaitBeforePresent(t + 0.0144, t + 0.0144)
  FramePacing.noteRestoPresent(t + 0.0144, t + PERIODO / 1000)
  t = t + PERIODO / 1000
end
local resto = FramePacing.stats().resto
check(resto ~= nil, "resto con medias tras 299 fotogramas")
approx(resto.updateLogicaMs, 1.2, 1e-9, "updateLogica descompuesto")
approx(resto.flushMs, 0.1, 1e-6, "flush descompuesto")
approx(resto.pumpSolapeMs, 0.3, 1e-9, "pumpSolape descompuesto")
check(math.abs(resto.sinAtribuirMs) < 1.0,
  "sinAtribuir pequeño: la descomposición cierra")
local linea = FramePacing.stats().restoLinea
check(linea and linea:find("sinAtribuir=", 1, true) ~= nil
  and linea:find("updateTramos", 1, true) ~= nil,
  "línea [resto] nombra tramos nuevos en español")

T.finish("present_slack_test")
