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
local Validate = require("src.mods.DrawBatchValidate")
local deps = nil -- costura de tests: { graphics = }
local scratchUniforme, scratchEstado, scratchTextura = {}, {}, {}

local function graphics()
  if deps and deps.graphics then return deps.graphics end
  return love and love.graphics or nil
end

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

local function applyTexture(item)
  local tex = item.texture
  if item.filtro and not tex.setFilter then return false end
  if item.filtro and tex.setFilter then
    local igual = false
    if tex.getFilter then
      local ok, fmin, fmag, fanis = pcall(tex.getFilter, tex)
      igual = ok and fmin == item.filtro and fmag == item.filtro
        and fanis == (item.aniso or 1)
    end
    if not igual and not pcall(tex.setFilter, tex,
        item.filtro, item.filtro, item.aniso) then
      return false
    end
  end
  if (item.wrapS or item.wrapT) and not tex.setWrap then
    return false
  end
  if (item.wrapS or item.wrapT) and tex.setWrap then
    local igual = false
    if tex.getWrap then
      local ok, ws, wt = pcall(tex.getWrap, tex)
      igual = ok and ws == item.wrapS and wt == item.wrapT
    end
    if not igual and not pcall(tex.setWrap, tex,
        item.wrapS, item.wrapT) then
      return false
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
  Validate.clearSeen()
  local motivo, draws = validate(lote)
  Validate.clearSeen()
  if motivo then
    return false, motivo, { drawn = 0, aplicados = 0 }
  end
  local sh = lote.shader
  local drawn, omitidos, vertices, evitados = 0, 0, 0, 0
  -- Dedup dentro del segmento (sin Lua del mod entre items:
  -- nada puede cambiar el valor entre dos items iguales):
  -- uniforme con mismo nombre+valor/fila, estado identico y
  -- textura ya aplicada a la misma malla no se reenvian.
  -- No cruza segmentos: una barrera del mod (huesos,
  -- combinador, envoltura) puede tocar ese estado.
  -- Scratch reutilizado entre segmentos (antes 3 tablas +
  -- una por textura/estado en cada submit, ~31 segmentos/f).
  for k in pairs(scratchUniforme) do scratchUniforme[k] = nil end
  for k in pairs(scratchEstado) do scratchEstado[k] = nil end
  for k in pairs(scratchTextura) do scratchTextura[k] = nil end
  local ultimoUniforme, ultimoEstado, ultimaTextura =
    scratchUniforme, scratchEstado, scratchTextura
  for i, item in ipairs(lote.items) do
    local ok, errItem = true, nil
    if item.tipo == "uniforme" then
      if item._omitir then
        omitidos = omitidos + 1
      elseif ultimoUniforme[item.nombre] ~= nil
          and ultimoUniforme[item.nombre]
            == (item.fila ~= nil and item.fila or item.valor) then
        evitados = evitados + 1
      elseif item.fila ~= nil then
        ok, errItem = pcall(sh.send, sh, item.nombre, "row", item.fila)
        if ok then ultimoUniforme[item.nombre] = item.fila end
      else
        ok, errItem = pcall(sh.send, sh, item.nombre, item.valor)
        if ok then ultimoUniforme[item.nombre] = item.valor end
      end
    elseif item.tipo == "textura" then
      local previa = ultimaTextura[item.mesh]
      if previa and previa.texture == item.texture
          and previa.filtro == item.filtro
          and previa.aniso == item.aniso
          and previa.wrapS == item.wrapS
          and previa.wrapT == item.wrapT then
        evitados = evitados + 1
      else
        ok = applyTexture(item)
        if not ok then errItem = "textura-no-aplicada" end
        if ok then
          local e = ultimaTextura[item.mesh] or {}
          e.texture, e.filtro, e.aniso = item.texture, item.filtro, item.aniso
          e.wrapS, e.wrapT = item.wrapS, item.wrapT
          ultimaTextura[item.mesh] = e
        end
      end
    elseif item.tipo == "estado" then
      local previo = ultimoEstado[item.nombre]
      if previo and previo.a == item.a
          and previo.b == item.b then
        evitados = evitados + 1
      else
        local okCall, resState = pcall(applyState, g, item)
        ok = okCall and resState == true
        if ok then
          local e = ultimoEstado[item.nombre] or {}
          e.a, e.b = item.a, item.b
          ultimoEstado[item.nombre] = e
        end
      end
    elseif item.tipo == "dibujo" then
      local mesh = item.mesh
      local conRango = item.first ~= nil or item.count ~= nil
      if conRango and not pcall(mesh.setDrawRange, mesh,
          item.first or 1, item.count) then
        return false, "item-" .. i .. "-setDrawRange-fallo",
          { drawn = drawn, aplicados = i - 1,
            omitidos = omitidos, evitados = evitados }
      end
      local n = item.instancias or lote.instancias
      if n then
        ok, errItem = pcall(g.drawInstanced, mesh, n)
      else
        ok, errItem = pcall(g.draw, mesh)
      end
      if conRango and not pcall(mesh.setDrawRange, mesh) then
        ok = false
      end
      if ok then
        drawn = drawn + 1
        vertices = vertices + (tonumber(item.vertices) or 0)
      end
    end
    if not ok then
      -- Motivo con el error real, no solo el generico.
      return false, "item-" .. i .. "-fallo-en-lote: "
        .. tostring(errItem or "sin-detalle"),
        { drawn = drawn, aplicados = i - 1,
          omitidos = omitidos, evitados = evitados }
    end
  end
  return true, { draws = draws, items = #lote.items,
    omitidos = omitidos, evitados = evitados,
    vertices = vertices }
end

function Characters._setDepsForTest(d)
  deps = d
end

return Characters
