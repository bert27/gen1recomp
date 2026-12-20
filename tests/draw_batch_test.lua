-- Harness puro de lotes de dibujo: equivalencia viejo/nuevo.
-- Ejecutar desde la raiz del fork: lua tests/draw_batch_test.lua
-- El camino viejo simula el bucle del mod (setTexture +
-- setDrawRange + draw por entrada); el nuevo registra el lote
-- y ejecuta en bloque. La secuencia visible (malla, rango,
-- textura al dibujar) debe ser identica salvo rangos contiguos
-- fusionados, que cubren exactamente los mismos indices.
local root = arg[0]:match("^(.*)/tests/[^/]+$") or "."
package.path = root .. "/?.lua;" .. package.path

local failures, total = 0, 0
local function check(name, cond)
  total = total + 1
  if cond then
    print("ok " .. total .. " - " .. name)
  else
    failures = failures + 1
    print("FAIL " .. total .. " - " .. name)
  end
end

-- love falso: registra cada draw con el estado vigente.
local seq, currentShader = {}, nil
local function newMesh(id)
  local m = { id = id, tex = nil, range = nil, released = false }
  function m:setTexture(t) self.tex = t end
  function m:setDrawRange(f, c)
    self.range = f and (f .. ":" .. c) or nil
  end
  function m:isReleased() return self.released end
  return m
end
local function newTex(id)
  local t = { id = id, released = false }
  function t:getWidth() return 64 end
  function t:isReleased() return self.released end
  return t
end
local function newShader()
  local sh = { sends = {}, released = false }
  function sh:send(name, a, b)
    self.sends[#self.sends + 1] = name
  end
  function sh:hasUniform() return true end
  function sh:isReleased() return self.released end
  return sh
end
local graphics = {
  draw = function(mesh)
    seq[#seq + 1] = mesh.id .. "|" .. (mesh.range or "todo")
      .. "|" .. (mesh.tex and mesh.tex.id or "-")
  end,
  drawInstanced = function(mesh, n)
    seq[#seq + 1] = mesh.id .. "|inst" .. n
  end,
  getShader = function() return currentShader end,
  setShader = function(sh) currentShader = sh end,
}
love = { graphics = graphics }

local Compact = require("src.mods.DrawBatchCompact")
local DrawBatch = require("src.mods.DrawBatch")
Compact._setDepsForTest({ native = false })
DrawBatch._setDepsForTest({ graphics = graphics, env = {} })

local m1, m2 = newMesh("m1"), newMesh("m2")
local t1, t2 = newTex("t1"), newTex("t2")
local sh = newShader()
local entries = {
  { mesh = m1, texture = t1, first = 1, count = 6 },
  { mesh = m1, texture = t1, first = 7, count = 6 },
  { mesh = m2, texture = t2, first = 1, count = 12 },
  { mesh = m1, texture = t1, first = 13, count = 6 },
}

-- 1. Sonda: via lua con motivo (sin nativo inyectado).
local ok, via, reason = DrawBatch.available()
check("available via lua con motivo",
  ok and via == "lua" and reason ~= nil)

-- 2. Equivalencia: viejo draw a draw vs lote (fusiona 1+2).
seq = {}
for _, e in ipairs(entries) do
  e.mesh:setTexture(e.texture)
  e.mesh:setDrawRange(e.first, e.count)
  graphics.draw(e.mesh)
end
local oldSeq = table.concat(seq, " ")
seq = {}
local id = assert(DrawBatch.register("mod", {
  name = "terreno", shader = sh, entries = entries }))
local drawn, stats = DrawBatch.execute("mod", id, {})
check("lote dibuja 3 draws (2 fusionados)",
  drawn == 3 and stats.coalesced == 1)
check("secuencia nueva cubre los mismos indices",
  table.concat(seq, " ")
    == "m1|1:12|t1 m2|1:12|t2 m1|13:6|t1")
check("viejo eran 4 draws", oldSeq:find("m1|7:6|t1") ~= nil)
check("shader restaurado tras execute", currentShader == nil)

-- 3. Visibilidad: mascara de bytes, oculta la entrada 3.
seq = {}
drawn, stats = DrawBatch.execute("mod", id,
  { visible = "\1\1\0\1" })
check("visibilidad descarta y fusiona a traves",
  drawn == 1 and stats.visible == 3
    and seq[1] == "m1|1:18|t1")

-- 4. Visibilidad invalida: nil,err y cero draws.
seq = {}
local bad, err = DrawBatch.execute("mod", id,
  { visible = "\1\1" })
check("visibilidad corta: nil,err sin dibujar",
  bad == nil and err ~= nil and #seq == 0)

-- 5. Textura liberada: prevalidacion, cero draws, fallback.
t2.released = true
seq = {}
bad, err = DrawBatch.execute("mod", id, {})
check("textura liberada: nil,err sin dibujar",
  bad == nil and err:find("liberada") ~= nil and #seq == 0)
t2.released = false

-- 6. Uniformes: deduplicados entre ejecuciones.
DrawBatch.execute("mod", id,
  { uniforms = { { name = "pull", value = 0 } } })
local sends1 = #sh.sends
DrawBatch.execute("mod", id,
  { uniforms = { { name = "pull", value = 0 } } })
check("uniform repetido no se reenvia", #sh.sends == sends1)
DrawBatch.execute("mod", id,
  { uniforms = { { name = "pull", value = 2 } } })
check("uniform cambiado se envia", #sh.sends == sends1 + 1)

-- 7. Modelos por entrada: envio solo al cambiar de modelo.
local ident = { 1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1 }
local moved = { 1,0,0,8, 0,1,0,0, 0,0,1,0, 0,0,0,1 }
local id2 = assert(DrawBatch.register("mod", {
  name = "sombras", shader = sh, orderIndependent = true,
  entries = {
    { mesh = m1, texture = t1, first = 1, count = 6,
      model = ident },
    { mesh = m2, texture = t2, first = 1, count = 6,
      model = moved },
    { mesh = m1, texture = t1, first = 7, count = 6,
      model = ident },
  } }))
seq = {}
drawn, stats = DrawBatch.execute("mod", id2, {})
check("orderIndependent agrupa y fusiona",
  drawn == 2 and stats.coalesced == 1)
check("modelo enviado una vez por grupo",
  stats.modelSends == 2)

-- 8. Registro invalido y lote ajeno: nil,err sin dibujar.
bad, err = DrawBatch.register("mod", {
  name = "malo", entries = { { mesh = {} } } })
check("malla invalida rechazada", bad == nil and err ~= nil)
bad, err = DrawBatch.execute("otro", id, {})
check("lote de otro mod rechazado", bad == nil)

-- 9. Apagado por entorno: sonda y registro lo nombran.
DrawBatch._setDepsForTest({ graphics = graphics,
  env = { POKEPORT_NO_DRAW_BATCH = "1" } })
ok, via, reason = DrawBatch.available()
check("kill switch nombrado",
  not ok and reason:find("POKEPORT_NO_DRAW_BATCH") ~= nil)

-- 10. submitDrawBatch terreno: orden, rango y textura
-- restaurados, draws = #items sin fusionar.
local Submit = require("src.mods.DrawBatchSubmit")
Submit._setDepsForTest({ graphics = graphics, env = {} })
m1.tex, m2.tex = t1, t2
seq = {}
local okS, resS = Submit.submit("mod", "terreno", {
  version = 1, pase = "terreno", items = {
    { tipo = "rango", mesh = m1, texture = t1,
      first = 1, count = 6, vertices = 4 },
    { tipo = "rango", mesh = m1, texture = t2,
      first = 7, count = 6, vertices = 4 },
  } })
check("submit terreno dibuja #items",
  okS and resS.draws == 2 and resS.vertices == 8)
check("submit restaura textura y rango",
  m1.tex == t1 and m1.range == nil)
local badS, errS = Submit.submit("mod", "terreno", {
  version = 1, items = {
    { tipo = "rango", mesh = m1, texture = t1,
      first = 1, count = 0, vertices = 0 } } })
check("submit rango vacio rechazado sin dibujar",
  badS == false and errS ~= nil)
badS, errS = Submit.submit("mod", "inventado",
  { version = 1, items = {} })
check("submit pase desconocido rechazado",
  badS == false and errS == "pase-no-soportado")

-- 11. submitDrawBatch sombras: variante opaca sin textura,
-- lightVP una vez por variante, modelo solo al cambiar.
local shDesc, shOpaco = newShader(), newShader()
m2.tex = t1 -- si el opaco asignara, quedaria t2
seq = {}
okS, resS = Submit.submit("mod", "sombras-estatica", {
  version = 1, pase = "sombras-estatica",
  lightVP = ident,
  shaders = { descarte = shDesc, opaco = shOpaco },
  items = {
    { tipo = "simple", mesh = m1, texture = t1,
      model = ident, opaque = false, vertices = 4 },
    { tipo = "simple", mesh = m2, texture = t2,
      model = ident, opaque = true, vertices = 4 },
    { tipo = "simple", mesh = m2, texture = t2,
      model = moved, opaque = true, vertices = 4 },
  } })
check("submit sombras dibuja y cuenta cambios de shader",
  okS and resS.draws == 3 and resS.cambiosShader == 2)
check("opaco no asigna textura", m2.tex == t1)
local lightSends = 0
for _, s in ipairs(shOpaco.sends) do
  if s == "lightVP" then lightSends = lightSends + 1 end
end
check("lightVP una vez por variante", lightSends == 1)

print(string.format("%d/%d ok", total - failures, total))
os.exit(failures == 0 and 0 or 1)
