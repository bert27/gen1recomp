-- Lotes de dibujo del motor para mods con permiso "mesh": el mod
-- registra mallas/texturas/shader y draws; por fotograma UNA llamada
-- execute y el motor envia en bloque (love.graphics; LÖVE no expone
-- GL crudo). Compactacion en DrawBatchCompact (Rust/Lua, misma
-- semantica), registro en DrawBatchRegistry, contrato en
-- docs/draw-batch.md. Errores: validacion antes del primer draw
-- (nil,err = nada dibujado); fallo a mitad drawn>0,err,stats y NO
-- redibujar. POKEPORT_NO_DRAW_BATCH=1 apaga.
local Compact = require("src.mods.DrawBatchCompact")
local Registry = require("src.mods.DrawBatchRegistry")
local Uniforms = require("src.mods.DrawBatchUniforms")

local DrawBatch = {}
local deps = nil -- costura de tests: { graphics=, data=, env= }
local totals = { executes = 0, draws = 0, coalesced = 0,
  binds = 0, modelSends = 0, fallbacks = 0, lastError = nil,
  lastVia = nil, lastReason = nil }
-- Ultima textura/rango por malla (debil); tocar fuera del lote exige
-- drawBatchInvalidateTextures().
local boundTex = setmetatable({}, { __mode = "k" })
local boundFirst = setmetatable({}, { __mode = "k" })
local boundCount = setmetatable({}, { __mode = "k" })

local function graphics()
  if deps and deps.graphics then return deps.graphics end
  return love and love.graphics or nil
end

local function disabled()
  local env = deps and deps.env
  if env then return env.POKEPORT_NO_DRAW_BATCH == "1" end
  return os and os.getenv
    and os.getenv("POKEPORT_NO_DRAW_BATCH") == "1"
end

local function fail(err)
  totals.fallbacks = totals.fallbacks + 1
  totals.lastError = err
  return nil, err
end

--- Sonda sin efectos: ok, via ("nativo"|"lua"), motivo.
function DrawBatch.available()
  if disabled() then
    return false, nil, "apagado por POKEPORT_NO_DRAW_BATCH=1"
  end
  if not graphics() then
    return false, nil, "sin love.graphics (hilo sin GPU)"
  end
  local via, reason = Compact.path()
  return true, via, reason
end

local function isObject(v, methods)
  if type(v) ~= "userdata" and type(v) ~= "table" then
    return false
  end
  for _, m in ipairs(methods) do
    if type(v[m]) ~= "function" then return false end
  end
  return true
end

local function released(v)
  if v and type(v.isReleased) == "function" then
    local ok, rel = pcall(v.isReleased, v)
    return ok and rel == true
  end
  return false
end


--- Registra un lote (ver DrawBatchRegistry). id | nil, err.
function DrawBatch.register(modId, spec)
  local id, err = Registry.register(modId, spec)
  if not id then return fail(err) end
  return id
end

function DrawBatch.update(modId, batchId, entries)
  local ok, err = Registry.update(modId, batchId, entries)
  if not ok then return fail(err) end
  return true
end

function DrawBatch.release(modId, batchId)
  return Registry.release(modId, batchId)
end

function DrawBatch.invalidateTextures()
  boundTex = setmetatable({}, { __mode = "k" })
  boundFirst = setmetatable({}, { __mode = "k" })
  boundCount = setmetatable({}, { __mode = "k" })
  return true
end

--- Ejecuta el lote. opts {visible,uniforms,textureOverride,modelUniform}.
--- drawn,stats | nil,err (nada) | drawn,err,stats (mitad: no redibujar).
function DrawBatch.execute(modId, batchId, opts)
  local g = graphics()
  if disabled() then
    return fail("apagado por POKEPORT_NO_DRAW_BATCH=1")
  end
  if not g then return fail("sin love.graphics") end
  local b = Registry.get(modId, batchId)
  if not b then return fail("lote desconocido") end
  opts = opts or {}
  local visible = opts.visible
  if type(visible) == "userdata" and visible.getString then
    local ok, str = pcall(visible.getString, visible)
    visible = ok and str or nil
    if not visible then
      return fail("visibilidad ByteData ilegible")
    end
  end
  if visible ~= nil then
    local len = type(visible) == "string" and #visible
      or type(visible) == "table" and #visible or -1
    if len ~= b.n then
      return fail("visibilidad: " .. len
        .. " bytes para " .. b.n .. " entradas")
    end
  end
  local overrideTexId = nil
  if opts.textureOverride ~= nil then
    if not isObject(opts.textureOverride, { "getWidth" }) then
      return fail("textureOverride invalida")
    end
    -- Id fuera del registro: b.textures crece solo aqui, una
    -- vez por textura distinta (identidad).
    for id, tex in ipairs(b.textures) do
      if tex == opts.textureOverride then
        overrideTexId = id
        break
      end
    end
    if not overrideTexId then
      b.textures[#b.textures + 1] = opts.textureOverride
      overrideTexId = #b.textures
    end
  end
  local nDraws, stats = Compact.run(b, visible, overrideTexId)
  if not nDraws then return fail(tostring(stats)) end
  local s = Compact.scratch
  -- Prevalidacion completa: nada dibujado si algo esta liberado.
  if released(b.shader) then return fail("shader liberado") end
  for d = 1, nDraws do
    local i = s.entry[d]
    if released(b.meshes[b.meshId[i]]) then
      return fail("entrada " .. i .. ": malla liberada")
    end
    if s.texId[d] ~= 0 and released(b.textures[s.texId[d]]) then
      return fail("entrada " .. i .. ": textura liberada")
    end
  end
  local prevShader = nil
  if b.shader and g.setShader then
    local cur = nil
    if g.getShader then
      local ok, got = pcall(g.getShader)
      cur = ok and got or nil
    end
    prevShader = cur
    if cur ~= b.shader
        and not pcall(g.setShader, b.shader) then
      return fail("setShader fallo en lote")
    end
  end
  local drawn, binds, modelSends = 0, 0, 0
  local okU, errU = Uniforms.send(b.shader, opts.uniforms)
  local midErr = nil
  if not okU then midErr = errU end
  local modelName = opts.modelUniform or "model"
  for d = 1, nDraws do
    if midErr then break end
    local i = s.entry[d]
    local mesh = b.meshes[b.meshId[i]]
    if s.texId[d] ~= 0 then
      local tex = b.textures[s.texId[d]]
      if boundTex[mesh] ~= tex then
        if not pcall(mesh.setTexture, mesh, tex) then
          midErr = "entrada " .. i .. ": setTexture fallo"
          break
        end
        boundTex[mesh] = tex
        binds = binds + 1
      end
    end
    if b.hasModel
        and s.flags[d] % 2 == Compact.FLAG_SEND_MODEL then
      local ok, err = pcall(b.shader.send, b.shader,
        modelName, "row", b.models[s.modelId[d]])
      if not ok then
        midErr = "modelo entrada " .. i .. ": "
          .. tostring(err)
        break
      end
      modelSends = modelSends + 1
      Uniforms.forget(b.shader, modelName)
    end
    if boundFirst[mesh] ~= s.first[d]
        or boundCount[mesh] ~= s.count[d] then
      local okRango -- sin pcall lanzaba a mitad sin restaurar
      if s.count[d] > 0 then
        okRango = pcall(mesh.setDrawRange, mesh,
          s.first[d], s.count[d])
      else
        okRango = pcall(mesh.setDrawRange, mesh)
      end
      if not okRango then
        midErr = "entrada " .. i .. ": setDrawRange fallo"
        boundFirst[mesh], boundCount[mesh] = nil, nil
        break
      end
      boundFirst[mesh], boundCount[mesh] =
        s.first[d], s.count[d]
    end
    local ok
    if s.instances[d] > 0 then
      ok = pcall(g.drawInstanced, mesh, s.instances[d])
    else
      ok = pcall(g.draw, mesh)
    end
    if not ok then
      midErr = "entrada " .. i .. ": draw fallo"
      break
    end
    drawn = drawn + 1
  end
  if b.shader and g.setShader and prevShader ~= b.shader then
    pcall(g.setShader, prevShader)
  end
  totals.executes = totals.executes + 1
  totals.draws = totals.draws + drawn
  totals.coalesced = totals.coalesced + stats.coalesced
  totals.binds = totals.binds + binds
  totals.modelSends = totals.modelSends + modelSends
  totals.lastVia, totals.lastReason = stats.via, stats.motivo
  stats.drawn, stats.binds, stats.modelSends =
    drawn, binds, modelSends
  stats.name, stats.generation = b.name, b.generation
  if midErr then
    totals.lastError = midErr
    if drawn == 0 then return fail(midErr) end
    return drawn, midErr, stats
  end
  return drawn, stats
end

function DrawBatch.stats()
  local nBatches, nEntries = Registry.counts()
  return { batches = nBatches, entries = nEntries,
    executes = totals.executes, draws = totals.draws,
    coalesced = totals.coalesced, binds = totals.binds,
    modelSends = totals.modelSends, fallbacks = totals.fallbacks,
    lastError = totals.lastError, lastVia = totals.lastVia,
    lastReason = totals.lastReason }
end

--- ritmo.log: ventana (deltas) + sesion; via= solo si ejecuto.
local _logPrev = nil
function DrawBatch.logLine()
  local st = DrawBatch.stats()
  local prev = _logPrev or { executes = 0, draws = 0, coalesced = 0,
    binds = 0, modelSends = 0, fallbacks = 0 }
  _logPrev = { executes = st.executes, draws = st.draws,
    coalesced = st.coalesced, binds = st.binds,
    modelSends = st.modelSends, fallbacks = st.fallbacks }
  local ejecVentana = st.executes - prev.executes
  return string.format("[lotes-dibujo] via=%s lotes=%d entradas=%d"
    .. " ejecucionesVentana=%d drawsVentana=%d fusionadosVentana=%d"
    .. " bindsVentana=%d modelosVentana=%d fallbacksVentana=%d"
    .. " ejecucionesSesion=%d drawsSesion=%d%s%s",
    ejecVentana > 0 and (st.lastVia or "sin-via")
      or "sin-ejecutar-en-ventana", st.batches, st.entries,
    ejecVentana, st.draws - prev.draws, st.coalesced - prev.coalesced,
    st.binds - prev.binds, st.modelSends - prev.modelSends,
    st.fallbacks - prev.fallbacks, st.executes, st.draws,
    st.lastReason and (" motivo=" .. st.lastReason) or "",
    st.lastError and (" ultimoError=" .. st.lastError) or "")
end

--- Arranque: sonda ffi/simbolo antes de los mods (sandbox).
function DrawBatch.install()
  local ok, via, reason = DrawBatch.available()
  return ok, via, reason
end

function DrawBatch._setDepsForTest(d)
  deps = d
  Registry._setDepsForTest(d)
  totals = { executes = 0, draws = 0, coalesced = 0,
    binds = 0, modelSends = 0, fallbacks = 0,
    lastError = nil, lastVia = nil, lastReason = nil }
  _logPrev = nil
  DrawBatch.invalidateTextures()
  Uniforms._resetForTest()
end

return DrawBatch
