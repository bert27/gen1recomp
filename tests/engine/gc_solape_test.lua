--   luajit tests/engine/gc_solape_test.lua
-- GC en solape con la espera de present (sesión 2026-12-13 Celeste:
-- trabajo ~14,5 ms, present 5,35 ms de media, gcMotor tras present
-- 0,66 ms empujando la fase siguiente y deuda pagada a trompicones
-- dentro del trabajo). Presupuesto puro + ejecutor con reloj/GC
-- inyectados + integración con FramePacing (gcStep no repite).

package.path = "./?.lua;./?/init.lua;" .. package.path

local T = require("tests.harness")
local check, eq = T.check, T.eq
local GcSolape = require("src.core.GcSolape")
local FramePacing = require("src.core.FramePacing")

local function approx(got, want, eps, msg)
  check(type(got) == "number" and math.abs(got - want) <= eps,
    ("%s (got %s, want ~%s)"):format(msg, tostring(got), tostring(want)))
end

-- Celeste típico: fase al acabar de dibujar 14,0 ms de 16,67,
-- present espera 5,35 de media. Restante 2,67; (2,67-0,8)*0,7 =
-- 1,31 -> techo 1,2. Antes (tras present) el presupuesto era
-- min(1,2, holgura 0,17*0,5) = 0,085 ms: casi nada.
approx(GcSolape.presupuesto({
  ahora = 100.014, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 5.35,
}), 1.2, 1e-9, "Celeste: techo 1,2 ms en solape")

-- Con deuda de montón el techo sube a 2,0, pero manda el restante.
approx(GcSolape.presupuesto({
  ahora = 100.014, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 5.35, deuda = true,
}), (1000 / 60 - 14 - 0.8) * 0.7, 1e-6, "deuda: manda el restante")

-- Fotograma ligero (menú, fase 6 ms, present espera 10,5): ventana
-- ancha, techo dinámico min(4, restante*0,45)=4,0; el envío sigue a
-- ~6,7 ms del vencimiento. Antes el techo fijo 1,2 desperdiciaba
-- la espera y la deuda la cobraba el automático en trabajo pesado.
approx(GcSolape.presupuesto({
  ahora = 100.006, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 10.5,
}), 4.0, 1e-9, "ligero: ventana ancha hasta 4,0 ms")
-- Ligero pero present apenas espera: sin ventana ancha probada,
-- manda la espera real como antes.
approx(GcSolape.presupuesto({
  ahora = 100.006, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 3.0,
}), 1.2, 1e-9, "ligero sin espera probada: techo 1,2 ms")

-- Fotograma ya tarde (fase 20 ms, perdió el vblank): el vencimiento
-- que manda es el siguiente (33,3), el GC cabe sin empeorar el
-- cuadro de dos periodos.
approx(GcSolape.presupuesto({
  ahora = 100.020, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 5.35,
}), 5.35 * 0.6, 1e-9, "tarde: ventana ancha acotada por espera present")

-- Pegado al vencimiento (fase 16,2 ms): restante 0,47 < guarda ->
-- cero. Nunca empujar present tras el vblank a propósito.
eq(GcSolape.presupuesto({
  ahora = 100.0162, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 5.35,
}), 0, "pegado al vencimiento: cero GC")

-- Present que apenas espera (vsync sin freno): el presupuesto se
-- acota a la espera real, no al restante de rejilla.
approx(GcSolape.presupuesto({
  ahora = 100.006, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 1.0,
}), 0.6, 1e-9, "present corto: acota la espera real")

-- Sin rejilla (primer fotograma) o tras pausa: cero.
eq(GcSolape.presupuesto({ ahora = 100, periodoMs = 1000 / 60 }), 0,
  "sin present anterior: cero")
eq(GcSolape.presupuesto({
  ahora = 101, ultimoPresentFin = 100, periodoMs = 1000 / 60,
}), 0, "pausa de 1 s: cero")

-- Forzado por entorno manda (bisect en campo).
approx(GcSolape.presupuesto({ forzadoMs = 0.5 }), 0.5, 1e-9,
  "forzado manda")

-- Ejecutor: reloj falso que avanza 0,3 ms por paso; presupuesto
-- 1,2 ms -> 4 pasos y para. El paso atómico peor queda registrado.
GcSolape.reset()
local reloj = 100.014
local pasos = 0
local gastado = GcSolape.ejecutar({
  ahora = reloj, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 5.35,
  clock = function() return reloj end,
  gc = function(op)
    if op == "step" then pasos = pasos + 1; reloj = reloj + 0.0003 end
    return false
  end,
})
eq(pasos, 4, "ejecutor: 4 pasos de 0,3 ms en 1,2 ms")
approx(gastado, 1.2, 1e-6, "ejecutor: gasto = presupuesto")
approx(GcSolape.stats().pasoPeorMs, 0.3, 1e-6, "peor paso registrado")
approx(GcSolape.ultimoMs(), 1.2, 1e-6, "último gasto para holgura")

-- Integración: tras GC en solape, gcStep tras present no repite.
FramePacing.reset()
FramePacing.noteWork(0.0145)
FramePacing.noteRestoPresent(100, 100.00535) -- rejilla + EMA present
local reloj2 = 100.00535 + 0.014
local solapeMs = FramePacing.gcSolape({
  cap = 60, hz = 60,
  clock = function() return reloj2 end,
  gc = function(op)
    if op == "step" then reloj2 = reloj2 + 0.0003 end
    if op == "count" then return 190 * 1024 end
    return false
  end,
})
check(solapeMs > 0.5, "integración: solape gasta en Celeste")
local trasMs = FramePacing.gcStep(0.005, {
  clock = function() return reloj2 end,
  gc = function() return false end,
})
eq(trasMs, 0, "integración: gcStep no repite tras solape")

-- Sin solape previo, gcStep sigue funcionando como respaldo.
FramePacing.reset()
FramePacing.noteWork(0.008)
local reloj3 = 200
local respaldoMs = FramePacing.gcStep(0.006, {
  clock = function() return reloj3 end,
  gc = function(op)
    if op == "step" then reloj3 = reloj3 + 0.0003 end
    if op == "count" then return 100 * 1024 end
    return false
  end,
})
check(respaldoMs > 0, "respaldo: gcStep sin solape sigue vivo")

T.finish("gc_solape_test")
