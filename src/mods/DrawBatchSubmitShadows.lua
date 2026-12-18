-- Lote inmediato de sombras estaticas (submitDrawBatch).
-- El mod dejo el lienzo abierto; aqui variante de shader por
-- item, lightVP una vez por variante, model si cambia, orden
-- de items. Validacion antes del primer draw: false+motivo+
-- {drawn} y el mod repite por Lua (lienzo idempotente).
-- Opacos no asignan textura; descarte restaura la previa.
-- first/count = rango 1-based con setDrawRange y restauracion.
-- Instanciados: ModeloFila0..2 con buffer del motor
-- (tm_pack_instance_matrices), atributos soltados al salir.
local Shadows = {}
local Validate = require("src.mods.DrawBatchValidate")
local deps = nil -- costura de tests: { graphics=, pack= }
local instanceBuffer = nil -- { mesh=, data=, ptr=, capacidad= }
local FORMAT = {
  { "ModeloFila0", "float", 4 },
  { "ModeloFila1", "float", 4 },
  { "ModeloFila2", "float", 4 },
}
local IDENTITY = { 1, 0, 0, 0, 0, 1, 0, 0,
  0, 0, 1, 0, 0, 0, 0, 1 }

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

local function entero(v)
  return type(v) == "number" and v >= 1
    and v == math.floor(v) and v < math.huge end
local function variantFor(shaders, item)
  if item.tipo == "instanciado" then
    return item.opaque and shaders.opacoInstanciado
      or shaders.instanciado
  end
  return item.opaque and shaders.opaco or shaders.descarte
end

local packCache, packCacheMotivo = nil, nil
local function packFn()
  if deps and deps.pack then return deps.pack end
  -- require+api por item instanciado era trabajo repetido.
  if packCache then return packCache end
  if packCacheMotivo then return nil, packCacheMotivo end
  local ok, NativeMesher = pcall(require,
    "src.mods.NativeMesher")
  if not ok then
    packCacheMotivo = "sin-NativeMesher: " .. tostring(NativeMesher)
    return nil, packCacheMotivo
  end
  if NativeMesher and NativeMesher.api
      and type(NativeMesher.api.packInstanceMatrices)
        == "function" then
    packCache = NativeMesher.api.packInstanceMatrices
    return packCache
  end
  packCacheMotivo = "packInstanceMatrices-no-expuesto"
  return nil, packCacheMotivo
end

-- Buffer de instancias reutilizable (48 B por instancia).
local function bufferFor(g, n)
  if instanceBuffer and instanceBuffer.capacidad >= n then
    return instanceBuffer
  end
  local cap = 64
  while cap < n do cap = cap * 2 end
  local data = love and love.data or nil
  if not data or not data.newByteData or not g.newMesh then
    return nil
  end
  local okData, bd = pcall(data.newByteData, cap * 48)
  if not okData or not bd or not bd.getFFIPointer then
    return nil
  end
  local okPtr, ptr = pcall(bd.getFFIPointer, bd)
  if not okPtr or not ptr then return nil end
  local okMesh, mesh = pcall(g.newMesh, FORMAT, bd,
    "points", "dynamic")
  if not okMesh or not mesh then return nil end
  if instanceBuffer and instanceBuffer.mesh.release then
    pcall(instanceBuffer.mesh.release, instanceBuffer.mesh)
  end
  instanceBuffer = { mesh = mesh, data = bd, ptr = ptr,
    capacidad = cap }
  return instanceBuffer
end

local function drawInstanced(g, item, yaEra)
  local n = math.floor(tonumber(item.n) or 0)
  local buffer = bufferFor(g, n)
  local pack, packMotivo = packFn()
  if not buffer or not pack then
    return false, "sin-empaquetado-instancias: "
      .. tostring(packMotivo or "sin-buffer-instancias")
  end
  if not item.opaque and item.texture and not yaEra then
    if not pcall(item.mesh.setTexture, item.mesh,
        item.texture) then
      return false, "setTexture-fallo-en-lote"
    end
  end
  local okPack, packOk, packErr = pcall(pack,
    item.modelos, buffer.ptr, n)
  if not okPack or packOk ~= true then
    return false, "empaquetado-fallo: "
      .. tostring(okPack and packErr or packOk)
  end
  if not pcall(buffer.mesh.setVertices, buffer.mesh,
        buffer.data, 1, n)
      and not pcall(buffer.mesh.setVertices, buffer.mesh,
        buffer.data) then
    return false, "setVertices-instancias-fallo"
  end
  for i = 1, 3 do
    local name = FORMAT[i][1]
    if not pcall(item.mesh.attachAttribute, item.mesh, name,
        buffer.mesh, "perinstance", name) then
      for j = 1, 3 do
        pcall(item.mesh.detachAttribute, item.mesh,
          FORMAT[j][1])
      end
      return false, "attachAttribute-fallo"
    end
  end
  if item.first ~= nil then
    pcall(item.mesh.setDrawRange, item.mesh,
      item.first, item.count)
  end
  local ok = pcall(g.drawInstanced, item.mesh, n)
  if item.first ~= nil then
    pcall(item.mesh.setDrawRange, item.mesh)
  end
  for i = 1, 3 do
    pcall(item.mesh.detachAttribute, item.mesh, FORMAT[i][1])
  end
  if not ok then return false, "drawInstanced-fallo" end
  return true
end

--- true, { draws, vertices, cambiosShader } | false, motivo.
function Shadows.submit(g, lote)
  local items, shaders = lote.items, lote.shaders or {}
  if type(items) ~= "table" or #items < 1 then
    return false, "lote-vacio"
  end
  if type(lote.lightVP) ~= "table" or #lote.lightVP < 16 then
    return false, "lightVP-invalida"
  end
  local vertices = 0
  Validate.clearSeen()
  for i, item in ipairs(items) do
    if type(item) ~= "table" or not isMesh(item.mesh) then
      return false, "item-" .. i .. "-sin-malla"
    end
    if Validate.releasedOnce(item.mesh, released) then
      return false, "malla-liberada-en-lote"
    end
    if item.tipo ~= nil and item.tipo ~= "instanciado"
        and item.tipo ~= "simple" and item.tipo ~= "rango" then
      return false, "tipo-no-soportado-en-sombras:"
        .. tostring(item.tipo)
    end
    if not item.opaque and item.texture ~= nil
        and ((type(item.texture) ~= "userdata"
          and type(item.texture) ~= "table")
          or Validate.releasedOnce(item.texture, released)) then
      return false, "textura-invalida-en-lote"
    end
    if not isShader(variantFor(shaders, item)) then
      return false, "variante-shader-ausente"
    end
    if item.first ~= nil or item.count ~= nil then
      if not entero(item.first) or not entero(item.count) then
        return false, "rango-invalido-en-lote"
      end
      if type(item.mesh.setDrawRange) ~= "function" then
        return false, "rango-no-soportado-en-lote"
      end
    end
    if item.tipo == "instanciado" then
      local n = math.floor(tonumber(item.n) or 0)
      if n < 1 or type(item.modelos) ~= "table"
          or #item.modelos < n then
        return false, "instancias-invalidas-en-lote"
      end
      if not item.mesh.attachAttribute then
        return false, "malla-sin-atributos-instancia"
      end
    elseif item.model ~= nil
        and (type(item.model) ~= "table"
          or #item.model < 16) then
      return false, "modelo-invalido-en-lote"
    end
    vertices = vertices + (tonumber(item.vertices) or 0)
  end
  Validate.clearSeen()
  local current, cambios, drawn = nil, 0, 0
  local lightSent, lastModel = {}, nil
  for _, item in ipairs(items) do
    local sh = variantFor(shaders, item)
    if sh ~= current then
      if not pcall(g.setShader, sh) then
        return false, "setShader-fallo-en-lote",
          { drawn = drawn }
      end
      current, cambios, lastModel = sh, cambios + 1, nil
      if not lightSent[sh] then
        local ok, err = pcall(sh.send, sh, "lightVP",
          "row", lote.lightVP)
        if not ok then
          return false, "lightVP-fallo: " .. tostring(err),
          { drawn = drawn }
        end
        lightSent[sh] = true
      end
    end
    if item.tipo == "instanciado" then
      -- prevTex puede ser nil: touched distingue restaurar a
      -- nil de no haber tocado la textura (cache del mod).
      local prevTex, touched, yaEra = nil, false, false
      if not item.opaque and item.texture
          and item.mesh.getTexture then
        local ok, cur = pcall(item.mesh.getTexture,
          item.mesh)
        if ok and cur ~= item.texture then
          prevTex, touched = cur, true
        elseif ok then
          yaEra = true
        end
      end
      local ok, err = drawInstanced(g, item, yaEra)
      if touched then
        pcall(item.mesh.setTexture, item.mesh, prevTex)
      end
      if not ok then return false, err, { drawn = drawn } end
    else
      local prevTex, touched, yaEra = nil, false, false
      if not item.opaque and item.texture then
        if item.mesh.getTexture then
          local ok, cur = pcall(item.mesh.getTexture,
            item.mesh)
          if ok and cur ~= item.texture then
            prevTex, touched = cur, true
          elseif ok then
            yaEra = true -- ya enlazada: no re-enlazar
          end
        end
        if not yaEra and not pcall(item.mesh.setTexture,
            item.mesh, item.texture) then
          return false, "setTexture-fallo-en-lote",
          { drawn = drawn }
        end
      end
      local model = item.model or IDENTITY
      local same = lastModel ~= nil
      if same then
        for j = 1, 16 do
          if model[j] ~= lastModel[j] then
            same = false
            break
          end
        end
      end
      if not same then
        local ok, err = pcall(sh.send, sh, "model",
          "row", model)
        if not ok then
          return false, "modelo-fallo: " .. tostring(err),
          { drawn = drawn }
        end
        lastModel = model
      end
      if item.first ~= nil then
        pcall(item.mesh.setDrawRange, item.mesh,
          item.first, item.count)
      end
      local ok = pcall(g.draw, item.mesh)
      if item.first ~= nil then
        pcall(item.mesh.setDrawRange, item.mesh)
      end
      if touched then
        pcall(item.mesh.setTexture, item.mesh, prevTex)
      end
      if not ok then
        return false, "draw-fallo-en-lote", { drawn = drawn }
      end
    end
    drawn = drawn + 1
  end
  return true, { draws = #items, vertices = vertices,
    cambiosShader = cambios }
end

function Shadows._setDepsForTest(d)
  deps = d
  instanceBuffer = nil
  packCache, packCacheMotivo = nil, nil
  Validate.clearSeen()
end

return Shadows
