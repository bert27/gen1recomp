-- AdjustDamageForMoveType (engine/battle/core.asm:5169-5176)
package.path = "./?.lua;./?/init.lua;" .. package.path

local T = require("tests.modkit")
local Data = T.fixtures.fresh()
require("src.render.Font").load(Data)
table.insert(Data.type_chart.matchups,
  { attacker = "FIRE", defender = "FIX_DEF_A", multiplier = 5 })
local TypeChart = require("src.battle.TypeChart")
TypeChart.load(Data)
local BattleState = require("src.battle.BattleState")
local Damage = require("src.battle.Damage")
local Pokemon = require("src.pokemon.Pokemon")
local SaveData = require("src.core.SaveData")

local faithful = require("src.battle.rulesets.gen1_faithful")
local modern = require("src.battle.rulesets.modern_clean")

Data.moves.FIX_WEAK_FIRE = {
  id = "FIX_WEAK_FIRE", index = 95, name = "FIX WEAK",
  type = "FIRE", power = 1, accuracy = 100, pp = 35,
  effect = "NO_ADDITIONAL_EFFECT",
}
local move = Data.moves.FIX_WEAK_FIRE

local save = SaveData.newGame()
save.party = { Pokemon.new(Data, "FIXMON_A", 5) }
local game = { data = Data, save = save,
               stack = { top = function() return nil end, push = function() end } }
local battle = BattleState.newWild(game, "FIXMON_C", 5)
local atk, dfn = battle.player, battle.enemy
dfn.curTypes = { "WATER", "FIX_DEF_A" }
local opts = { forceCrit = false, rng = function(_, hi) return hi end }

T.eq(TypeChart.effectiveness("FIRE", dfn.curTypes), 2,
  "the matchup is 0.25x (x10 scale)")

local d, info = Damage.compute(faithful, atk, dfn, move, opts)
T.eq(d, 0, "gen1_faithful floors the hit to zero")
T.eq(info.missed, true, "and flags it as a miss (core.asm:5171)")

local dm, im = Damage.compute(modern, atk, dfn, move, opts)
T.eq(dm, 1, "modern_clean deals the minimum 1 instead")
T.eq(im.missed, nil, "and never reports a miss")

local unset = { name = "fix_unset", randMin = 217, randMax = 255,
                critUsesBaseSpeed = true, critIgnoresStages = true }
T.eq(select(2, Damage.compute(unset, atk, dfn, move, opts)).missed, true,
  "an unset flag defaults to the Gen 1 quirk")

T.eq(Damage.accuracyThreshold(modern, { accuracy = 100 }, atk, dfn), 256,
  "modern_clean still removes the 1/256 miss")
T.eq(Damage.accuracyThreshold(faithful, { accuracy = 100 }, atk, dfn), 255,
  "gen1_faithful keeps it")

-- El 255 seguro se decide tras aplicar etapas, no por la precisión base.
local function staged(accuracyStage, evasionStage, xAccuracy)
  return { stages = { accuracy = accuracyStage }, xAccuracy = xAccuracy },
    { stages = { evasion = evasionStage } }
end
local roll255 = function() return 255 end
local maxAtk, maxDef = staged(6, -6)
T.eq(Damage.accuracyThreshold(modern, { accuracy = 60 }, maxAtk, maxDef), 256,
  "modern_clean Hypnosis at max stages cannot roll the 1/256 miss")
T.eq(Damage.accuracyRoll(modern, { accuracy = 60 }, maxAtk, maxDef, roll255),
  true, "modern_clean Hypnosis hits on roll 255 at max stages")
T.eq(Damage.accuracyThreshold(faithful, { accuracy = 60 }, maxAtk, maxDef), 255,
  "gen1_faithful Hypnosis at max stages keeps the 1/256 miss")
T.eq(Damage.accuracyRoll(faithful, { accuracy = 60 }, maxAtk, maxDef, roll255),
  false, "gen1_faithful Hypnosis misses on roll 255 at max stages")
T.eq(Damage.accuracyRoll(faithful, { accuracy = 60 }, maxAtk, maxDef,
  function() return 254 end), true,
  "gen1_faithful Hypnosis hits on roll 254 at max stages")
T.eq(Damage.accuracyThreshold(modern, { accuracy = 95 }, maxAtk, maxDef), 256,
  "modern_clean sub-100 accuracy is certain once stages cap it at 255")
T.eq(Damage.accuracyThreshold(modern, { accuracy = 30 }, maxAtk, maxDef), 256,
  "modern_clean OHKO base accuracy is certain once stages cap it at 255")

-- La evasión que baja el valor modificado conserva la posibilidad de fallar.
local neutralAtk, evasiveDef = staged(0, 1)
T.eq(Damage.accuracyThreshold(modern, { accuracy = 100 }, neutralAtk,
  evasiveDef), 168, "modern_clean 100 accuracy still respects +1 evasion")
T.eq(Damage.accuracyRoll(modern, { accuracy = 100 }, neutralAtk, evasiveDef,
  roll255), false, "modern_clean 100 accuracy can miss against +1 evasion")
local maxEvasiveAtk, maxEvasiveDef = staged(6, 6)
T.eq(Damage.accuracyThreshold(modern, { accuracy = 100 }, maxEvasiveAtk,
  maxEvasiveDef), 63, "modern_clean separate stage caps preserve +6 evasion")

-- Precisión X sigue siendo segura incluso con reglamento fiel y etapas malas.
local xAtk, xDef = staged(-6, 6, true)
T.eq(Damage.accuracyThreshold(faithful, { accuracy = 30 }, xAtk, xDef), 256,
  "X Accuracy bypasses the faithful 1/256 miss")
T.eq(Damage.accuracyRoll(faithful, { accuracy = 30 }, xAtk, xDef, roll255),
  true, "X Accuracy hits on roll 255")

-- Polvo Brillo resta 20 tras el tope y Precisión X lo salta.
local powderDef = { stages = { evasion = -6 },
  mon = { heldItem = "BRIGHTPOWDER" } }
T.eq(Damage.accuracyThreshold(modern, { accuracy = 60 }, maxAtk, powderDef),
  235, "BrightPowder subtracts 20 after the stage cap")
T.eq(Damage.accuracyRoll(modern, { accuracy = 60 }, maxAtk, powderDef,
  function() return 240 end), false,
  "BrightPowder can make a capped move miss")
local xPowderAtk = { stages = { accuracy = -6 }, xAccuracy = true }
T.eq(Damage.accuracyThreshold(modern, { accuracy = 60 }, xPowderAtk,
  powderDef), 256, "X Accuracy bypasses BrightPowder")

Data.moves.FIX_WEAK_FIRE = nil
T.finish("zero-damage miss is ruleset-gated (#2153)")
