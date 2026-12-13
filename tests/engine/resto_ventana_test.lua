--   luajit tests/engine/resto_ventana_test.lua
-- Ventana [resto] discriminante (log 20261213_054940, fork dev
-- bea2cbb1): pumpSolape/pumpTrasPresent salían sin-dato en todas
-- las ventanas (solo se anotaba gasto > 0) y gcSolape era media
-- solo de fotogramas con gasto (3,0-4,1 ms) sumada en tramos como
-- por fotograma (sinAtribuir -2,8..-4,3). Ahora: muestra siempre
-- (0,00 medido frente a sin-dato), medias por fotograma, conteos
-- con gasto/cola, id de ventana, hora y contexto pantalla/mapa
-- pedidos una vez por ventana. Más: sin sleep en panel y GC cero
-- sin hueco real / tras present >8,3 ms, techo tras present 0,6.

package.path = "./?.lua;./?/init.lua;" .. package.path

local T = require("tests.harness")
local check, eq = T.check, T.eq
local FramePacing = require("src.core.FramePacing")
local PERIODO = 1000 / 60

local function aprox(got, want, msg)
  check(type(got) == "number" and math.abs(got - want) < 1e-6,
    ("%s (got %s, want ~%s)"):format(msg, tostring(got), tostring(want)))
end

-- Ventana con todo a cero medido: sin cola GPU, flush ~0, GC en
-- solape sin gasto (sin EMA de present aún no hay hueco real).
FramePacing.reset()
FramePacing.setContextoResto(function() return "overworld map=CELESTE" end)
local t = 1000
for _ = 1, 4 do
  FramePacing.noteRestoUpdate(t, t + 0.002, true)
  FramePacing.noteRestoDraw(t + 0.002, t + 0.014)
  FramePacing.noteRestoFlush(0.01)
  FramePacing.notePumpSolape(0, false)
  FramePacing.gcSolape({
    cap = 60, hz = 60, clock = function() return t + 0.014 end,
    gc = function(op) return op == "step" end,
  })
  FramePacing.noteRestoPresent(t + 0.014, t + PERIODO / 1000)
  FramePacing.noteTrabajoExtra(0)
  t = t + PERIODO / 1000
end
local resto = FramePacing.stats().resto
aprox(resto.pumpSolapeMs, 0, "pumpSolape cero medido, no sin-dato")
eq(resto.pumpSolapeCola, 0, "cola GPU: 0 fotogramas con cola")
eq(resto.nPumpSolape, 4, "muestras pumpSolape en cada fotograma")
aprox(resto.pumpTrasPresentMs, 0, "pumpTrasPresent cero medido")
eq(resto.nPump, 4, "muestras pumpTrasPresent en cada present")
aprox(resto.flushMs, 0.01, "flush medido por fotograma")
eq(resto.nFlush, 4, "muestras flush en cada fotograma")
aprox(resto.gcSolapeMs, 0, "gcSolape cero medido")
eq(resto.gcSolapeConGasto, 0, "gcSolape sin fotogramas con gasto")
local linea = FramePacing.stats().restoLinea
check(linea:find("ventana=#1 4f", 1, true) ~= nil, "id de ventana")
check(linea:find("hora=", 1, true) ~= nil, "hora de la ventana")
check(linea:find("contexto=[overworld map=CELESTE]", 1, true) ~= nil,
  "contexto pantalla/mapa en la línea")
check(linea:find("pumpSolape=0.00 (0/4f con gasto, cola 0f)", 1, true)
  ~= nil, "pumpSolape con conteos en la línea")
check(linea:find("pumpTrasPresent=0.00 (0/4f con gasto)", 1, true)
  ~= nil, "pumpTrasPresent con conteos en la línea")
check(linea:find("pumpSolape=sin-dato", 1, true) == nil
  and linea:find("pumpTrasPresent=sin-dato", 1, true) == nil
  and linea:find("gcSolape=sin-dato", 1, true) == nil
  and linea:find("flush=sin-dato", 1, true) == nil,
  "ningún tramo medido sale sin-dato")

-- gcSolape es media POR FOTOGRAMA de la ventana, no solo de los
-- que gastan: un fotograma con 0,6 ms y otro con 0 -> 0,30.
FramePacing.reset()
FramePacing.noteRestoPresent(2000, 2000.00535) -- rejilla + EMA
local reloj = 2000.00535 + 0.014
FramePacing.noteRestoUpdate(2000.00535, 2000.00735, true)
FramePacing.noteRestoDraw(2000.00735, reloj)
local gasto = FramePacing.gcSolape({
  cap = 60, hz = 60, clock = function() return reloj end,
  gc = function(op)
    if op == "step" then reloj = reloj + 0.0003 end
    if op == "count" then return 190 * 1024 end
    return false
  end,
})
aprox(gasto, 0.6, "solape gasta el techo 0,6")
FramePacing.noteRestoPresent(reloj, reloj + 0.002)
local t2 = reloj + 0.002
FramePacing.noteRestoUpdate(t2, t2 + 0.002, true)
FramePacing.noteRestoDraw(t2 + 0.002, t2 + 0.016)
-- Fase pegada al vencimiento: sin hueco, muestra a cero.
FramePacing.gcSolape({
  cap = 60, hz = 60, clock = function() return t2 + 0.016 end,
  gc = function() return false end,
})
FramePacing.noteRestoPresent(t2 + 0.016, t2 + PERIODO / 1000)
resto = FramePacing.stats().resto
aprox(resto.gcSolapeMs, 0.3, "gcSolape media por fotograma (0,6+0)/2")
eq(resto.gcSolapeConGasto, 1, "un fotograma con gasto de dos")

-- Sin sleep en panel: gated confirmado y panel empírico (sonda
-- gated=false pero present espera de verdad, cap al nivel panel).
FramePacing.reset()
FramePacing.noteWork(0.013)
local sleep, modo = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = true, now = 300, presentEnd = 300,
})
eq(modo, "panel", "cap=panel gated: modo panel")
eq(sleep, 0, "panel: sleep cero")
for i = 1, 40 do
  FramePacing.noteRestoPresent(400 + i * 0.0167, 400 + i * 0.0167 + 0.006)
end
sleep, modo = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = false, now = 500, presentEnd = 500,
})
eq(modo, "panel", "present esperando pese a gated=false: panel")
eq(sleep, 0, "panel empírico: sleep cero")

-- GC tras present: cero sin hueco, cero tras present >8,3 ms y
-- techo 0,6 con hueco (antes 1,2/2,5).
FramePacing.reset()
FramePacing.noteWork(0.008)
local reloj3 = 600
local function gcFalso(op)
  if op == "step" then reloj3 = reloj3 + 0.0003 end
  if op == "count" then return 100 * 1024 end
  return false
end
eq(FramePacing.gcStep(0, {
  clock = function() return reloj3 end, gc = gcFalso,
}), 0, "sin hueco real: GC tras present cero")
aprox(FramePacing.gcStep(0.010, {
  clock = function() return reloj3 end, gc = gcFalso,
}), 0.6, "con hueco: techo 0,6 tras present")
FramePacing.noteRestoPresent(700, 700.020) -- present largo
eq(FramePacing.gcStep(0.010, {
  clock = function() return reloj3 end, gc = gcFalso,
}), 0, "present >8,3 ms: GC tras present cero")
eq(FramePacing.gcSolape({
  cap = 60, hz = 60, clock = function() return 700.020 + 0.006 end,
  gc = gcFalso,
}), 0, "present >8,3 ms: GC en solape cero")

-- [reparacion-142] Atribución alineada fork+mod: id de
-- ventana/fotograma compartidos, tardíos clasificados,
-- peor fotograma >33,4 con desglose y coste de telemetría.
FramePacing.reset()
FramePacing.setContextoResto(function()
  return "overworld map=CELESTE" end)
local t4 = 2000
for i = 1, 3 do
  local paso = (i == 2) and 0.050 or PERIODO / 1000
  FramePacing.noteRestoUpdate(t4, t4 + 0.005, true)
  FramePacing.noteRestoDraw(t4 + 0.005, t4 + 0.029)
  FramePacing.notePumpSolape(0, false)
  FramePacing.noteRestoPresent(t4 + paso - 0.001, t4 + paso)
  t4 = t4 + paso
end
local idV, framesV, fotogramaV = FramePacing.ventanaActual()
eq(idV, 1, "ventanaActual: id compartido con el mod")
eq(framesV, 3, "ventanaActual: fotogramas de ventana")
eq(fotogramaV, 3, "ventanaActual: fotograma total")
local medias = FramePacing.mediasResto()
check(medias ~= nil and medias.peorMs > 33.4,
  "peor fotograma >33,4 registrado")
eq(medias.peorFotograma, 2, "peor fotograma nombrado")
aprox(medias.peorDibujoMs, 24, "peor: dibujo del fotograma")
local lineaAtr = FramePacing.stats().restoLinea
check(lineaAtr:find("fotograma=3", 1, true) ~= nil,
  "línea resto con fotograma total")
check(lineaAtr:find("trabajo=", 1, true) ~= nil
  and lineaAtr:find("tardios%(aTiempo=") ~= nil
  and lineaAtr:find("peorFotograma%(fotograma=2") ~= nil,
  "trabajo, tardíos clasificados y peor en la línea")
check(medias.sinAtribuirMs ~= nil,
  "sinAtribuir presente para cerrar la atribución")

T.finish("resto_ventana_test")
