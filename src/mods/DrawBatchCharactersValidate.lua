-- Validacion del lote de personajes (DrawBatchSubmitCharacters):
-- todo el segmento se valida antes de tocar estado; uniforme que
-- el shader no tiene se marca _omitir y se cuenta al ejecutar, no
-- es un rechazo. Extraido de DrawBatchSubmitCharacters.lua para
-- que ningun fichero pase de 300 lineas.
local Validate = require("src.mods.DrawBatchValidate")

local CharactersValidate = {}

local function released(v)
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

local ESTADOS = { cull = true, profundidad = true, blend = true }

-- hasUniform por shader+nombre, cacheado con claves debiles:
-- la traduccion del mod cachea los segmentos y cada
-- reproduccion revalidaba cada uniforme llamando hasUniform
-- (sesion 105955: 9429 segmentos en 5 s en sombra). El
-- programa de un shader no cambia tras compilar; si el
-- shader se libera, la entrada muere con el (clave debil)
-- y el send fallaria como hoy, sin verde nuevo.
local _hasUniformCache = setmetatable({}, { __mode = "k" })
local function shaderHasUniform(sh, nombre)
  local porNombre = _hasUniformCache[sh]
  if not porNombre then
    porNombre = {}
    _hasUniformCache[sh] = porNombre
  end
  local tiene = porNombre[nombre]
  if tiene == nil then
    local ok, res = pcall(sh.hasUniform, sh, nombre)
    -- Solo se cachea la respuesta firme; un error no se
    -- congela como "no tiene" para la sesion.
    if not ok then return nil end
    tiene = res and true or false
    porNombre[nombre] = tiene
  end
  return tiene
end

local function entero(v)
  return type(v) == "number" and v >= 1
    and v == math.floor(v) and v < math.huge end
-- Valida todo y marca uniformes omitidos (sin tocar estado).
local function validate(lote)
  local items = lote.items
  if type(items) ~= "table" or #items < 1 then
    return "lote-vacio"
  end
  if lote.instancias ~= nil and not entero(lote.instancias) then
    return "instancias-invalidas"
  end
  local sh = lote.shader
  local draws = 0
  local nItems = #items
  for i = 1, nItems do
    local item = items[i]
    if type(item) ~= "table" then
      return "item-" .. i .. "-invalido"
    end
    if item.tipo == "uniforme" then
      if not sh or type(sh.send) ~= "function" then
        return "sin-shader-en-lote"
      end
      if type(item.nombre) ~= "string" or item.nombre == "" then
        return "uniforme-sin-nombre"
      end
      if item.valor == nil and item.fila == nil then
        return "uniforme-sin-valor"
      end
      if item.fila ~= nil and type(item.fila) ~= "table" then
        return "uniforme-fila-invalida"
      end
      item._omitir = nil
      if type(sh.hasUniform) == "function" then
        if shaderHasUniform(sh, item.nombre) == false then
          item._omitir = true
        end
      end
    elseif item.tipo == "textura" then
      if not isMesh(item.mesh) then
        return "item-" .. i .. "-sin-malla"
      end
      if Validate.releasedOnce(item.mesh, released) then
        return "malla-liberada-en-lote"
      end
      if item.texture == nil
          or (type(item.texture) ~= "userdata"
            and type(item.texture) ~= "table")
          or Validate.releasedOnce(item.texture, released) then
        return "textura-liberada-en-lote"
      end
    elseif item.tipo == "estado" then
      if not ESTADOS[item.nombre]
          or type(item.a) ~= "string" then
        return "estado-no-soportado"
      end
    elseif item.tipo == "dibujo" then
      if not isMesh(item.mesh) then
        return "item-" .. i .. "-sin-malla"
      end
      if Validate.releasedOnce(item.mesh, released) then
        return "malla-liberada-en-lote"
      end
      if item.first ~= nil and not entero(item.first) then
        return "rango-invalido-en-lote"
      end
      if item.count ~= nil and not entero(item.count) then
        return "rango-vacio-en-lote"
      end
      if item.instancias ~= nil
          and not entero(item.instancias) then
        return "instancias-invalidas"
      end
      draws = draws + 1
    else
      return "tipo-no-soportado-en-personajes"
    end
  end
  -- Un segmento puede ser solo estado (uniformes/textura
  -- antes de la barrera de huesos que precede al dibujo):
  -- es la forma normal de una parte Stadium, no un error.
  return nil, draws
end

CharactersValidate.validate = validate

return CharactersValidate
