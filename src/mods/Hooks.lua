local Logger = require("src.core.Logger")
local Fence = require("src.render.GraphicsFence")

local Hooks = {}
Hooks.__index = Hooks
local unpack = table.unpack or unpack

-- errors raised below the chain (the vanilla function itself) must not be
-- attributed to a mod link or retried; they ride out wrapped under this key
-- so every guard re-raises instead of skipping
local PASS = {}

function Hooks.new()
  return setmetatable({ chains = {}, ownerEpochs = {} }, Hooks)
end

function Hooks:ownerEpoch(owner)
  return owner ~= nil and self.ownerEpochs and self.ownerEpochs[owner] or 0
end

-- owner is the wrapping mod id; failures are attributed to it
function Hooks:wrap(name, callback, priority, owner)
  assert(type(name) == "string" and name ~= "", "hook name is required")
  assert(type(callback) == "function", "hook callback must be a function")
  local chain = self.chains[name] or {}
  self.chains[name] = chain
  local entry = { callback = callback, priority = priority or 0, owner = owner }
  chain[#chain + 1] = entry
  table.sort(chain, function(a, b) return a.priority > b.priority end)
  return function()
    for i, candidate in ipairs(chain) do
      if candidate == entry then table.remove(chain, i) break end
    end
    -- an empty chain is dropped, as removeOwner does, so Runtime.wantsHook
    -- goes back to false; only if it is still the live chain for the name
    -- (a later wrap after removeOwner may have started a new one)
    if #chain == 0 and self.chains[name] == chain then
      self.chains[name] = nil
    end
  end
end

-- vanilla's pcall results, unpacked without a pack table: its values, or
-- the PASS-wrapped error
local function vanillaResult(ok, ...)
  if ok then return ... end
  error({ [PASS] = (...) }, 0)
end

-- each link runs under pcall: a throwing wrapper is logged and skipped and
-- the chain continues with the current arguments, so a broken mod degrades
-- to "not installed for this call" instead of breaking the pipeline.
-- vanilla must run at most once per call -- it has side effects -- so a link
-- that throws after its next() returned keeps the downstream results (its
-- post-processing is discarded) rather than re-walking the chain, and a link
-- that swallowed a vanilla error then threw propagates instead of retrying
-- Pool reutilizable de estados de invocación y enlaces (LIFO) para evitar
-- asignar tablas pack y clausuras por llamada y por eslabón de hook.
local _invPool = {}
local _invTop = 0
local _linkPool = {}
local _linkTop = 0

local function _copiarArgs(dst, ...)
  local n = select("#", ...)
  local prev = dst.n or 0
  dst.n = n
  if n == 0 then
    -- Sin argumentos: limpia restos previos solo si existían.
  elseif n == 1 then
    dst[1] = ...
  elseif n == 2 then
    dst[1], dst[2] = ...
  elseif n == 3 then
    dst[1], dst[2], dst[3] = ...
  elseif n == 4 then
    dst[1], dst[2], dst[3], dst[4] = ...
  else
    for i = 1, n do dst[i] = select(i, ...) end
  end
  for i = n + 1, prev do dst[i] = nil end
end

local function _limpiarLista(t)
  local n = t.n or 0
  for i = 1, n do t[i] = nil end
  t.n = 0
end

local _captureDown, _restoreAfterDown, _runAt

local function _grabarDown(slot, ...)
  _copiarArgs(slot.down, ...)
  slot.hasDown = true
  return unpack(slot.down, 1, slot.down.n)
end

local function _adquirirEnlace(inv, index)
  _linkTop = _linkTop + 1
  local slot = _linkPool[_linkTop]
  if not slot then
    slot = {
      down = { n = 0 },
      hasDown = false,
      inv = nil,
      index = 0,
    }
    slot.nextFn = function(...)
      local curInv = slot.inv
      if select("#", ...) == 0 then
        return _captureDown(slot, curInv, slot.index + 1)
      end
      -- Guarda argumentos previos en tabla propia del enlace solo si cambia el pack.
      local curArgs = curInv.args
      local saved = curInv.savedArgs
      curInv.savedArgs = curArgs
      local nextArgs = slot.altArgs
      if not nextArgs then
        nextArgs = { n = 0 }
        slot.altArgs = nextArgs
      end
      _copiarArgs(nextArgs, ...)
      curInv.args = nextArgs
      return _restoreAfterDown(slot, curInv, curArgs, saved,
        _captureDown(slot, curInv, slot.index + 1))
    end
    _linkPool[_linkTop] = slot
  end
  slot.inv = inv
  slot.index = index
  slot.hasDown = false
  slot.down.n = 0
  return slot
end

_restoreAfterDown = function(slot, curInv, prevArgs, prevSaved, ...)
  curInv.args = prevArgs
  curInv.savedArgs = prevSaved
  return ...
end

_captureDown = function(slot, curInv, nextIndex)
  return _grabarDown(slot, _runAt(curInv, nextIndex))
end

local function _despacharResultado(inv, slot, entry, ok, ...)
  if ok then return ... end
  local err = ...
  if type(err) == "table" and err[PASS] ~= nil then error(err, 0) end
  if slot.hasDown then
    Logger.warn("[%s] hook %s failed after next: %s -- downstream result kept",
      tostring(entry.owner or "?"), inv.name, tostring(err))
    return unpack(slot.down, 1, slot.down.n)
  end
  if inv.ranVanilla then
    Logger.warn("[%s] hook %s failed: %s -- vanilla already ran, not retried",
      tostring(entry.owner or "?"), inv.name, tostring(err))
    error({ [PASS] = err }, 0)
  end
  Logger.warn("[%s] hook %s failed: %s -- link skipped",
    tostring(entry.owner or "?"), inv.name, tostring(err))
  return _runAt(inv, slot.index + 1)
end

_runAt = function(inv, index)
  local chain = inv.chain
  if index > #chain then
    inv.ranVanilla = true
    local a = inv.args
    return vanillaResult(pcall(inv.vanilla, unpack(a, 1, a.n)))
  end
  local entry = chain[index]
  local slot = _adquirirEnlace(inv, index)
  local a = inv.args
  return _despacharResultado(inv, slot, entry,
    pcall(entry.callback, slot.nextFn, unpack(a, 1, a.n)))
end

local function _finalizarInv(savedInvTop, savedLinkTop, inv, ok, ...)
  for i = savedLinkTop + 1, _linkTop do
    local slot = _linkPool[i]
    if slot then
      slot.inv = nil
      slot.hasDown = false
      _limpiarLista(slot.down)
      if slot.altArgs then _limpiarLista(slot.altArgs) end
    end
  end
  _linkTop = savedLinkTop
  _limpiarLista(inv.baseArgs)
  inv.chain = nil
  inv.vanilla = nil
  inv.args = nil
  inv.savedArgs = nil
  _invTop = savedInvTop
  if ok then return ... end
  local err = ...
  if type(err) == "table" and err[PASS] ~= nil then error(err[PASS], 0) end
  error(err, 0)
end

function Hooks:call(name, vanilla, ...)
  local chain = self.chains[name]
  if not chain or #chain == 0 then return vanilla(...) end
  local savedInvTop = _invTop
  local savedLinkTop = _linkTop
  _invTop = _invTop + 1
  local inv = _invPool[_invTop]
  if not inv then
    inv = { baseArgs = { n = 0 } }
    _invPool[_invTop] = inv
  end
  _copiarArgs(inv.baseArgs, ...)
  inv.name = name
  inv.chain = chain
  inv.vanilla = vanilla
  inv.args = inv.baseArgs
  inv.savedArgs = nil
  inv.ranVanilla = false
  return _finalizarInv(savedInvTop, savedLinkTop, inv, pcall(_runAt, inv, 1))
end

-- drops every wrap a mod made; used by entry-chunk rollback
function Hooks:removeOwner(owner)
  if owner == nil then return end
  self.ownerEpochs = self.ownerEpochs or {}
  self.ownerEpochs[owner] = (self.ownerEpochs[owner] or 0) + 1
  for name, chain in pairs(self.chains) do
    for i = #chain, 1, -1 do
      if chain[i].owner == owner then table.remove(chain, i) end
    end
    if #chain == 0 then self.chains[name] = nil end
  end
end

-- deprecated no-op: wrapping stays legal for the life of the process
function Hooks:seal() end

return Hooks
