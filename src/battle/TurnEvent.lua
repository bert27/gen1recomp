-- Structured turn-event codes carried on queue rows / battle events.
--
-- Presentation layers (the Stadium 2 mod) must never guess what a queued
-- message means by matching its localized text: the producer that enqueues
-- the row knows the kind and the side, so it stamps them here, together
-- with a photograph of the battler state the row presents (status,
-- confusion, substitute). The photograph is taken at enqueue time because
-- logic keeps mutating the live battler while earlier rows are still
-- being presented; reading live state at presentation time shows the
-- future, not the row on screen.
local TurnEvent = {}

function TurnEvent.sideOf(battler)
  if type(battler) ~= "table" then return nil end
  if battler.isPlayer ~= nil then
    return battler.isPlayer and "player" or "enemy"
  end
  return nil
end

-- kind: stable code ("frozen", "confusion_ended", "stat", ...), never
-- localized. battler: Gen 1 battler wrapper (or nil for field events,
-- with extra.side naming the side). extra: kind-specific fields
-- (stages, stat, weather, moveId, ...), copied over the photograph.
function TurnEvent.of(kind, battler, extra)
  local event = { kind = kind, side = TurnEvent.sideOf(battler) }
  local mon = type(battler) == "table" and battler.mon or nil
  if mon then
    event.status = mon.status
    event.confused = (tonumber(battler.confusedTurns) or 0) > 0
    event.substitute = battler.substituteHP ~= nil
  end
  for key, value in pairs(extra or {}) do event[key] = value end
  return event
end

return TurnEvent
