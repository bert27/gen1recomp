-- Compactacion de lotes de dibujo (src/mods/DrawBatch.lua).
-- Convierte entradas registradas + mascara de visibilidad en
-- la lista final de draws: descarta ocultas, agrupa por
-- textura/malla/modelo SOLO si el lote se
-- registro orderIndependent (sombras estaticas: el lienzo guarda
-- la profundidad minima y el orden no cambia el resultado, mismo
-- criterio que SombraPase.ordenCola del mod) y fusiona rangos
-- contiguos de la misma malla/textura/modelo en un solo draw.
-- Dos vias con la MISMA semantica, verificadas contra los mismos
-- vectores (tests/draw_batch_compact_vectors.py):
--   nativo: tm_draw_batch_compact en libterrarium_mesher (Rust),
--           sobre buffers empaquetados construidos al registrar.
--   lua:    este bucle, cuando la dylib es anterior al simbolo,
--           no hay FFI o el nativo devuelve error. El motivo viaja
--           en stats/log; nunca se vende como nativo si no lo es.
-- NO es GL crudo (docs/draw-batch.md): dibuja love.graphics
-- en el hilo principal; desaparece el Lua del mod por draw.
local Compact = {}
local Validate = require("src.mods.DrawBatchValidate")

Compact.MAX_ENTRIES = Validate.MAX_ENTRIES
Compact.validar = Validate.validar
-- Banderas del draw compactado (mismas que el struct Rust).
Compact.FLAG_SEND_MODEL = 1
Compact.FLAG_BIND_TEXTURE = 2

local deps = nil -- costura de tests: { native=fn|nil, ffi= }
local nativeState = nil -- nil sin probar, false sin simbolo, fn listo
local nativeReason = "sin probar"
local ultimaSonda = nil -- os.clock de la ultima sonda fallida
local fallosNativos = 0 -- nativo que fallo y cayo a Lua (sesion)
-- Sin simbolo no se latchea en silencio: se re-sondea cada 10 s
-- (la dylib puede llegar tarde, ver ensureLib) y el motivo lo
-- declara. Sin os.clock no hay re-sondeo y tambien se declara.
local RESONDEO_S = 10
local function ahora()
  if deps and deps.clock then return deps.clock() end
  return os and os.clock and os.clock() or nil
end
local function declararResondeo(motivo)
  motivo = tostring(motivo or "sin motivo")
  if ahora() then
    return motivo .. " re-sondeo=" .. RESONDEO_S .. "s"
  end
  return motivo .. " latcheado-en-sesion sin re-sondeo (sin reloj)"
end

local function nativeFn()
  if deps and deps.native ~= nil then
    return deps.native, deps.native and "nativo (inyectado)"
      or "sin nativo (inyectado) latcheado-en-sesion (test)"
  end
  if nativeState then return nativeState, nativeReason end
  if nativeState == false then
    local t = ahora()
    if not t or not ultimaSonda
        or (t - ultimaSonda) < RESONDEO_S then
      return nativeState, nativeReason
    end
  end
  ultimaSonda = ahora()
  local ok, NativeMesher = pcall(require, "src.mods.NativeMesher")
  if not ok or type(NativeMesher) ~= "table"
      or type(NativeMesher.drawBatchCompactProbe) ~= "function" then
    nativeState, nativeReason = false, declararResondeo(
      "fork sin NativeMesher.drawBatchCompactProbe"
      .. (ok and "" or (": " .. tostring(NativeMesher))))
    return nativeState, nativeReason
  end
  local okProbe, fn, reason =
    pcall(NativeMesher.drawBatchCompactProbe)
  if not okProbe then fn, reason = nil, fn end
  nativeState = fn or false
  nativeReason = fn and reason or declararResondeo(reason)
  return nativeState, nativeReason
end

--- Via que usaria compact() ahora: "nativo" o "lua", y el motivo
--- exacto si es lua. No dibuja ni registra nada.
function Compact.path()
  local fn, reason = nativeFn()
  if fn then return "nativo", nil end
  return "lua", reason
end

-- Scratch reutilizado entre ejecuciones: cero tablas por draw.
-- out[i] = { entry, first, count, instances, flags, texId,
-- modelId } en arrays paralelos; el llamante consume antes de la
-- siguiente compactacion (mismo hilo, sin reentrada).
local scratch = { entry = {}, first = {}, count = {},
  instances = {}, flags = {}, texId = {}, modelId = {} }
Compact.scratch = scratch

local function visibleAt(visible, i)
  if visible == nil then return true end
  if type(visible) == "string" then
    return visible:byte(i) ~= 0
  end
  return visible[i] and visible[i] ~= 0
end

-- Orden de ejecucion: registro tal cual, o agrupado estable por
-- (textura efectiva, malla, modelo) si orderIndependent. La
-- agrupacion conserva el orden de primera aparicion de cada
-- grupo y el orden interno: determinista y comparable en tests.
local orderScratch = {}
-- Grupos scratch reutilizados: antes cada execute orderIndependent
-- (sombras estaticas, cada fotograma) asignaba una cadena clave
-- por entrada mas una tabla por grupo y otra por items: basura
-- GC por fotograma en el hilo que dibuja. Clave numerica exacta
-- cuando los ids caben (registro: ids <= entradas <= 8192, clave
-- < 2^53); ids u32 de un lote crudo caen a la cadena de siempre.
local groupOf, groupItems, groupLen = {}, {}, {}
local function buildOrder(batch, visible, overrideTexId)
  local n = 0
  if not batch.orderIndependent then
    for i = 1, batch.n do
      if visibleAt(visible, i) then
        n = n + 1
        orderScratch[n] = i
      end
    end
    return n
  end
  for k in pairs(groupOf) do groupOf[k] = nil end
  local nGroups = 0
  for i = 1, batch.n do
    if visibleAt(visible, i) then
      local tex = overrideTexId or batch.texId[i]
      local meshId, modelId = batch.meshId[i], batch.modelId[i]
      local key
      if tex < 16384 and meshId < 16384 and modelId < 16384 then
        key = (tex * 16384 + meshId) * 16384 + modelId
      else
        key = tex .. ":" .. meshId .. ":" .. modelId
      end
      local g = groupOf[key]
      if not g then
        nGroups = nGroups + 1
        g = nGroups
        groupOf[key] = g
        if not groupItems[g] then groupItems[g] = {} end
        groupLen[g] = 0
      end
      local len = groupLen[g] + 1
      groupLen[g] = len
      groupItems[g][len] = i
    end
  end
  for g = 1, nGroups do
    local items = groupItems[g]
    for j = 1, groupLen[g] do
      n = n + 1
      orderScratch[n] = items[j]
    end
  end
  return n
end

--- Compacta en Lua. batch: arrays paralelos meshId/texId/first/
--- count/instances/modelId + n + orderIndependent. visible:
--- nil (todas), cadena de bytes o tabla 1/0 por entrada.
--- overrideTexId: textura efectiva para todas o nil.
--- Devuelve nDraws, stats | nil, err (sin haber dibujado nada).
local function luaValidado(batch, visible, overrideTexId)
  local nVisible = buildOrder(batch, visible, overrideTexId)
  local draws, coalesced, binds, modelSends = 0, 0, 0, 0
  local prevTex, prevModel = nil, nil
  for k = 1, nVisible do
    local i = orderScratch[k]
    local tex = overrideTexId or batch.texId[i]
    local first, count = batch.first[i], batch.count[i]
    -- Fusion con el draw anterior: misma malla/textura/modelo,
    -- sin instancias y rangos contiguos con count > 0 en ambos.
    local merged = false
    if draws > 0 and batch.instances[i] == 0
        and scratch.instances[draws] == 0
        and batch.meshId[scratch.entry[draws]] == batch.meshId[i]
        and scratch.texId[draws] == tex
        and scratch.modelId[draws] == batch.modelId[i]
        and count > 0 and scratch.count[draws] > 0
        and scratch.first[draws] + scratch.count[draws] == first
    then
      scratch.count[draws] = scratch.count[draws] + count
      coalesced = coalesced + 1
      merged = true
    end
    if not merged then
      draws = draws + 1
      scratch.entry[draws] = i
      scratch.first[draws] = first
      scratch.count[draws] = count
      scratch.instances[draws] = batch.instances[i]
      scratch.texId[draws] = tex
      scratch.modelId[draws] = batch.modelId[i]
      local flags = 0
      if tex ~= 0 and tex ~= prevTex then
        flags = flags + Compact.FLAG_BIND_TEXTURE
        binds = binds + 1
      end
      if batch.modelId[i] ~= 0
          and batch.modelId[i] ~= prevModel then
        flags = flags + Compact.FLAG_SEND_MODEL
        modelSends = modelSends + 1
      end
      scratch.flags[draws] = flags
      if tex ~= 0 then prevTex = tex end
      if batch.modelId[i] ~= 0 then
        prevModel = batch.modelId[i]
      end
    end
  end
  return draws, { visible = nVisible, draws = draws,
    coalesced = coalesced, binds = binds,
    modelSends = modelSends, via = "lua" }
end
function Compact.lua(batch, visible, overrideTexId)
  local errV = Validate.execute(batch, visible, overrideTexId)
  if errV then return nil, errV end
  return luaValidado(batch, visible, overrideTexId)
end

--- Compacta por la via disponible. Si el nativo falla, cae a Lua
--- en la misma llamada y lo nombra en stats.motivo: el resultado
--- dibujado es identico, solo cambia quien compacta.
function Compact.run(batch, visible, overrideTexId)
  local errV = Validate.execute(batch, visible, overrideTexId)
  if errV then return nil, errV end
  local fn, reason = nativeFn()
  -- packed=nil con su motivo de registro (DrawBatchRegistry):
  -- sin esto el log decia via=lua motivo=- con la sonda en verde.
  local motivoPacked = nil
  if not batch.packed then
    motivoPacked = "sin empaquetado para Rust (packed=nil): "
      .. tostring(batch.packedReason or "motivo no registrado")
  end
  if fn and batch.packed then
    -- [auditoria-vrequire] El nativo que lanza no puede tumbar
    -- el execute: misma caida a Lua que el que devuelve error.
    local okFn, draws, statsOrErr = pcall(fn, batch, visible,
      overrideTexId, scratch)
    if not okFn then draws, statsOrErr = nil, draws end
    if draws then
      local salidaOk = type(draws) == "number"
        and draws >= 0 and draws <= batch.n
        and draws == math.floor(draws)
        and type(statsOrErr) == "table"
        and statsOrErr.draws == draws
      if salidaOk then
        for d = 1, draws do
          local e = scratch.entry[d]
          if type(e) ~= "number" or e < 1 or e > batch.n then
            salidaOk = false break
          end
        end
      end
      if salidaOk then return draws, statsOrErr end
      draws, statsOrErr = nil,
        "respuesta-nativa-rara draws=" .. tostring(draws)
    end
    fallosNativos = fallosNativos + 1
    local d, st = luaValidado(batch, visible, overrideTexId)
    if d and st then
      st.falloNativo, st.fallosNativos = true, fallosNativos
      st.motivo = "nativo fallo (" .. tostring(statsOrErr)
        .. "); compactado en lua fallosNativos=" .. fallosNativos
        .. " reintento=cada-ejecucion"
    end
    return d, st
  end
  local d, st = luaValidado(batch, visible, overrideTexId)
  if d and st then
    if motivoPacked then st.sinPacked = true end
    if fn and motivoPacked then
      st.motivo = motivoPacked
    elseif motivoPacked and reason then
      st.motivo = reason .. "; " .. motivoPacked
    elseif reason then
      st.motivo = reason
    end
  end
  return d, st
end

function Compact._setDepsForTest(d)
  deps = d
  Validate._resetForTest()
  nativeState, nativeReason = nil, "sin probar"
  ultimaSonda, fallosNativos = nil, 0
end

return Compact
