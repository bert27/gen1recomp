-- Lotes de dibujo para mods "mesh": UNA llamada execute por
-- fotograma y el motor envia en bloque (love.graphics).
-- Compactacion/registro/ventana en DrawBatchCompact/Registry/
-- WindowStats, contrato en docs/draw-batch.md. Validacion antes
-- del primer draw; fallo a mitad drawn>0 y NO redibujar.
local Compact = require("src.mods.DrawBatchCompact")
local Validate = require("src.mods.DrawBatchValidate")
local Registry = require("src.mods.DrawBatchRegistry")
local Uniforms = require("src.mods.DrawBatchUniforms")
local WindowStats = require("src.mods.DrawBatchWindowStats")

local DrawBatch = {}
local deps = nil -- costura de tests: { graphics=, data=, env=, clock= }
local totals = WindowStats.nuevo()
-- Ultima textura/rango por malla (debil); fuera del lote exige
-- drawBatchInvalidateTextures().
local boundTex = setmetatable({}, { __mode = "k" })
local boundFirst, boundCount = setmetatable({}, { __mode = "k" }),
  setmetatable({}, { __mode = "k" })
local seenMesh, seenTex, executeSeq = {}, {}, 0
local function graphics()
  if deps and deps.graphics then return deps.graphics end
  return love and love.graphics or nil
end
local function disabled() return Validate.disabled(deps) end
local function fail(err)
  totals.fallbacks = totals.fallbacks + 1
  totals.errores = totals.errores + 1
  totals.lastError = err
  return nil, err
end
--- Sonda sin efectos: ok, via ("nativo"|"lua"), motivo.
function DrawBatch.available()
  if disabled() then
    return false, nil, "apagado por POKEPORT_NO_DRAW_BATCH=1" end
  if not graphics() then
    return false, nil, "sin love.graphics (hilo sin GPU)" end
  local via, reason = Compact.path()
  return true, via, reason
end
local function isObject(v, methods)
  if type(v) ~= "userdata" and type(v) ~= "table" then return false end
  for _, m in ipairs(methods) do
    if type(v[m]) ~= "function" then return false end
  end
  return true
end
-- isReleased que lanza NO es "no liberado": es objeto roto y se
-- nombra con causa en la prevalidacion (nada dibujado aun).
local function released(v)
  if v and type(v.isReleased) == "function" then
    local ok, rel = pcall(v.isReleased, v)
    if not ok then return true, WindowStats.anotaPcall(totals, rel) end
    return rel == true, nil
  end
  return false, nil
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
  boundTex, boundFirst, boundCount = setmetatable({}, { __mode = "k" }),
    setmetatable({}, { __mode = "k" }), setmetatable({}, { __mode = "k" })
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
  local t0 = WindowStats.relojMs(deps)
  local nDraws, stats = Compact.run(b, visible, overrideTexId)
  if not nDraws then return fail(tostring(stats)) end
  local s = Compact.scratch
  -- Prevalidacion completa: nada dibujado si algo esta liberado.
  local relShader, errShader = released(b.shader)
  if relShader then
    return fail("shader liberado"
      .. (errShader and (": isReleased fallo: " .. errShader) or ""))
  end
  -- isReleased una vez por malla/textura distinta (sellos por
  -- execute): la misma malla en N rangos pagaba N pcall/fotograma.
  executeSeq = executeSeq + 1
  for d = 1, nDraws do
    local i = s.entry[d]
    local meshId = b.meshId[i]
    if seenMesh[meshId] ~= executeSeq then
      seenMesh[meshId] = executeSeq
      local relMesh, errMesh = released(b.meshes[meshId])
      if relMesh then
        return fail("entrada " .. i .. ": malla liberada"
          .. (errMesh and (": isReleased fallo: " .. errMesh) or ""))
      end
    end
    if s.texId[d] ~= 0 and seenTex[s.texId[d]] ~= executeSeq then
      seenTex[s.texId[d]] = executeSeq
      local relTex, errTex = released(b.textures[s.texId[d]])
      if relTex then
        return fail("entrada " .. i .. ": textura liberada"
          .. (errTex and (": isReleased fallo: " .. errTex) or ""))
      end
    end
  end
  local prevShader = nil
  if b.shader and g.setShader then
    local cur = nil
    if g.getShader then
      local ok, got = pcall(g.getShader)
      if not ok then WindowStats.anotaPcall(totals, got) end
      cur = ok and got or nil
    end
    prevShader = cur
    if cur ~= b.shader then
      local okSet, errSet = pcall(g.setShader, b.shader)
      if not okSet then
        return fail("setShader fallo en lote: " .. WindowStats.anotaPcall(totals, errSet))
      end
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
        local okTex, errTex = pcall(mesh.setTexture, mesh, tex)
        if not okTex then
          midErr = "entrada " .. i .. ": setTexture fallo: "
            .. WindowStats.anotaPcall(totals, errTex)
          break
        end
        boundTex[mesh] = tex
        binds = binds + 1
      end
    end
    if b.hasModel and (modelSends == 0
        or s.flags[d] % 2 == Compact.FLAG_SEND_MODEL) then
      local ok, err = pcall(b.shader.send, b.shader,
        modelName, "row", b.models[s.modelId[d]])
      if not ok then
        midErr = "modelo entrada " .. i .. ": " .. WindowStats.anotaPcall(totals, err)
        break
      end
      modelSends = modelSends + 1
      Uniforms.forget(b.shader, modelName)
    end
    if boundFirst[mesh] ~= s.first[d]
        or boundCount[mesh] ~= s.count[d] then
      local okRango, errRango -- sin pcall lanzaba a mitad
      if s.count[d] > 0 then
        okRango, errRango = pcall(mesh.setDrawRange, mesh,
          s.first[d], s.count[d])
      else
        okRango, errRango = pcall(mesh.setDrawRange, mesh)
      end
      if not okRango then
        midErr = "entrada " .. i .. ": setDrawRange fallo: "
          .. WindowStats.anotaPcall(totals, errRango)
        boundFirst[mesh], boundCount[mesh] = nil, nil
        break
      end
      boundFirst[mesh], boundCount[mesh] =
        s.first[d], s.count[d]
    end
    local ok, errDraw
    if s.instances[d] > 0 then
      ok, errDraw = pcall(g.drawInstanced, mesh, s.instances[d])
    else
      ok, errDraw = pcall(g.draw, mesh)
    end
    if not ok then
      midErr = "entrada " .. i .. ": draw fallo: "
        .. WindowStats.anotaPcall(totals, errDraw)
      break
    end
    drawn = drawn + 1
  end
  if b.shader and g.setShader and prevShader ~= b.shader then
    local okRes, errRes = pcall(g.setShader, prevShader)
    if not okRes then WindowStats.anotaPcall(totals, errRes) end -- contado en ventana
  end
  local msEjec = math.max(0, WindowStats.relojMs(deps) - t0)
  stats.msEjecucion = msEjec
  -- Via/ms con el mismo denominador que executes (prevalidacion
  -- fallida no es ejecucion de ninguna via).
  if stats.via == "nativo" then
    totals.ejecNativo = totals.ejecNativo + 1
    totals.msNativo = totals.msNativo + msEjec
  else
    totals.ejecLua = totals.ejecLua + 1
    totals.msLua = totals.msLua + msEjec
  end
  if stats.falloNativo then totals.fallosNativos = totals.fallosNativos + 1 end
  if stats.sinPacked then totals.sinPacked = totals.sinPacked + 1 end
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
    totals.errores = totals.errores + 1
    return drawn, midErr, stats
  end
  return drawn, stats
end
function DrawBatch.stats()
  local nBatches, nEntries = Registry.counts()
  return WindowStats.snapshot(totals, nBatches, nEntries)
end
function DrawBatch.logLine()
  local nBatches, nEntries = Registry.counts()
  return WindowStats.logLine(totals, nBatches, nEntries)
end

--- Arranque: sonda ffi/simbolo antes de los mods (sandbox).
function DrawBatch.install()
  local ok, via, reason = DrawBatch.available()
  return ok, via, reason
end

function DrawBatch._setDepsForTest(d)
  deps = d
  Validate._resetForTest()
  Registry._setDepsForTest(d)
  Compact._setDepsForTest(d and d.compact or nil)
  totals = WindowStats.nuevo() -- sonda compact tambien se resetea
  WindowStats.resetLog()
  DrawBatch.invalidateTextures()
  Uniforms._resetForTest()
end

return DrawBatch
