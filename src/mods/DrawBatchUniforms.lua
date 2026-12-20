-- Bloque de uniformes compartido de un lote de dibujo.
-- ============================================================================
-- Envia la lista ordenada { name=, value=|row=|texture= } al
-- shader del lote con deduplicado por shader+nombre (numero o
-- identidad de tabla/textura). OJO: esta cache es del motor; si
-- el mod manda los mismos uniformes por su cuenta entre lotes,
-- su cache y esta pueden divergir. Contrato: un uniform que va
-- en el bloque lo manda solo el lote, o el mod invalida su
-- cache tras execute (docs/draw-batch.md).
-- ============================================================================

local Uniforms = {}
local cache = setmetatable({}, { __mode = "k" })
-- hasUniform por shader+nombre cacheado (mismo criterio que
-- personajes): el programa no cambia tras compilar y antes se
-- pagaba un pcall por uniforme en cada execute.
local hasCache = setmetatable({}, { __mode = "k" })
local function shaderHasUniform(shader, nombre)
  local porNombre = hasCache[shader]
  if not porNombre then
    porNombre = {}; hasCache[shader] = porNombre
  end
  local tiene = porNombre[nombre]
  if tiene == nil then
    local ok, res = pcall(shader.hasUniform, shader, nombre)
    if not ok then return nil end -- error no se congela
    tiene = res and true or false
    porNombre[nombre] = tiene
  end
  return tiene
end

function Uniforms.send(shader, uniforms)
  if not uniforms then return true end
  if not shader then
    return nil, "uniformes sin shader en el lote"
  end
  local porShader = cache[shader]
  if not porShader then
    porShader = {}
    cache[shader] = porShader
  end
  for i, u in ipairs(uniforms) do
    if type(u) ~= "table" or type(u.name) ~= "string" then
      return nil, "uniforme " .. i .. " invalido"
    end
    if shader.hasUniform
        and shaderHasUniform(shader, u.name) == false then
      return nil, "uniforme ausente en el shader: " .. u.name
    end
    local value = u.row
    if value == nil then value = u.texture end
    if value == nil then value = u.value end
    if value == nil then
      return nil, "uniforme " .. u.name .. " sin valor"
    end
    -- Fila mutada en la misma tabla: identidad no basta.
    local cacheado = porShader[u.name]
    local igual = cacheado == value
    if igual and u.row and type(cacheado) == "table" then
      igual = false
      if #cacheado == #u.row then
        igual = true
        for j = 1, #u.row do
          if cacheado[j] ~= u.row[j] then igual = false break end
        end
      end
    end
    if not igual then
      local ok, err
      if u.row then
        ok, err = pcall(shader.send, shader, u.name,
          "row", u.row)
      else
        ok, err = pcall(shader.send, shader, u.name, value)
      end
      if not ok then
        return nil, "uniforme " .. u.name .. ": "
          .. tostring(err)
      end
      if u.row then
        local copia = {}
        for j = 1, #u.row do copia[j] = u.row[j] end
        porShader[u.name] = copia
      else
        porShader[u.name] = value
      end
    end
  end
  return true
end


--- Olvida un uniform (tras enviar el modelo por entrada, el
--- valor ya no es el del bloque compartido).
function Uniforms.forget(shader, name)
  local c = cache[shader]
  if c then c[name] = nil end
end

function Uniforms._resetForTest()
  cache = setmetatable({}, { __mode = "k" })
  hasCache = setmetatable({}, { __mode = "k" })
end

return Uniforms
