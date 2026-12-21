-- Envio inmediato de lotes: mod.mesher:submitDrawBatch.
-- ============================================================================
-- Contrato acordado con los frentes mod (terreno/arboles y
-- sombras estaticas): una llamada por pase/segmento con la
-- lista de items ya decidida por el mod, validacion completa
-- antes del primer draw y false+motivo sin haber dibujado si
-- algo no entra (el mod repite por su Lua exacto). Es la via
-- para listas que se recrean cada fotograma; para conjuntos
-- estables con mascara de visibilidad esta el registro
-- drawBatch* (src/mods/DrawBatch.lua). Ambas comparten la
-- misma regla: los draws los envia love.graphics en bloque
-- desde el motor, sin volver al mod por draw, y ninguna es
-- GL/Metal crudo (ver docs/draw-batch.md).
--
-- Pases terreno/arboles: el mod dejo shader/uniformes/canvas
-- puestos y la textura enlazada; aqui no se toca ese estado.
-- Por item: asignar textura solo si difiere y restaurar la
-- anterior, setDrawRange, draw, setDrawRange(). Sin fusionar
-- rangos: draws devueltos = #items, como espera el mod.
-- Pase sombras-estatica: DrawBatchSubmitShadows.lua.
-- ============================================================================

local Validate = require("src.mods.DrawBatchValidate")
local Shadows = require("src.mods.DrawBatchSubmitShadows")
local Characters = require("src.mods.DrawBatchSubmitCharacters")
local ShadowDynamic = require(
  "src.mods.DrawBatchSubmitShadowDynamic")

local Submit = {}
local deps = nil -- costura de tests: { graphics=, env= }
local _simpleResScratch = { draws = 0, vertices = 0 }
local totals = { submits = 0, draws = 0, rejected = 0,
  lastReason = nil, porPase = {} }

local function anotarPase(pase, draws)
  local st = totals.porPase[pase]
  if not st then
    st = { submits = 0, draws = 0, rejected = 0 }
    totals.porPase[pase] = st
  end
  st.submits = st.submits + 1
  st.draws = st.draws + (draws or 0)
  return st
end

local function graphics()
  if deps and deps.graphics then return deps.graphics end
  return love and love.graphics or nil
end

local released -- definida abajo; releasedOnce la usa
local function disabled() return Validate.disabled(deps) end
local function entero(v, min)
  return type(v) == "number" and v >= min
    and v == math.floor(v) and v < math.huge
end

local function reject(reason)
  totals.rejected = totals.rejected + 1
  totals.lastReason = reason
  return false, reason
end

released = function(v)
  if (type(v) == "userdata" or type(v) == "table")
      and type(v.isReleased) == "function" then
    local ok, rel = pcall(v.isReleased, v)
    return ok and rel == true
  end
  return false
end

local function isMesh(v)
  return (type(v) == "userdata" or type(v) == "table")
    and type(v.setDrawRange) == "function"
    and type(v.setTexture) == "function"
end

local function mesh_getTexture(item)
  return item.mesh and item.mesh.getTexture or nil
end

-- Terreno/arboles/personajes-sprite: validar todo (unica
-- validacion de items: el mod ya no la duplica), luego
-- dibujar en orden.
local function submitSimple(g, lote, pase)
  local items = lote.items
  if type(items) ~= "table" or #items < 1 then
    return reject("lote-vacio")
  end
  local nItems = #items
  local vertices = 0
  Validate.clearSeen()
  for i = 1, nItems do
    local item = items[i]
    if type(item) ~= "table" or not isMesh(item.mesh) then
      Validate.clearSeen(); return reject("item-" .. i .. "-sin-malla")
    end
    if Validate.releasedOnce(item.mesh, released) then
      Validate.clearSeen(); return reject("malla-liberada-en-lote")
    end
    if item.texture ~= nil
        and ((type(item.texture) ~= "userdata"
          and type(item.texture) ~= "table")
          or Validate.releasedOnce(item.texture, released)
          or type(mesh_getTexture(item)) ~= "function") then
      Validate.clearSeen(); return reject("textura-invalida-en-lote")
    end
    if item.first ~= nil and not entero(item.first, 1) then
      Validate.clearSeen(); return reject("rango-invalido-en-lote")
    end
    if item.count ~= nil and not entero(item.count, 1) then
      Validate.clearSeen(); return reject("rango-vacio-en-lote")
    end
    if item.vertices ~= nil
        and not entero(item.vertices, 0) then
      Validate.clearSeen(); return reject("vertices-invalidos-en-lote")
    end
    vertices = vertices + (item.vertices or 0)
  end
  Validate.clearSeen()
  local drawn = 0
  -- Textura que dejo el item anterior en su malla (restaurada):
  -- si el siguiente item repite malla, cur ya se sabe sin
  -- getTexture. Nada del mod corre entre items del lote.
  local lastMesh, lastTex, lastTexKnown = nil, nil, false
  for i = 1, nItems do
    local item = items[i]
    local mesh, prevTex, touched = item.mesh, nil, false
    if item.texture ~= nil then
      local ok, cur = true, nil
      if mesh == lastMesh and lastTexKnown then
        cur = lastTex
      else
        ok, cur = pcall(mesh.getTexture, mesh)
      end
      if not ok then
        totals.rejected = totals.rejected + 1
        totals.lastReason = "getTexture-fallo-en-lote: "
          .. tostring(cur)
        return false, totals.lastReason, { drawn = drawn }
      end
      if cur ~= item.texture then
        -- prevTex puede ser nil (malla sin textura): touched
        -- distingue "restaurar a nil" de "no se toco nada", o la
        -- cache de texturas del mod dejaria de ser verdad.
        prevTex, touched = cur, true
        if not pcall(mesh.setTexture, mesh, item.texture) then
          totals.rejected = totals.rejected + 1
          totals.lastReason = "setTexture-fallo-en-lote"
          return false, totals.lastReason, { drawn = drawn }
        end
      end
    end
    if item.first ~= nil or item.count ~= nil then
      if not pcall(mesh.setDrawRange, mesh,
          item.first or 1, item.count) then
        if touched then pcall(mesh.setTexture, mesh, prevTex) end
        totals.rejected = totals.rejected + 1
        totals.lastReason = "setDrawRange-fallo-en-lote"
        return false, totals.lastReason, { drawn = drawn }
      end
    end
    local ok = pcall(g.draw, mesh)
    -- Restaurar rango solo si se puso: sin first/count el
    -- setDrawRange() era una llamada por item sin efecto.
    local okRango = true
    if item.first ~= nil or item.count ~= nil then
      okRango = pcall(mesh.setDrawRange, mesh)
    end
    local okTex = true
    if touched then
      okTex = pcall(mesh.setTexture, mesh, prevTex)
    end
    if ok and (not okRango or not okTex) then
      -- Dibujo, pero la malla queda con rango/textura del lote:
      -- la cache del mod ya no es verdad; nombrarlo, no verde.
      totals.rejected = totals.rejected + 1
      totals.lastReason = "restaurar-fallo-en-lote"
      return false, totals.lastReason, { drawn = drawn + 1 }
    end
    if not ok then
      totals.rejected = totals.rejected + 1
      totals.lastReason = "draw-fallo-en-lote"
      return false, totals.lastReason, { drawn = drawn }
    end
    drawn = drawn + 1
    lastMesh = mesh
    if item.texture ~= nil then
      lastTex, lastTexKnown = touched and prevTex or item.texture, true
    else
      lastTexKnown = false
    end
  end
  totals.submits = totals.submits + 1
  totals.draws = totals.draws + nItems
  anotarPase(pase or "terreno", nItems)
  _simpleResScratch.draws = nItems
  _simpleResScratch.vertices = vertices
  return true, _simpleResScratch
end

--- mesher:submitDrawBatch(pase, lote)
--- -> true, { draws=N, vertices=V [, cambiosShader=C] }
--- -> false, motivo (sin dibujar si es de validacion; en
---    sombras el mod puede repetir el lote entero: el lienzo
---    guarda la profundidad minima y es idempotente).
function Submit.submit(modId, pase, lote)
  if disabled() then
    return reject("apagado-por-POKEPORT_NO_DRAW_BATCH")
  end
  local g = graphics()
  if not g then return reject("sin-love-graphics") end
  if type(lote) ~= "table" or lote.version ~= 1 then
    return reject("version-no-soportada")
  end
  if pase == "terreno" or pase == "arboles"
      or pase == "personajes-sprite" then
    -- personajes-sprite: grupos fusionados de cartas ya
    -- horneados en una malla, un rango por grupo/textura con
    -- el estado del pase ya puesto por el mod; misma
    -- semantica simple (restaurar textura/rango por item).
    return submitSimple(g, lote, pase)
  end
  if pase == "personajes" then
    local ok, res, parcial = Characters.submit(g, lote)
    if not ok then
      local st = anotarPase(pase, parcial and parcial.drawn or 0)
      st.rejected = st.rejected + 1
      totals.rejected = totals.rejected + 1
      totals.lastReason = res
      return false, res, parcial
    end
    totals.submits = totals.submits + 1
    totals.draws = totals.draws + (res.draws or 0)
    anotarPase(pase, res.draws)
    return true, res
  end
  if pase == "sombras-estatica" then
    local ok, res, parcial = Shadows.submit(g, lote, deps)
    if not ok then
      local st = anotarPase(pase, parcial and parcial.drawn or 0)
      st.rejected = st.rejected + 1
      totals.rejected = totals.rejected + 1
      totals.lastReason = res
      return false, res, parcial
    end
    totals.submits = totals.submits + 1
    totals.draws = totals.draws + (res.draws or 0)
    anotarPase(pase, res.draws)
    return true, res
  end
  if pase == "sombras-dinamica-stadium" then
    local ok, res, parcial = ShadowDynamic.submit(g, lote)
    if not ok then
      local st = anotarPase(pase, parcial and parcial.drawn or 0)
      st.rejected = st.rejected + 1
      totals.rejected = totals.rejected + 1
      totals.lastReason = res
      return false, res, parcial
    end
    totals.submits = totals.submits + 1
    totals.draws = totals.draws + (res.draws or 0)
    anotarPase(pase, res.draws)
    return true, res
  end
  return reject("pase-no-soportado:" .. tostring(pase))
end

function Submit.stats()
  return { submits = totals.submits, draws = totals.draws,
    rejected = totals.rejected,
    lastReason = totals.lastReason, porPase = totals.porPase }
end

function Submit._setDepsForTest(d)
  deps = d
  Validate._resetForTest()
  Validate.clearSeen()
  totals = { submits = 0, draws = 0, rejected = 0,
    lastReason = nil, porPase = {} }
  Shadows._setDepsForTest(d)
  Characters._setDepsForTest(d)
  ShadowDynamic._setDepsForTest(d)
end

return Submit
