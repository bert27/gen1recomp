-- Dedup por contenido en el lote de personajes: la grabacion del
-- mod copia cada vector en su propia tabla, asi que dos uniformes
-- vec con el mismo valor deben enviarse una vez por segmento.
-- Ejecutar desde la raiz del fork:
--   lua tests/test_draw_batch_characters_dedup.lua
local root = arg[0]:match("^(.*)/tests/[^/]+$") or "."
package.path = root .. "/?.lua;" .. package.path

local Characters = require("src.mods.DrawBatchSubmitCharacters")

local fallos = 0
local function check(nombre, cond)
  if cond then print("OK  " .. nombre)
  else fallos = fallos + 1 print("FALLO " .. nombre) end
end

local envios = {}
local sh = { hasUniform = function() return true end,
  send = function(_, nombre) envios[#envios + 1] = nombre end }
local mesh = { setDrawRange = function() end,
  setTexture = function() end,
  getTexture = function() return nil end }
local tex = { setFilter = function() end,
  getFilter = function() return "nearest", "nearest", 1 end,
  setWrap = function() end,
  getWrap = function() return "clamp", "clamp" end }
local g = { draw = function() end, setMeshCullMode = function() end }

local function lote()
  return { shader = sh, items = {
    { tipo = "uniforme", nombre = "primitiveColor",
      valor = { 1, 0.5, 0.25, 1 } },
    { tipo = "uniforme", nombre = "primitiveColor",
      valor = { 1, 0.5, 0.25, 1 } },
    { tipo = "uniforme", nombre = "primaryWrapMode",
      valor = { 1, 0 } },
    { tipo = "uniforme", nombre = "primaryWrapMode",
      valor = { 1, 0 } },
    { tipo = "estado", nombre = "cull", a = "back" },
    { tipo = "estado", nombre = "cull", a = "back" },
    { tipo = "textura", mesh = mesh, texture = tex,
      filtro = "nearest", aniso = 1,
      wrapS = "clamp", wrapT = "clamp" },
    { tipo = "dibujo", mesh = mesh },
  } }
end

local ok, res = Characters.submit(g, lote())
check("segmento completo con 1 dibujo", ok and res.draws == 1)
check("vec repetidos se envian una vez (evitados=3)",
  res.evitados == 3 and #envios == 2)
envios = {}
local ok2, res2 = Characters.submit(g, lote())
check("el dedup no cruza segmentos",
  ok2 and res2.evitados == 3 and #envios == 2)

print(fallos == 0 and "TODO OK" or ("FALLOS=" .. fallos))
os.exit(fallos == 0 and 0 or 1)
