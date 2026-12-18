-- Validacion de lotes registrados (DrawBatchCompact): cabecera
-- por fotograma (n/visible/override, lo unico que cambia) y
-- entradas una sola vez por lote y generacion. Antes validar()
-- entero corria en cada execute: O(n) con 6 chequeos por entrada
-- sobre arrays internos que el registro ya valido al crear y
-- que el mod no puede mutar (update crea lote nuevo con
-- generation+1). Clave debil: el lote liberado no retiene nada.
local Validate = {}
Validate.MAX_ENTRIES = 8192
local validados = setmetatable({}, { __mode = "k" })
local function u32(v, min)
  return type(v) == "number" and v >= min
    and v <= 4294967295 and v == math.floor(v) end
function Validate.validar(batch, visible, overrideTexId, soloCabecera)
  if type(batch) ~= "table" or type(batch.n) ~= "number"
      or batch.n < 1 or batch.n > Validate.MAX_ENTRIES
      or batch.n ~= math.floor(batch.n) then
    return "lote: n fuera de 1.." .. Validate.MAX_ENTRIES end
  if visible ~= nil then
    local len = type(visible) == "string" and #visible
      or type(visible) == "table" and #visible or -1
    if len ~= batch.n then
      return "visibilidad: " .. len .. " para " .. batch.n end
  end
  if overrideTexId ~= nil and (type(overrideTexId) ~= "number"
      or overrideTexId < 1
      or overrideTexId ~= math.floor(overrideTexId)) then
    return "overrideTexId invalido" end
  if soloCabecera then return nil end
  for i = 1, batch.n do
    if not u32(batch.meshId[i], 1) or not u32(batch.texId[i], 0)
        or not u32(batch.first[i], 1)
        or not u32(batch.count[i], 0)
        or not u32(batch.instances[i], 0)
        or not u32(batch.modelId[i], 0)
        or (batch.count[i] > 0 and batch.first[i]
          + batch.count[i] - 1 > 4294967295) then
      return "entrada " .. i .. ": rango invalido" end
  end
  return nil
end
function Validate.execute(batch, visible, overrideTexId)
  local err = Validate.validar(batch, visible, overrideTexId, true)
  if err then return err end
  local gen = batch.generation or 0
  if validados[batch] == gen then return nil end
  err = Validate.validar(batch, visible, overrideTexId)
  if not err then validados[batch] = gen end
  return err
end
-- isReleased una vez por objeto distinto dentro de un lote: la
-- misma malla/textura/shader se repite entre items y cada
-- pcall corre en el hilo que dibuja. Sin reentrada entre pases.
local seenReleased, seenList = {}, {}
function Validate.releasedOnce(v, releasedFn)
  if seenReleased[v] then return false end
  seenReleased[v] = true; seenList[#seenList + 1] = v
  return releasedFn(v)
end
function Validate.clearSeen()
  for i = 1, #seenList do seenReleased[seenList[i]] = nil end
  for i = #seenList, 1, -1 do seenList[i] = nil end
end
local envDisabled = nil -- entorno inmutable en el proceso
function Validate.disabled(deps)
  local env = deps and deps.env
  if env then return env.POKEPORT_NO_DRAW_BATCH == "1" end
  if envDisabled == nil then
    envDisabled = os and os.getenv
      and os.getenv("POKEPORT_NO_DRAW_BATCH") == "1" or false
  end
  return envDisabled
end
function Validate._resetForTest()
  validados = setmetatable({}, { __mode = "k" })
  envDisabled = nil
  Validate.clearSeen()
end
return Validate
