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
local CharactersValidate = require("src.mods.DrawBatchCharactersValidate")
local validate = CharactersValidate.validate
local deps = nil -- costura de tests: { graphics = }
local scratchUniforme, scratchEstado = {}, {}
local _resOkScratch = { draws = 0, items = 0, omitidos = 0,
  evitados = 0, vertices = 0 }
local _resParcialScratch = { drawn = 0, aplicados = 0,
  omitidos = 0, evitados = 0 }
-- Clave debil: reutilizar la entrada no retiene mallas liberadas.
local scratchTextura = setmetatable({}, { __mode = "k" })
-- Generacion del segmento en curso: las entradas de estado/textura
-- del scratch se reutilizan entre segmentos (antes se limpiaban las
-- claves y cada segmento asignaba una tabla por malla/estado).
local scratchGen = 0

-- Igualdad de valor de uniforme: la grabacion copia cada vector en
-- su propia tabla, asi que la identidad nunca dedupaba vec2/vec4
-- repetidos dentro del segmento y se reenviaban igual.
local function valorUniformeIgual(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

local function graphics()
  if deps and deps.graphics then return deps.graphics end
  return love and love.graphics or nil
end

local function applyTexture(item)
  local tex = item.texture
  if item.filtro and not tex.setFilter then return false, "sin-setFilter" end
  if item.filtro and tex.setFilter then
    local aniso = math.max(1, tonumber(item.aniso) or 1)
    local igual = false
    if tex.getFilter then
      local ok, fmin, fmag, fanis = pcall(tex.getFilter, tex)
      igual = ok and fmin == item.filtro and fmag == item.filtro
        and fanis == aniso
    end
    if not igual then
      local okF, errF = pcall(tex.setFilter, tex,
        item.filtro, item.filtro, aniso)
      if not okF then return false, "setFilter:" .. tostring(errF) end
    end
  end
  if (item.wrapS or item.wrapT) and not tex.setWrap then
    return false, "sin-setWrap"
  end
  if (item.wrapS or item.wrapT) and tex.setWrap then
    local wsTarget, wtTarget = item.wrapS, item.wrapT
    local igual = false
    if tex.getWrap then
      local ok, ws, wt = pcall(tex.getWrap, tex)
      if ok then
        wsTarget = wsTarget or ws
        wtTarget = wtTarget or wt
        igual = (ws == wsTarget and wt == wtTarget)
      end
    end
    if not igual then
      local okW, errW = pcall(tex.setWrap, tex,
        wsTarget or "clamp", wtTarget or "clamp")
      if not okW then return false, "setWrap:" .. tostring(errW) end
    end
  end
  local mesh = item.mesh
  if mesh.getTexture then
    local ok, cur = pcall(mesh.getTexture, mesh)
    if ok and cur == tex then return true end
  end
  local okT, errT = pcall(mesh.setTexture, mesh, tex)
  if not okT then return false, "setTexture:" .. tostring(errT) end
  return true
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
  -- No cruza segmentos: una barrera del mod (huesos, especie,
  -- billboard o combinador con ruido) puede tocar ese estado.
  for k in pairs(scratchUniforme) do scratchUniforme[k] = nil end
  scratchGen = scratchGen + 1
  local gen = scratchGen
  local ultimoUniforme, ultimoEstado, ultimaTextura =
    scratchUniforme, scratchEstado, scratchTextura
  local items = lote.items
  local nItems = #items
  for i = 1, nItems do
    local item = items[i]
    local tipo = item.tipo
    local ok, errItem = true, nil
    if tipo == "uniforme" then
      local nombre = item.nombre
      if item._omitir then
        omitidos = omitidos + 1
      elseif ultimoUniforme[nombre] ~= nil
          and valorUniformeIgual(ultimoUniforme[nombre],
            item.fila ~= nil and item.fila or item.valor) then
        evitados = evitados + 1
      elseif item.fila ~= nil then
        ok, errItem = pcall(sh.send, sh, nombre, "row", item.fila)
        if ok then ultimoUniforme[nombre] = item.fila end
      else
        ok, errItem = pcall(sh.send, sh, nombre, item.valor)
        if ok then ultimoUniforme[nombre] = item.valor end
      end
    elseif tipo == "textura" then
      local mesh = item.mesh
      local previa = ultimaTextura[mesh]
      if previa and previa.gen == gen
          and previa.texture == item.texture
          and previa.filtro == item.filtro
          and previa.aniso == item.aniso
          and previa.wrapS == item.wrapS
          and previa.wrapT == item.wrapT then
        evitados = evitados + 1
      else
        local motivoTex
        ok, motivoTex = applyTexture(item)
        if not ok then errItem = motivoTex or "textura-no-aplicada" end
        if ok then
          local e = previa or {}
          e.gen = gen
          e.texture, e.filtro, e.aniso = item.texture, item.filtro, item.aniso
          e.wrapS, e.wrapT = item.wrapS, item.wrapT
          ultimaTextura[mesh] = e
        end
      end
    elseif tipo == "estado" then
      local nombre = item.nombre
      local previo = ultimoEstado[nombre]
      if previo and previo.gen == gen and previo.a == item.a
          and previo.b == item.b then
        evitados = evitados + 1
      else
        local okCall, resState = pcall(applyState, g, item)
        ok = okCall and resState == true
        if ok then
          local e = previo or {}
          e.gen = gen
          e.a, e.b = item.a, item.b
          ultimoEstado[nombre] = e
        end
      end
    elseif tipo == "dibujo" then
      local mesh = item.mesh
      local conRango = item.first ~= nil or item.count ~= nil
      if conRango and not pcall(mesh.setDrawRange, mesh,
          item.first or 1, item.count) then
        local p = _resParcialScratch
        p.drawn, p.aplicados, p.omitidos, p.evitados =
          drawn, i - 1, omitidos, evitados
        return false, "item-" .. i .. "-setDrawRange-fallo", p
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
      local p = _resParcialScratch
      p.drawn, p.aplicados, p.omitidos, p.evitados =
        drawn, i - 1, omitidos, evitados
      return false, "item-" .. i .. "-fallo-en-lote: "
        .. tostring(errItem or "sin-detalle"), p
    end
  end
  local r = _resOkScratch
  r.draws, r.items, r.omitidos, r.evitados, r.vertices =
    draws, nItems, omitidos, evitados, vertices
  return true, r
end

function Characters._setDepsForTest(d)
  deps = d
end

return Characters
