--   luajit tests/engine/ritmo_panel_empirico_test.lua
-- Sesión 2026-12-12 23:09 (ritmo.log): panel 60 Hz, cap 60, la sonda
-- caía de panel (gated=nil) a software (gated=false) y el cuadro se
-- quedaba en 21-24 ms con trabajo 11-14 ms y present esperando
-- 6-7 ms. Aquí se reproduce con esos números: clasificador de la
-- sonda, panel empírico de FramePacing y modelo de rejilla vblank.

package.path = "./?.lua;./?/init.lua;" .. package.path

local fallos = 0
local function check(cond, msg)
  if cond then
    print("ok - " .. msg)
  else
    fallos = fallos + 1
    print("FALLO - " .. msg)
  end
end
local function eq(got, want, msg)
  check(got == want, ("%s (got %s, want %s)")
    :format(msg, tostring(got), tostring(want)))
end

-- Panel conocido de 60 Hz, como en la sesión.
package.preload["src.core.RefreshRate"] = function()
  return { hz = function() return 60 end,
    queried = function() return 60 end }
end

local PresentProbe = require("src.core.PresentProbe")
local FramePacing = require("src.core.FramePacing")

-- Sonda: cadencia estable en el periodo -> gated.
local function intervalos(n, f)
  local t = {}
  for i = 1, n do t[i] = f(i) end
  return t
end
eq(PresentProbe._testClassifyGated(
  intervalos(45, function() return 1 / 60 end)), true,
  "cadencia 16,7 ms estable: gated=true")
-- Cadencia rápida sin freno -> ungated.
eq(PresentProbe._testClassifyGated(
  intervalos(45, function() return 0.008 end)), false,
  "cadencia 8 ms en panel 60: gated=false")
-- Trabajo pesado y variable (la sesión 23:09: intervalos 18-50 ms,
-- mediana ~22 ms, IQR ancho): antes gated=false y sleep software
-- pese a que present esperaba; ahora no concluyente.
local pesada = intervalos(45, function(i)
  return (18 + (i * 7) % 23) / 1000
end)
eq(PresentProbe._testClassifyGated(pesada), nil,
  "cadencia pesada 18-41 ms: no concluyente, no gated=false")
-- Trabajo pesado pero estable a dos periodos: gated, como antes.
eq(PresentProbe._testClassifyGated(
  intervalos(45, function() return 2 / 60 end)), true,
  "cadencia 33,3 ms estable: gated=true")
-- Mezcla con presents más rápidos que el panel: hay evidencia de
-- presents sin freno, fail-closed.
eq(PresentProbe._testClassifyGated(intervalos(45, function(i)
  return (i % 2 == 0) and 0.010 or 0.030
end)), false, "cadencia 10/30 ms: gated=false")

-- Panel empírico: gated=false pero present espera 6,5 ms de media
-- (ventana [resto] de la sesión) -> panel, sleep cero.
local function alimentaPresent(esperaMs, n)
  for i = 1, n do
    local t = 1000 + i
    FramePacing.noteRestoPresent(t, t + esperaMs / 1000)
  end
end
FramePacing.reset()
FramePacing.noteWork(0.0117)
alimentaPresent(6.5, 40)
local sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = false, now = 2000, presentEnd = 2000,
})
eq(mode, "panel", "gated=false con present esperando: panel empírico")
eq(sleep, 0, "panel empírico duerme cero")

-- Con cap por debajo del panel el sleep respeta el cap pedido:
-- el panel empírico no debe convertir un cap 30 en 60.
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 30, hz = 60, vsyncOn = true,
  gated = false, now = 2000, presentEnd = 2000,
})
eq(mode, "software", "cap 30 en panel 60 sigue software")
check(sleep > 0, "cap 30 duerme para respetar el cap")

-- Sin vsync pedido no hay panel empírico.
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = false,
  gated = false, now = 2000, presentEnd = 2000,
})
eq(mode, "software", "vsync apagado sigue software")

-- Present sin espera (vsync realmente sin freno): software clásico.
FramePacing.reset()
FramePacing.noteWork(0.0117)
alimentaPresent(0.1, 40)
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = false, now = 2000, presentEnd = 2000,
})
eq(mode, "software", "present sin espera: software")
check(math.abs(sleep - (1 / 60 - 0.0117 - 0.0005)) < 1e-9,
  "sleep clásico anclado a presentEnd")

-- Autocorrección: si present deja de esperar, la EMA cae y vuelve
-- el sleep software en decenas de fotogramas, no para siempre.
FramePacing.reset()
FramePacing.noteWork(0.0117)
alimentaPresent(6.5, 40)
alimentaPresent(0.1, 60)
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = false, now = 2000, presentEnd = 2000,
})
eq(mode, "software", "present deja de esperar: vuelve software")

-- Trabajo por encima del presupuesto (16,77 ms de la primera
-- ventana): nunca dormir, ni en software.
FramePacing.reset()
FramePacing.noteWork(0.01677)
sleep, mode = FramePacing.plan({
  paced = true, visible = true, cap = 60, hz = 60, vsyncOn = true,
  gated = false, now = 2000, presentEnd = 2000,
})
eq(sleep, 0, "trabajo >= presupuesto: sleep cero")

-- Modelo de rejilla vblank 60 Hz con los números del log.
-- Trabajo gaussiano (media, sigma); present voltea en el primer
-- vblank tras acabar el trabajo. Panel: el GC tras present come
-- ~1,44 ms del periodo (gcMotor de las ventanas panel). Software:
-- retraso total sleepPrevisto = presupuesto - EMA - guarda 0,5 ms,
-- menos ~1,0 ms de despertar anticipado (excesoTrasSleep del log
-- era -0,8..-2,1 ms); el GC va dentro de esa ventana.
local semilla = 230945
local function azar()
  semilla = (semilla * 1103515245 + 12345) % 2147483648
  return semilla / 2147483648
end
local function gauss(media, sigma)
  local u = math.max(azar(), 1e-9)
  local z = math.sqrt(-2 * math.log(u))
    * math.cos(2 * math.pi * azar())
  return math.max(1, media + sigma * z)
end
local PERIODO = 1000 / 60
local function simula(media, sigma, retraso)
  local suma, perdidos, n = 0, 0, 60000
  for _ = 1, n do
    local fin = retraso + gauss(media, sigma)
    local intervalo = math.ceil(fin / PERIODO - 1e-9) * PERIODO
    if intervalo > PERIODO * 1.01 then perdidos = perdidos + 1 end
    suma = suma + intervalo
  end
  return suma / n, perdidos / n
end
local function coste(media, sigma)
  local sleepPrev = math.max(0, PERIODO - math.min(media, PERIODO) - 0.5)
  local gcPanel = media < PERIODO
    and math.min(1.44, (PERIODO - media) * 0.5 + 0.3) or 0
  local panel, perdPanel = simula(media, sigma, gcPanel)
  local soft, perdSoft = simula(media, sigma,
    math.max(0, sleepPrev - 1.0))
  print(("modelo trabajo=%.2f sigma=%d sleepPrev=%.2f "
    .. "panel=%.2fms (%.0f%% perdidos) software=%.2fms "
    .. "(%.0f%% perdidos) coste=%+.2fms/f")
    :format(media, sigma, sleepPrev, panel, perdPanel * 100,
      soft, perdSoft * 100, soft - panel))
  return panel, soft
end
-- Ventanas panel del log: trabajo ~11,7, cuadro 19,7-20,1.
-- Ventanas software: trabajoEMA 11,92, cuadro 22,66.
local panel, soft = coste(11.7, 4)
check(panel > 18.5 and panel < 21, "modelo panel ~19,8 ms como el log")
check(soft > 21.5 and soft < 23.5, "modelo software ~22,6 ms como el log")
check(soft - panel > 1.5, "coste del sleep con trabajo ligero >1,5 ms/f")
-- Con trabajo 13,9 el sleep ya es corto (2,27 ms): coste ~0, el
-- sleep no es el problema en ese régimen y no se promete nada.
panel, soft = coste(13.9, 4)
check(math.abs(soft - panel) < 1, "trabajo 13,9: coste del sleep ~0")
-- Primera ventana: trabajoEMA 16,77, sleep cero en ambos modos.
panel, soft = coste(16.77, 4)
check(math.abs(soft - panel) < 0.5,
  "trabajo 16,77: panel y software coinciden (sleep cero)")

if fallos > 0 then
  print(("ritmo_panel_empirico_test: %d fallos"):format(fallos))
  os.exit(1)
end
print("ritmo_panel_empirico_test: todo ok")
