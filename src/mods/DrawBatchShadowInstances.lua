-- Instancias de sombras estaticas: empaquetado de matrices
-- ModeloFila0..2 en buffer reutilizable del motor
-- (tm_pack_instance_matrices) y dibujo instanciado con
-- atributos soltados al salir. Extraido de
-- DrawBatchSubmitShadows (limite 300 lineas del contrato).
local Instances = {}
local deps = nil -- costura de tests: { pack= }
local instanceBuffer = nil -- { mesh=, data=, ptr=, capacidad= }
local FORMAT = {
  { "ModeloFila0", "float", 4 },
  { "ModeloFila1", "float", 4 },
  { "ModeloFila2", "float", 4 },
}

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

function Instances.draw(g, item, yaEra)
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

function Instances.setDepsForTest(d)
  deps = d
  instanceBuffer = nil
  packCache, packCacheMotivo = nil, nil
end

return Instances
