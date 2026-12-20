-- Lote inmediato de casters Stadium sueltos (submitDrawBatch
-- pase "sombras-dinamica-stadium").
-- ============================================================================
-- El mod ya dejo el lienzo dinamico abierto (canvas, clear,
-- profundidad lequal con escritura, blend replace, cull none)
-- y tradujo la secuencia exacta de sus casters sueltos a items
-- de datos: uniformes (modelMatrix, huesos boneSkin/boneDraw/
-- bonePivot con la forma que ya entro en ese shader, gait,
-- skinEnabled) y dibujos con su textura. Aqui se valida TODO
-- antes del primer draw y se ejecuta en bloque sin volver al
-- mod por parte: shader por item solo cuando cambia, lightVP
-- una vez por shader, uniforme repetido consecutivo con el
-- mismo valor omitido, textura enlazada solo si difiere y
-- restaurada tras el dibujo (la cache de texturas del mod
-- sigue siendo verdad al salir). Los draws GPU son los mismos
-- que sueltos; lo que baja es el Lua->motor del hilo
-- principal. Si algo falla a mitad se devuelve drawn>0 y el
-- mod redibuja exacto: el lienzo guarda la profundidad
-- minima y es idempotente.
-- ============================================================================

local Dynamic = {}
local Validate = require("src.mods.DrawBatchValidate")
local deps = nil -- costura de tests: { graphics= }
-- Scratch reutilizado entre envios (sin basura por fotograma): que
-- shaders ya recibieron lightVP y ultimo valor por shader+uniforme.
-- Sin estas tablas el lote moria en pairs(nil) en cada pase y los
-- casters caian a Lua sueltos (log 20261218_225932: pasesLua=todos,
-- motivo rechazado-por-motor en DrawBatchSubmitShadowDynamic:108).
local lightSentScratch = {}
local lastValueScratch = {}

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
    and type(v.setTexture) == "function"
end

local function isShader(v)
  return (type(v) == "userdata" or type(v) == "table")
    and type(v.send) == "function"
end

local FORMAS = {
  valor = true, tabla = true, unpack = true, matriz = true,
}

local unpackFilas = unpack or table.unpack

--- true, { draws, envios, enviosEvitados }
--- | false, motivo [, { drawn }]
function Dynamic.submit(g, lote)
  local items = lote.items
  if type(items) ~= "table" or #items < 1 then
    return false, "lote-vacio"
  end
  if type(lote.lightVP) ~= "table" or #lote.lightVP < 16 then
    return false, "lightVP-invalida"
  end
  local draws = 0
  Validate.clearSeen()
  for i, item in ipairs(items) do
    if type(item) ~= "table" or not isShader(item.shader) then
      return false, "item-" .. i .. "-sin-shader"
    end
    if Validate.releasedOnce(item.shader, released) then
      return false, "shader-liberado-en-lote"
    end
    if item.tipo == "uniforme" then
      if type(item.nombre) ~= "string" or item.valor == nil
          or not FORMAS[item.forma] then
        return false, "uniforme-invalido-en-lote"
      end
      if item.forma ~= "valor"
          and type(item.valor) ~= "table" then
        return false, "uniforme-invalido-en-lote"
      end
      if item.forma == "matriz" and #item.valor < 16 then
        return false, "matriz-invalida-en-lote"
      end
    elseif item.tipo == "dibujo" then
      if not isMesh(item.mesh) then
        return false, "item-" .. i .. "-sin-malla"
      end
      if Validate.releasedOnce(item.mesh, released) then
        return false, "malla-liberada-en-lote"
      end
      if item.texture ~= nil
          and ((type(item.texture) ~= "userdata"
            and type(item.texture) ~= "table")
            or Validate.releasedOnce(item.texture, released)
            or type(item.mesh.getTexture) ~= "function") then
        return false, "textura-invalida-en-lote"
      end
      draws = draws + 1
    else
      return false, "item-" .. i .. "-tipo-no-soportado"
    end
  end
  Validate.clearSeen()
  if lote.draws ~= nil and lote.draws ~= draws then
    return false, "draws-no-cuadran-en-lote"
  end
  local current, envios, evitados, drawn = nil, 0, 0, 0
  -- Scratch reutilizado: lightSent y ultimo valor por
  -- shader+uniform (skinEnabled/gait se repiten entre partes).
  for k in pairs(lightSentScratch) do lightSentScratch[k] = nil end
  for _, ultimos in pairs(lastValueScratch) do
    for k in pairs(ultimos) do ultimos[k] = nil end
  end
  local lightSent, ultimoPorShader = lightSentScratch, lastValueScratch
  for _, item in ipairs(items) do
    if item.shader ~= current then
      if not pcall(g.setShader, item.shader) then
        return false, "setShader-fallo-en-lote",
          { drawn = drawn }
      end
      current = item.shader
      if not lightSent[current] then
        local ok, err = pcall(current.send, current, "lightVP",
          "row", lote.lightVP)
        if not ok then
          return false, "lightVP-fallo: " .. tostring(err),
            { drawn = drawn }
        end
        lightSent[current] = true
        envios = envios + 1
      end
    end
    if item.tipo == "uniforme" then
      local ultimos = ultimoPorShader[current]
      if not ultimos then
        ultimos = {}
        ultimoPorShader[current] = ultimos
      end
      if ultimos[item.nombre] == item.valor then
        evitados = evitados + 1
      else
        local ok, err
        if item.forma == "matriz" then
          ok, err = pcall(current.send, current, item.nombre,
            "row", item.valor)
        elseif item.forma == "unpack" then
          ok, err = pcall(current.send, current, item.nombre,
            unpackFilas(item.valor))
        else
          ok, err = pcall(current.send, current, item.nombre,
            item.valor)
        end
        if not ok then
          return false, "uniforme-fallo-" .. item.nombre
            .. ": " .. tostring(err), { drawn = drawn }
        end
        envios = envios + 1
        ultimos[item.nombre] = item.valor
      end
    else
      local prevTex, touched = nil, false
      if item.texture ~= nil then
        local ok, cur = pcall(item.mesh.getTexture, item.mesh)
        if not ok then
          return false, "getTexture-fallo-en-lote",
            { drawn = drawn }
        end
        if cur ~= item.texture then
          prevTex, touched = cur, true
          if not pcall(item.mesh.setTexture, item.mesh,
              item.texture) then
            return false, "setTexture-fallo-en-lote",
              { drawn = drawn }
          end
        end
      end
      local ok = pcall(g.draw, item.mesh)
      local okTex = true
      if touched then
        okTex = pcall(item.mesh.setTexture, item.mesh, prevTex)
      end
      if ok and not okTex then
        return false, "restaurar-textura-fallo-en-lote",
          { drawn = drawn + 1 }
      end
      if not ok then
        return false, "draw-fallo-en-lote", { drawn = drawn }
      end
      drawn = drawn + 1
      -- Un draw no invalida el ultimo uniforme: skinEnabled=1
      -- entre partes sigue omitible tras dibujar.
    end
  end
  return true, { draws = draws, envios = envios,
    enviosEvitados = evitados }
end

function Dynamic._setDepsForTest(d)
  deps = d
end

return Dynamic
