-- Envio inmediato del pase de personajes: submitDrawBatch.
-- ============================================================================
-- Segunda fase del renderer por lotes. Terreno/arboles/sombras
-- estaticas ya van en una llamada por pase; los personajes
-- Stadium/sprite no son una lista de mallas con el estado ya
-- puesto: entre draw y draw viajan uniformes, textura y estado
-- (cull/profundidad/blend) en un orden exacto del que depende
-- la profundidad. Este pase ejecuta esa secuencia ordenada en
-- bloque desde el motor, sin volver al mod por item:
--
--   lote = { version = 1, pase = "personajes", shader = sh,
--     instancias = nil|N,  -- N: todo dibujo va instanciado
--     items = {
--       { tipo = "uniforme", nombre = "x", valor = v },
--       { tipo = "uniforme", nombre = "model", fila = mat16 },
--       { tipo = "textura", mesh =, texture =,
--         filtro =, aniso =, wrapS =, wrapT = },
--       { tipo = "estado", nombre = "cull"|"profundidad"|"blend",
--         a =, b = },
--       { tipo = "dibujo", mesh =, first =, count =,
--         instancias = nil|N, vertices = },
--     } }
--
-- Lo que NO entra aqui (barreras del mod, ejecutadas por el en
-- su sitio exacto entre segmentos): huesos/pose, combinador
-- N64, especie/billboard y envoltura de textura, porque son
-- logica del mod con caches propias; enviarlos desde el motor
-- desincronizaria esas caches. El mod traduce su grabacion una
-- vez a segmentos nativos + barreras y los reproduce en orden.
--
-- Semantica: validacion completa antes del primer item;
-- false+motivo sin haber tocado nada si algo no entra (el mod
-- repite por su Lua exacto). Uniforme que el shader no tiene
-- se omite y se cuenta, como hace el sendUniform del mod: no
-- es un rechazo. Si un item falla a mitad, false+motivo y
-- { drawn =, aplicados = } con lo ya aplicado: con drawn=0 el
-- mod puede repetir la secuencia entera por Lua (reenviar
-- uniformes/estado es idempotente); con drawn>0 no debe
-- repetir el segmento. La textura NO se restaura (a diferencia
-- de terreno): el mod anota en su cache las texturas de los
-- items aplicados, igual que hacia su bindMeshTexture.
-- No es GL/Metal crudo: dibuja love.graphics en el hilo
-- principal, como el resto de lotes (docs/draw-batch.md).
-- ============================================================================

local Characters = {}
local deps = nil -- costura de tests: { graphics = }

local function graphics()
  if deps and deps.graphics then return deps.graphics end
  return love and love.graphics or nil
end

local function released(v)
  if v and type(v.isReleased) == "function" then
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

-- Valida todo y marca uniformes omitidos (sin tocar estado).
local function validate(lote)
  local items = lote.items
  if type(items) ~= "table" or #items < 1 then
    return "lote-vacio"
  end
  if lote.instancias ~= nil
      and (type(lote.instancias) ~= "number"
        or lote.instancias < 1) then
    return "instancias-invalidas"
  end
  local sh = lote.shader
  local draws = 0
  for i, item in ipairs(items) do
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
        local ok, tiene = pcall(sh.hasUniform, sh, item.nombre)
        if ok and not tiene then item._omitir = true end
      end
    elseif item.tipo == "textura" then
      if not isMesh(item.mesh) then
        return "item-" .. i .. "-sin-malla"
      end
      if released(item.mesh) then
        return "malla-liberada-en-lote"
      end
      if item.texture == nil or released(item.texture) then
        return "textura-liberada-en-lote"
      end
    elseif item.tipo == "estado" then
      if not ESTADOS[item.nombre] then
        return "estado-no-soportado"
      end
    elseif item.tipo == "dibujo" then
      if not isMesh(item.mesh) then
        return "item-" .. i .. "-sin-malla"
      end
      if released(item.mesh) then
        return "malla-liberada-en-lote"
      end
      if item.first ~= nil
          and (type(item.first) ~= "number" or item.first < 1) then
        return "rango-invalido-en-lote"
      end
      if item.count ~= nil
          and (type(item.count) ~= "number" or item.count < 1) then
        return "rango-vacio-en-lote"
      end
      if item.instancias ~= nil
          and (type(item.instancias) ~= "number"
            or item.instancias < 1) then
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

local function applyTexture(item)
  local tex = item.texture
  if item.filtro and tex.setFilter then
    local igual = false
    if tex.getFilter then
      local ok, fmin, fmag, fanis = pcall(tex.getFilter, tex)
      igual = ok and fmin == item.filtro and fmag == item.filtro
        and fanis == (item.aniso or 1)
    end
    if not igual then
      -- [auditoria-vrequire] Resultado ignorado: filtro no
      -- aplicado y el draw contaba como nativo exacto.
      if not pcall(tex.setFilter, tex, item.filtro,
          item.filtro, item.aniso) then
        return false
      end
    end
  end
  if (item.wrapS or item.wrapT) and tex.setWrap then
    local igual = false
    if tex.getWrap then
      local ok, ws, wt = pcall(tex.getWrap, tex)
      igual = ok and ws == item.wrapS and wt == item.wrapT
    end
    if not igual then
      if not pcall(tex.setWrap, tex, item.wrapS,
          item.wrapT) then
        return false
      end
    end
  end
  local mesh = item.mesh
  if mesh.getTexture then
    local ok, cur = pcall(mesh.getTexture, mesh)
    if ok and cur == tex then return true end
  end
  return pcall(mesh.setTexture, mesh, tex)
end

local function applyState(g, item)
  -- [auditoria-vrequire] Sin la funcion de estado no es
  -- "aplicado": cull/profundidad/blend quedarian los del
  -- pase anterior contando el segmento como exacto.
  if item.nombre == "cull" then
    if not g.setMeshCullMode then return false end
    g.setMeshCullMode(item.a)
  elseif item.nombre == "profundidad" then
    if not g.setDepthMode then return false end
    g.setDepthMode(item.a, item.b)
  elseif item.nombre == "blend" then
    if not g.setBlendMode then return false end
    g.setBlendMode(item.a, item.b)
  end
  return true
end

--- Ejecuta el lote de personajes ya validado por el llamante
--- de la version. -> true, { draws, items, omitidos, vertices }
--- -> false, motivo, { drawn, aplicados } (aplicados = items
---    ya ejecutados antes del fallo; 0 si fue validacion).
function Characters.submit(g, lote)
  local motivo, draws = validate(lote)
  if motivo then
    return false, motivo, { drawn = 0, aplicados = 0 }
  end
  local sh = lote.shader
  local drawn, omitidos, vertices = 0, 0, 0
  for i, item in ipairs(lote.items) do
    local ok = true
    if item.tipo == "uniforme" then
      if item._omitir then
        omitidos = omitidos + 1
      elseif item.fila ~= nil then
        ok = pcall(sh.send, sh, item.nombre, "row", item.fila)
      else
        ok = pcall(sh.send, sh, item.nombre, item.valor)
      end
    elseif item.tipo == "textura" then
      ok = applyTexture(item)
    elseif item.tipo == "estado" then
      -- pcall ok no basta: applyState devuelve false si el
      -- estado no se pudo aplicar.
      local okCall, aplicado = pcall(applyState, g, item)
      ok = okCall and aplicado == true
    elseif item.tipo == "dibujo" then
      local mesh = item.mesh
      local conRango = item.first ~= nil or item.count ~= nil
      local okRango = true
      if conRango then
        okRango = pcall(mesh.setDrawRange, mesh,
          item.first or 1, item.count)
      end
      local n = item.instancias or lote.instancias
      if not okRango then
        ok = false
      elseif n then
        ok = pcall(g.drawInstanced, mesh, n)
      else
        ok = pcall(g.draw, mesh)
      end
      if conRango then pcall(mesh.setDrawRange, mesh) end
      if ok then
        drawn = drawn + 1
        vertices = vertices + (tonumber(item.vertices) or 0)
      end
    end
    if not ok then
      return false, "item-" .. i .. "-fallo-en-lote",
        { drawn = drawn, aplicados = i - 1, omitidos = omitidos }
    end
  end
  return true, { draws = draws, items = #lote.items,
    omitidos = omitidos, vertices = vertices }
end

function Characters._setDepsForTest(d)
  deps = d
end

return Characters
