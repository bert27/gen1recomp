-- luajit tests/engine/gc_solape_122755_test.lua
-- [gc-122755] Present largo con espera probada ya no anula el
-- solape; paso atomico fuera de la EMA de coste/KB.
package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tests.harness")
local check, eq = T.check, T.eq
local GcSolape = require("src.core.GcSolape")

-- Ciudad Verde 122755: fase 13 ms, restante 3,67, present
-- medio 8,5 y ultimo present 9,5 (>8,3). Antes: 0. Ahora
-- techo con deuda 1,2 acotado por restante/EMA.
local b = GcSolape.presupuesto({
  ahora = 100.013, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 8.5, presentUltimoMs = 9.5, deuda = true,
})
check(b > 0 and b <= 1.2, "present largo probado: hay ventana")
-- Sin espera probada (EMA < 4): cero como antes.
eq(GcSolape.presupuesto({
  ahora = 100.013, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 3.0, presentUltimoMs = 9.5, deuda = true,
}), 0, "present largo sin espera probada: cero")
-- Restante justo (<2,5): cero como antes.
eq(GcSolape.presupuesto({
  ahora = 100.015, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 8.5, presentUltimoMs = 9.5, deuda = true,
}), 0, "present largo restante justo: cero")

-- Paso atomico de 90 ms: trozo a 1 y la prediccion no queda
-- bloqueada (el siguiente presupuesto sigue dando pasos).
GcSolape.reset()
local reloj = 0
local clock = function() return reloj end
local llamadas = 0
local gc = function(_, kb)
  llamadas = llamadas + 1
  reloj = reloj + (llamadas == 1 and 0.090 or 0.00002)
  return false
end
GcSolape.ejecutarPresupuesto(1.2, gc, clock)
eq(GcSolape.stats().trozoKB, 1, "atomico: trozo a 1")
local antes = llamadas
GcSolape.ejecutarPresupuesto(1.2, gc, clock)
check(llamadas > antes, "tras atomico se sigue pagando deuda")
print("gc_solape_122755 OK")
