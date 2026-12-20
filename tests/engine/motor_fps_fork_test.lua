--   luajit tests/engine/motor_fps_fork_test.lua
-- Frente motor-fps (fork): periodo de solape cap>panel, lotes sin
-- trabajo repetido por item/draw y queries GPU sin fuga. Todo con
-- stubs: no prueba FPS en Mac, prueba que el trabajo repetido
-- desaparece y que la semantica (orden, restauraciones, motivos)
-- es la misma. High no se recorta; low/DISPLAY no se inflan.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tests.harness")
local check, eq = T.check, T.eq
local function approx(got, want, msg)
  check(type(got) == "number" and math.abs(got - want) <= 1e-6,
    ("%s (got %s, want ~%s)"):format(msg, tostring(got), tostring(want)))
end

-- 1. Periodo de solape: cap120/panel60 presenta cada 16,7 ms.
-- Fase 7 ms, present EMA 5,35: con periodo 8,3 (1000/cap) el
-- presupuesto GC era 0,37 ms; con el periodo que manda hay
-- ventana ancha probada y techo 1,2.
local FramePacing = require("src.core.FramePacing")
local function solape(cap, hz)
  FramePacing.reset()
  FramePacing.noteWork(0.007)
  FramePacing.noteRestoPresent(100, 100.00535)
  local reloj = 100.00535 + 0.007
  return FramePacing.gcSolape({ cap = cap, hz = hz,
    clock = function() return reloj end,
    gc = function(op)
      if op == "step" then reloj = reloj + 0.0003 end
      if op == "count" then return 100 * 1024 end
      return false
    end })
end
approx(solape(120, 60), 1.2, "cap120/panel60: solape usa 16,7 ms (ventana ancha)")
approx(solape(60, 120), 1.2, "cap60/panel120: sin cambio")
check(solape(0, 120) < 0.5, "DISPLAY/panel120: no se infla a 16,7")
-- Bombeo en la misma ventana (turno par sin deuda).
FramePacing.reset()
FramePacing.noteRestoPresent(100, 100.00535)
local relojP = 100.00535 + 0.007
local function pumpPresupuesto()
  return FramePacing.presupuestoPumpSolape({ cap = 120, hz = 60,
    hayPump = true, clock = function() return relojP end,
    gc = function(op) if op == "count" then return 100 * 1024 end end })
end
pumpPresupuesto()
approx(pumpPresupuesto(), 1.926, "cap120/panel60: bombeo con hueco real")

-- 2. Compacto: agrupacion estable, validar una vez por generacion.
local Compact = require("src.mods.DrawBatchCompact")
Compact._setDepsForTest({ native = false })
local batch = { n = 4, generation = 1, orderIndependent = true,
  meshId = { 1, 2, 1, 2 }, texId = { 1, 1, 1, 1 },
  first = { 1, 1, 5, 9 }, count = { 4, 4, 4, 4 },
  instances = { 0, 0, 0, 0 }, modelId = { 0, 0, 0, 0 } }
local draws = Compact.lua(batch)
eq(draws, 3, "compacto agrupa y fusiona rangos contiguos")
eq(Compact.scratch.entry[1], 1, "orden: primer grupo primero")
eq(Compact.scratch.count[1], 8, "fusion 1+3 en un draw")
eq(Compact.scratch.entry[2], 2, "orden interno del grupo")
batch.meshId[1] = 0 -- mutacion imposible desde el mod; cache manda
check(Compact.lua(batch) ~= nil, "validar cacheado por generacion")
batch.generation = 2
eq(Compact.lua(batch), nil, "generacion nueva revalida y rechaza")
batch.meshId[1] = 1; batch.generation = 3
eq(Compact.lua(batch, "abc"), nil, "visible se chequea siempre")
-- Fallback nativo->lua sin revalidar y con el mismo resultado.
Compact._setDepsForTest({ native = function() return nil, "roto" end })
batch.packed = {}
local d2, st2 = Compact.run(batch)
eq(d2, 3, "fallback nativo dibuja lo mismo")
check(st2.falloNativo == true, "fallback nombrado, no verde")

-- 3. Execute: isReleased una vez por malla/textura distinta.
local DrawBatch = require("src.mods.DrawBatch")
local relMesh, relTex, drawnN = 0, 0, 0
local mesh = { setDrawRange = function() end,
  setTexture = function() end,
  isReleased = function() relMesh = relMesh + 1; return false end }
local tex = { getWidth = function() return 8 end,
  isReleased = function() relTex = relTex + 1; return false end }
DrawBatch._setDepsForTest({ env = {}, compact = { native = false },
  graphics = { draw = function() drawnN = drawnN + 1 end } })
local id = DrawBatch.register("mod", { name = "t", entries = {
  { mesh = mesh, texture = tex, first = 1, count = 4 },
  { mesh = mesh, texture = tex, first = 9, count = 4 },
  { mesh = mesh, texture = tex, first = 17, count = 4 } } })
check(id ~= nil, "registro lote repetido")
eq(DrawBatch.execute("mod", id), 3, "execute dibuja 3")
eq(relMesh, 1, "isReleased malla una vez, no por draw")
eq(relTex, 1, "isReleased textura una vez, no por draw")

-- 4. Submit simple: sin rango no se restaura rango; getTexture e
-- isReleased una vez con la misma malla/textura repetida.
local Submit = require("src.mods.DrawBatchSubmit")
local getTex, setRange, rel2 = 0, 0, 0
local curTex = tex
local mesh2 = { setDrawRange = function() setRange = setRange + 1 end,
  setTexture = function(_, t) curTex = t end,
  getTexture = function() getTex = getTex + 1; return curTex end,
  isReleased = function() rel2 = rel2 + 1; return false end }
Submit._setDepsForTest({ env = {}, graphics = {
  draw = function() end, drawInstanced = function() end,
  setShader = function() end } })
local ok, res = Submit.submit("mod", "terreno", { version = 1, items = {
  { mesh = mesh2, texture = tex }, { mesh = mesh2, texture = tex },
  { mesh = mesh2, texture = tex } } })
check(ok and res.draws == 3, "submit terreno dibuja 3")
eq(setRange, 0, "sin first/count no hay setDrawRange de restauracion")
eq(getTex, 1, "getTexture una vez por malla repetida")
eq(rel2, 1, "isReleased una vez en submit")
local okR = Submit.submit("mod", "terreno", { version = 1, items = {
  { mesh = mesh2, texture = tex, first = 1, count = 4 } } })
check(okR and setRange == 2, "con rango se pone y se restaura")

-- 5. Sombras: textura ya enlazada no se re-enlaza.
local setTexS = 0
local meshS = { setTexture = function() setTexS = setTexS + 1 end,
  getTexture = function() return tex end,
  setDrawRange = function() end,
  isReleased = function() return false end }
local shaderS = { send = function() end }
local ident = { 1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1 }
local okS = Submit.submit("mod", "sombras-estatica", { version = 1,
  lightVP = ident,
  shaders = { descarte = shaderS, opaco = shaderS },
  items = { { mesh = meshS, texture = tex, model = ident,
    opaque = false } } })
check(okS, "submit sombras ok")
eq(setTexS, 0, "sombras: ya enlazada no se re-enlaza")

-- 6. Personajes/dinamica: isReleased dedup; uniformes hasUniform 1 vez.
local relC = 0
local meshC = { setDrawRange = function() end,
  setTexture = function() end,
  isReleased = function() relC = relC + 1; return false end }
local okC = Submit.submit("mod", "personajes", { version = 1, items = {
  { tipo = "dibujo", mesh = meshC }, { tipo = "dibujo", mesh = meshC },
  { tipo = "dibujo", mesh = meshC } } })
check(okC, "submit personajes ok")
eq(relC, 1, "personajes: isReleased una vez por malla")
local Uniforms = require("src.mods.DrawBatchUniforms")
Uniforms._resetForTest()
local hasN = 0
local shU = { hasUniform = function() hasN = hasN + 1; return true end,
  send = function() end }
Uniforms.send(shU, { { name = "x", value = 1 } })
Uniforms.send(shU, { { name = "x", value = 2 } })
eq(hasN, 1, "hasUniform cacheado por shader+nombre")

-- 7. GpuTimers elapsed: una lectura, pila fugada y reset activo.
local GpuTimers = require("src.core.GpuTimers")
local lecturas, ends, activa = 0, 0, false
local gl = { ext = false, modo = "elapsed",
  bufInt = { [0] = 0 }, bufU64 = { [0] = 0 },
  beginQuery = function() activa = true end,
  endQuery = function() ends = ends + 1; activa = false end,
  getIv = function() return 1 end,
  getUi64 = function() lecturas = lecturas + 1; return 2000000 end }
GpuTimers._setDepsForTest({ gl = gl })
GpuTimers.beginPhase("dibujo"); GpuTimers.endPhase("dibujo")
GpuTimers.poll()
eq(lecturas, 1, "elapsed se lee una vez, no dos")
eq(GpuTimers.stats().leidas, 1, "elapsed validada")
for _ = 1, 9 do GpuTimers.poll() end -- fotograma 10: muestreo
GpuTimers.beginPhase("terreno") -- sin end: fuga
check(activa, "query elapsed activa tras begin")
GpuTimers.poll()
check(not activa, "poll cierra la pila fugada")
check(GpuTimers.stats().descartadas >= 1, "fuga contada, no muda")
for _ = 1, 9 do GpuTimers.poll() end
GpuTimers.beginPhase("agua")
local endsAntes = ends
GpuTimers.reset()
eq(ends, endsAntes + 1, "reset cierra la query activa antes de reusar")
check(not activa, "reset no deja query activa")

T.finish("motor-fps-fork")
