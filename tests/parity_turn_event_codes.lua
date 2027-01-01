-- Structured turn events: the queue carries kind+side at enqueue time so
-- presentation never has to match localized text. Covers the Gen 1 status
-- gauntlet, stat stages, residuals and the Gen 2 residual anims that used
-- to share one name (curse vs nightmare) or none (spikes).
package.path = "./?.lua;./?/init.lua;" .. package.path
if not _G.love then _G.love = require("tests.love_stub") end

local Data = require("src.core.Data")
if not (Data.pokemon and Data.pokemon.RATTATA) then Data:load() end
local Status = require("src.battle.Status")
local StatusRegistry = require("src.battle.StatusRegistry")
local MoveEffects = require("src.battle.MoveEffects")
local S = require("tests.harness").suite("parity turn event codes")
local check, eq = S.check, S.eq

local function battler(isPlayer, status)
  return {
    isPlayer = isPlayer, name = isPlayer and "PIKA" or "RAT",
    mon = { status = status, hp = 50, stats = { hp = 100 } },
    stages = {}, curTypes = { "NORMAL" },
  }
end
-- romLine exige la caché ROM real; data vacía revienta antes del evento.
local battle = { data = Data, rng = function() return 0 end }

-- Frozen: the message row event names the frozen side.
do
  local b = battler(false, "FRZ")
  local canMove, msgs, _, _, _, _, events =
    Status.beforeMove(b, battle.rng, battle, nil)
  eq(canMove, false, "frozen cannot move")
  check(events and events[1] and events[1].kind == "frozen",
    "frozen event kind")
  eq(events and events[1] and events[1].side, "enemy", "frozen event side")
  eq(events and events[1] and events[1].status, "FRZ",
    "frozen event photographs the presented status")
end

-- Confusion ending is its own event and photographs confused=false.
do
  local b = battler(true, nil)
  b.confusedTurns = 1
  local _, msgs, _, _, _, _, events =
    Status.beforeMove(b, battle.rng, battle, nil)
  check(events and events[1] and events[1].kind == "confusion_ended",
    "confusion end event kind")
  eq(events and events[1] and events[1].confused, false,
    "confusion end photographs confused=false")
end

-- Still confused photographs confused=true on the acting side.
do
  local b = battler(true, nil)
  b.confusedTurns = 3
  local rng = function() return 255 end -- no self-hit
  local _, _, _, _, _, _, events = Status.beforeMove(b, rng, battle, nil)
  check(events and events[1] and events[1].kind == "confused",
    "confused event kind")
  eq(events and events[1] and events[1].confused, true,
    "confused event photographs confused=true")
end

-- Residual poison/burn/leech seed carry their own kind+side.
do
  local b, opp = battler(true, "PSN"), battler(false, nil)
  local msgs, events = Status.residualStatus(b, opp, battle)
  eq(#msgs, 1, "poison residual message")
  check(events and events[1] and events[1].kind == "residual_poison",
    "poison residual kind")
  eq(events and events[1] and events[1].side, "player",
    "poison residual side")
  b.leechSeeded = true
  local seedMsgs, seedEvents = Status.residualSeed(b, opp, battle)
  eq(#seedMsgs, 1, "leech seed residual message")
  check(seedEvents and seedEvents[1]
    and seedEvents[1].kind == "residual_leech_seed", "leech seed kind")
end

-- Inflicting a status stamps the message row with the post-inflict
-- photograph, so presentation paints aura/Z the same turn it lands.
do
  local target = battler(false, nil)
  local msgs = StatusRegistry.inflict(battle, target, "SLP", {})
  check(#msgs >= 1, "sleep inflict message")
  check(msgs.events and msgs.events[1]
    and msgs.events[1].kind == "status_inflicted",
    "sleep inflict event kind")
  eq(msgs.events and msgs.events[1] and msgs.events[1].side, "enemy",
    "sleep inflict event side")
  eq(msgs.events and msgs.events[1] and msgs.events[1].status, "SLP",
    "sleep inflict photographs SLP")
  local poisoned = battler(true, nil)
  local pmsgs = StatusRegistry.inflict(battle, poisoned, "PSN", {})
  eq(pmsgs.events and pmsgs.events[1] and pmsgs.events[1].status, "PSN",
    "poison inflict photographs PSN")
  eq(pmsgs.events and pmsgs.events[1] and pmsgs.events[1].side, "player",
    "poison inflict event side")
end

-- Rest puts the user to sleep outside StatusRegistry; its lead row
-- carries the same status_inflicted photograph.
do
  local user = battler(true, nil)
  user.mon.hp = 10
  local msgs = MoveEffects.primary.HEAL_EFFECT(
    battle, user, user, { id = "REST" })
  eq(user.mon.status, "SLP", "rest sleeps the user")
  check(msgs.events and msgs.events[1]
    and msgs.events[1].kind == "status_inflicted",
    "rest event kind")
  eq(msgs.events and msgs.events[1] and msgs.events[1].status, "SLP",
    "rest photographs SLP")
end

S.finish()
