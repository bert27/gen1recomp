-- Harness del pase personajes de submitDrawBatch (sin LOVE):
-- orden exacto, uniforme omitido, instanciado, validacion sin
-- dibujar y parcial con drawn/aplicados. Desde la raiz del
-- fork: lua tests/draw_batch_characters_test.lua
local ops = {}
local mesh = { tex = nil,
  setDrawRange = function() end,
  setTexture = function(self, t) self.tex = t
    ops[#ops + 1] = "textura" end,
  getTexture = function(self) return self.tex end }
local tex = { isReleased = function() return false end }
local shader = { send = function(_, n)
    ops[#ops + 1] = "uniforme:" .. n end,
  hasUniform = function(_, n) return n ~= "noExiste" end }
local graphics = {
  draw = function() ops[#ops + 1] = "dibujo" end,
  drawInstanced = function(_, n)
    ops[#ops + 1] = "instanciado:" .. n end,
  setMeshCullMode = function(a)
    ops[#ops + 1] = "cull:" .. a end,
}
package.loaded["src.mods.DrawBatchSubmitShadows"] = {
  submit = function() return false, "no-usado" end,
  _setDepsForTest = function() end }
local Characters = dofile(
  "src/mods/DrawBatchSubmitCharacters.lua")
Characters._setDepsForTest({ graphics = graphics })
package.loaded["src.mods.DrawBatchSubmitCharacters"] = Characters
local Submit = dofile("src/mods/DrawBatchSubmit.lua")
Submit._setDepsForTest({ graphics = graphics, env = {} })

local fallos = 0
local function check(nombre, cond)
  if not cond then fallos = fallos + 1 end
  print((cond and "ok - " or "FALLO - ") .. nombre)
end

local ok, res = Submit.submit("X", "personajes",
  { version = 1, pase = "personajes", shader = shader,
    items = {
      { tipo = "uniforme", nombre = "a", valor = 1 },
      { tipo = "uniforme", nombre = "noExiste", valor = 2 },
      { tipo = "textura", mesh = mesh, texture = tex },
      { tipo = "estado", nombre = "cull", a = "back" },
      { tipo = "dibujo", mesh = mesh },
    } })
check("orden exacto y uniforme omitido contado",
  ok == true and res.draws == 1 and res.omitidos == 1
    and table.concat(ops, "|")
      == "uniforme:a|textura|cull:back|dibujo")

ops = {}
ok, res = Submit.submit("X", "personajes",
  { version = 1, pase = "personajes", shader = shader,
    instancias = 4,
    items = { { tipo = "dibujo", mesh = mesh } } })
check("instanciado del lote", ok == true
  and ops[1] == "instanciado:4")

local mala = { setDrawRange = function() end,
  setTexture = function() end,
  isReleased = function() return true end }
ops = {}
local okV, _, parcial = Submit.submit("X", "personajes",
  { version = 1, pase = "personajes", shader = shader,
    items = { { tipo = "dibujo", mesh = mesh },
      { tipo = "dibujo", mesh = mala } } })
check("validacion completa: nada dibujado",
  okV == false and parcial.drawn == 0
    and parcial.aplicados == 0 and #ops == 0)

-- Segmento solo-estado (uniformes antes de la barrera de
-- huesos de una parte Stadium) es valido.
ok, res = Submit.submit("X", "personajes",
  { version = 1, pase = "personajes", shader = shader,
    items = { { tipo = "uniforme", nombre = "a",
      valor = 1 } } })
check("segmento solo-estado valido",
  ok == true and res.draws == 0)

-- personajes-sprite: rangos simples como terreno.
ops = {}
ok, res = Submit.submit("X", "personajes-sprite",
  { version = 1, pase = "personajes-sprite",
    items = { { tipo = "rango", mesh = mesh, texture = tex,
      first = 1, count = 6, vertices = 4 } } })
check("personajes-sprite dibuja el rango",
  ok == true and res.draws == 1 and res.vertices == 4)

local st = Submit.stats()
check("stats por pase",
  st.porPase.personajes.draws == 2
    and st.porPase["personajes-sprite"].draws == 1)

print(fallos == 0 and "todo ok" or (fallos .. " fallos"))
os.exit(fallos == 0 and 0 or 1)
