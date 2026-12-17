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
    if shader.hasUniform then
      local ok, has = pcall(shader.hasUniform, shader, u.name)
      if ok and not has then
        return nil, "uniforme ausente en el shader: " .. u.name
      end
    end
    local value = u.row or u.texture or u.value
    if value == nil then
      return nil, "uniforme " .. u.name .. " sin valor"
    end
    if porShader[u.name] ~= value then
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
      porShader[u.name] = value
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
end

return Uniforms
