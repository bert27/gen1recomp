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
-- 1,31 -> techo 0,6 (2026-12-13, log 054940: techos 1,2/2,0/4,0
-- gastaban 3-4 ms en los fotogramas que entraban).
approx(GcSolape.presupuesto({
  ahora = 100.014, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 5.35,
}), 0.6, 1e-9, "Celeste: techo 0,6 ms en solape")

-- Con deuda de montón el techo sube a 1,2.
approx(GcSolape.presupuesto({
  ahora = 100.014, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 5.35, deuda = true,
}), 1.2, 1e-9, "deuda: techo 1,2 ms")

-- Fotograma ligero (menú, fase 6 ms, present espera 10,5): ventana
-- ancha probada, techo 1,2 (antes 4,0: gastaba de más al entrar).
approx(GcSolape.presupuesto({
  ahora = 100.006, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 10.5,
}), 1.2, 1e-9, "ligero: ventana ancha techo 1,2 ms")
-- Ligero pero present apenas espera: sin ventana ancha probada,
-- manda la espera real como antes.
approx(GcSolape.presupuesto({
  ahora = 100.006, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 3.0,
}), 0.6, 1e-9, "ligero sin ventana ancha: techo 0,6 ms")

-- Fotograma ya tarde (fase 20 ms, perdió el vblank): sin hueco
-- real, cero. Antes envolvía al vencimiento siguiente e inventaba
-- ventana en un fotograma ya de dos periodos.
eq(GcSolape.presupuesto({
  ahora = 100.020, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 5.35,
}), 0, "tarde: sin hueco real, cero GC")
eq(GcSolape.presupuestoPump({
  ahora = 100.020, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 5.35, hayPump = true, turnoPump = true,
}), 0, "tarde: sin hueco real, cero bombeo")
-- [resto-153] Dos periodos con espera probada (Celeste zoom
-- lejos PR #153: fase 27,8 ms, restante 5,53 al vencimiento de
-- 33,33, EMA de present ~11): la espera muerta paga el techo de
-- siempre sin mover el retorno de present. Antes: cero siempre
-- en este régimen y la deuda caía dentro del trabajo.
approx(GcSolape.presupuesto({
  ahora = 100.0278, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 11, presentUltimoMs = 11,
}), 1.2, 1e-9, "dos periodos: GC ventana ancha techo 1,2")
approx(GcSolape.presupuesto({
  ahora = 100.0278, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 11, presentUltimoMs = 11, deuda = true,
}), 1.2, 1e-9, "dos periodos con deuda: GC techo 1,2")
approx(GcSolape.presupuestoPump({
  ahora = 100.0278, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 11, presentUltimoMs = 11,
  hayPump = true, turnoPump = true,
}), 1.988, 0.01, "dos periodos: bombeo acotado en la espera")
-- Dos periodos sin espera probada (EMA corta): cero, la rejilla
-- no inventa ventana.
eq(GcSolape.presupuesto({
  ahora = 100.0278, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 2.0, presentUltimoMs = 11,
}), 0, "dos periodos sin espera probada: cero GC")
eq(GcSolape.presupuestoPump({
  ahora = 100.0278, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 2.0, presentUltimoMs = 11,
  hayPump = true, turnoPump = true,
}), 0, "dos periodos sin espera probada: cero bombeo")
-- Restante pegado al vencimiento (fase 32,8, restante 0,53 bajo
-- la guarda): cero aunque la espera sea probada.
eq(GcSolape.presupuesto({
  ahora = 100.0328, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 11, presentUltimoMs = 11,
}), 0, "dos periodos sin restante: cero GC")
-- Tirón de más de tres periodos: la rejilla ya no describe
-- nada, cero.
eq(GcSolape.presupuesto({
  ahora = 100.070, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 11, presentUltimoMs = 11,
}), 0, "tirón >3 periodos: cero GC")
-- Último present largo (>8,3 ms): GC cero aunque la fase sea
-- temprana; el bombeo no hereda esa guarda del GC.
eq(GcSolape.presupuesto({
  ahora = 100.008, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 8, presentUltimoMs = 12,
}), 0, "present >8,3 ms: GC cero")
approx(GcSolape.presupuestoPump({
  ahora = 100.008, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 8, presentUltimoMs = 12, hayPump = true,
}), 2.0, 1e-9, "present >8,3 ms: bombeo sigue con hueco real")
-- Guarda por peor paso atómico: bloquea el GC, no el bombeo.
eq(GcSolape.presupuesto({
  ahora = 100.008, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 8, pasoPeorMs = 11.6,
}), 0, "peor paso 11,6 sin hueco: GC cero")
approx(GcSolape.presupuestoPump({
  ahora = 100.008, ultimoPresentFin = 100, periodoMs = 1000 / 60,
  presentEmaMs = 8, pasoPeorMs = 11.6, hayPump = true,
}), 2.0, 1e-9, "peor paso GC no bloquea el bombeo")
-- Sin espera de present probada (EMA ausente) no hay hueco real:
-- antes el suelo max(EMA*0,6, 0,6) inventaba 0,6 ms.
eq(GcSolape.presupuesto({
  ahora = 100.006, ultimoPresentFin = 100, periodoMs = 1000 / 60,
}), 0, "sin EMA de present: cero")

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
-- 0,6 ms -> 2 pasos y para. El paso atómico peor queda registrado.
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
eq(pasos, 2, "ejecutor: 2 pasos de 0,3 ms en 0,6 ms")
approx(gastado, 0.6, 1e-6, "ejecutor: gasto = presupuesto")
approx(GcSolape.stats().pasoPeorMs, 0.3, 1e-6, "peor paso registrado")
approx(GcSolape.ultimoMs(), 0.6, 1e-6, "último gasto para holgura")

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
