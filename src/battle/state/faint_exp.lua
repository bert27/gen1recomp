-- Módulo de debilitamiento, experiencia, subida de nivel y aprendizaje para BattleState.
local Experience = require("src.battle.Experience")
local Font = require("src.render.Font")
local Party = require("src.pokemon.Party")
local Runtime = require("src.mods.Runtime")
local Screens = require("src.ui.Screens")
local Theme = require("src.ui.Theme")
local Timing = require("src.core.Timing")
local TurnEvent = require("src.battle.TurnEvent")
local TurnOrder = require("src.battle.TurnOrder")

local M = {}

function M.install(BattleState, S)
  local romTexts = S.romTexts
  local romPages = S.romPages
  local StatBox = S.StatBox
  local makeBattler = S.makeBattler
  local markSeen = S.markSeen
  local clearTrapping = S.clearTrapping
  local sendOutMonCursors = S.sendOutMonCursors
  local shownHP = S.shownHP
  local displayName = S.displayName
  local prefixEnemy = S.prefixEnemy

-- ---------------------------------------------------------------------
-- fainting / exp / party
-- ---------------------------------------------------------------------

function BattleState:onFaint(battler)
  if battler.faintQueued then return end
  battler.faintQueued = true
  if battler.isPlayer and self.participants then
    self.participants[battler.mon] = nil
  end
  Runtime.emit("battle.fainted", { battle = self, battler = battler })
  if battler.isPlayer then
    -- HandlePlayerMonFainted (core.asm:1070-1085): the companion loses
    -- happiness on its own faint; an enemy 30+ levels above it makes
    -- that the CARELESSTRAINER hit instead
    local enemyLevel = self.enemy and self.enemy.mon
                       and self.enemy.mon.level or 0
    local reason = (enemyLevel - (battler.mon.level or 0)) >= 30
                   and "CARELESSTRAINER" or "FAINTED"
    require("src.world.PikachuFollower")
      .modifyHappiness(self.game.save, reason, battler.mon)
  end
  -- the faint slide + cry ride the queue (after the move animation and
  -- the HP-bar drain, pokered's order); the slide finishes before the
  -- faint text via a queued hold
  self:actNext(function()
    battler.fainted = true
    local Sound = require("src.core.Sound")
    if battler.isPlayer then
      -- RemoveFaintedPlayerMon: the species cry (core.asm:1040-1042),
      -- PikachuCry4 on Yellow (engine/battle/core.asm:1058)
      self.faintCry = Sound.playCry(self.data, battler.mon.species, 4)
    elseif self.kind ~= "wild" then
      -- FaintEnemyPokemon (core.asm:732-771): the enemy faint plays no
      -- species cry; trainer battles get SFX_FAINT_FALL, then SFX_FAINT_THUD
      -- once it finishes (wild battles skip straight to the victory music)
      Sound.play(self.data, "Faint_Fall")
    end
    self.fx = self.fx or {}
    -- SlideDownFaintedMonPic: PIC_HEIGHT (7) slide steps, each closing with
    -- DelayFrames 2 (core.asm:1186-1222).  The port held this one twice as
    -- long as hardware.
    self.fx.faint = { battler = battler, frames = Timing.FAINT_SLIDE }
  end)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert, { wait = Timing.FAINT_SLIDE })
  if battler.isPlayer then
    -- RemoveFaintedPlayerMon ends `call PlayCry / jp PrintText`, and PlayCry
    -- is `jp WaitForSoundToFinish`, so "X fainted!" waits out the cry
    self:waitSfxNext(function() return self.faintCry end)
  end
  if not battler.isPlayer and self.kind ~= "wild" then
    -- FaintEnemyPokemon's SFX_FAINT_THUD lands as the slide does (after
    -- Faint_Fall, before EnemyMonFaintedText)
    self:actNext(function()
      require("src.core.Sound").play(self.data, "Faint_Thud")
    end)
  end
  if not battler.isPlayer and self.kind == "wild" then
    -- FaintEnemyPokemon .wild_win (core.asm:792-795): beating a wild
    -- mon calls EndLowHealthAlarm and starts MUSIC_DEFEATED_WILD_MON
    -- as the slide lands, BEFORE EnemyMonFaintedText and the exp text;
    -- trainer battles keep the battle theme until TrainerBattleVictory.
    -- (Starting it even when the player mon dropped too matches the
    -- acknowledged core.asm:797-798 bug.)
    self:actNext(function() self:playVictoryMusic() end)
  end
  self:sayNext(battler.isPlayer
    and self:romLine("_PlayerMonFaintedText", battler.name)
    or self:romLine("_EnemyMonFaintedText", battler.name))
  if battler.isPlayer then
    self:act(function() self:playerMonFainted() end)
  else
    self:act(function() self:enemyMonFainted() end)
  end
end

-- Exp for the defeated enemy, shared by the faint path (enemyMonFainted)
-- and, when a mod's battle.catch_exp hook says so, the catch path
-- (storeCaughtMon).
function BattleState:awardExp()
  -- exp is split among the mons that fought this enemy
  -- (engine/battle/experience.asm); traded mons earn x1.5; each
  -- participant gets the full stat exp
  -- a mon that fainted mid-fight has had its gain-exp flag cleared
  -- (RemoveFaintedPlayerMon), so it drops out of the divisor and only
  -- the surviving participants are counted and paid
  local participants, alive = 0, {}
  local playerParty = self:playerPartyView()
  for _, mon in ipairs(playerParty) do
    if self.participants and self.participants[mon] then
      participants = participants + 1
      if mon.hp > 0 then table.insert(alive, mon) end
    end
  end
  if participants == 0 and self.player.mon.hp > 0 then
    participants, alive = 1, { self.player.mon }
  end
  local pendingStep = {}
  local function applyShare(mon, split, announce)
    local playerId = self.game.save.player and self.game.save.player.id
    -- GainExperience (engine/battle/experience.asm:69-88) compares the
    -- stored MON_OTID against wPlayerID every award; no persistent flag
    -- mon.traded covers otId-less mons (repairTradedOtIds, old link peers) #1488
    local traded = playerId ~= nil and ((mon.otId ~= nil and mon.otId ~= playerId)
      or (mon.otId == nil and mon.traded == true))
    -- experience.asm:158-163: the level is recomputed only after GainedText
    local levels, gained, steps = Experience.apply(self.data, mon, self.enemy.def,
                                            self.enemy.mon.level, self.kind == "trainer",
                                            split, traded,
                                            { defer = true, from = pendingStep[mon] })
    if #steps > 0 then pendingStep[mon] = steps[#steps] end
    -- Track level-ups for EvolveAfterBattle (BattleState:finish ->
    -- Evolution.checkParty).  B-cancel leaves the mon at/above threshold;
    -- without this gate it re-triggers after every later fight (#213).
    if #levels > 0 then
      self.leveledUp = self.leveledUp or {}
      self.leveledUp[mon] = true
    end
    Runtime.emit("battle.exp_gained", {
      battle = self, mon = mon, gained = gained, levels = levels,
    })
    local name = mon.nickname or self.data.pokemon[mon.species].name
    if announce then
      -- GainedText (experience.asm:342-354): "X gained" plus one of
      -- _WithExpAllText / _BoostedText / _ExpPointsText; the EXP.ALL
      -- pass beats the traded boost (wBoostExpByExpAll checks first),
      -- and _ExpPointsText prints wExpAmountGained -- the raw share,
      -- captured before the max-level cap (experience.asm:92-100).
      -- _BoostedText / _WithExpAllText end in the CONT code (\v, "...\011"
      -- in data/generated/text.lua): the box waits for A/B + ▼ then scrolls
      -- the amount line in, so it stays on-screen instead of at y=144 (#216).
      -- engine/battle/experience.asm:342-366
      local middle = ""
      if announce == "expAll" then
        middle = self:romLine("_WithExpAllText")
      elseif traded then
        middle = self:romLine("_BoostedText")
      end
      self:sayNext(romTexts(self:romLine("_GainedText", name), middle,
        self:romLine("_ExpPointsText", gained)))
    end
    -- per level: GrewLevelText -> the stats window (PrintStatsBox) ->
    -- the move-learn checks (experience.asm:245-256)
    local game = self.game
    for i, lv in ipairs(levels) do
      -- experience.asm:168-239 -- the level write, CalcStats, the max-HP
      self:actNext(function()
        Experience.commit(self.data, mon, steps[i])
        -- experience.asm:248 fires per grew-level text
        require("src.world.PikachuFollower")
          .modifyHappiness(game.save, "LEVELUP", mon)
        -- engine/battle/experience.asm:209 (cp wPlayerMonNumber)
        if mon == self.player.mon then
          -- engine/battle/experience.asm:236-239
          self.player.badgeExtraBoosts = nil
          self.player.rawStats, self.player.hazeStatReset = nil, nil
          require("src.battle.Status").bakeOnRecalc(self, self.player)
          self.player.shownHP = mon.hp
          self.player.shownPx = Timing.hpBarPixels(mon.hp,
                                                   math.max(1, mon.stats.hp))
          self.player.drainFloor = nil
        end
      end)
      -- GrewLevelText: text_far, sound_level_up, text_end (experience.asm:
      -- WaitForSoundToFinish releases (experience.asm:243-249)
      self:sayNextAutoWaitSfx(self:romLine("_GrewLevelText", name, lv),
        function() return require("src.core.Sound").play(game.data, "Level_Up") end)
      self:uiNext(function()
        return StatBox.new(game, mon)
      end)
      for _, moveId in ipairs(Experience.movesLearnedAt(
          self.data.pokemon[mon.species], lv)) do
        self:learnMove(mon, moveId)
      end
    end
  end
  -- battle.exp_award: the participant/EXP.ALL split, factored out so a
  -- mod can replace it wholesale (e.g. a flat undivided share to every
  -- non-fainted party mon) without re-deriving participants/alive.
  -- ctx.applyShare(mon, split, announce) is the same helper vanilla uses.
  local function vanillaExpAward(ctx)
    -- with EXP.ALL, participants split half the exp and the other half
    -- is divided among the whole party (engine/battle/experience.asm)
    local expAll = (self.game.save.inventory.EXP_ALL or 0) > 0
    for _, mon in ipairs(ctx.alive) do
      ctx.applyShare(mon, ctx.participants * (expAll and 2 or 1), true)
    end
    if expAll then
      -- the second GainExperience pass sets the gain flags for the WHOLE
      -- party, so DivideExpDataByNumMonsGainingExp divides the already
      -- halved-and-participant-divided exp again by the party count, and
      -- .partyMonLoop still skips fainted mons (core.asm:818-858 +
      -- experience.asm:9-13); each mon gets its own GainedText with the
      -- "with EXP.ALL," tail (wBoostExpByExpAll) -- pokered prints no
      -- summary line
      for _, mon in ipairs(playerParty) do
        if mon.hp > 0 then
          ctx.applyShare(mon, math.max(1, ctx.participants) * #playerParty * 2, "expAll")
        end
      end
    end
  end
  local awardCtx = { battle = self, participants = participants, alive = alive,
                      applyShare = applyShare }
  if Runtime.wantsHook("battle.exp_award") then
    Runtime.call("battle.exp_award", vanillaExpAward, awardCtx)
  else
    vanillaExpAward(awardCtx)
  end
  self.participants = {}
end

function BattleState:enemyMonFainted()
  self:awardExp()
  -- Doble debilitamiento: el blackout ya decidido manda sobre el premio.
  if self.result == "lose" then return end

  if self.kind == "trainer" then
    -- EnemySendOutFirstMon / AnyEnemyPokemonAliveCheck (core.asm): scan
    -- the whole enemy party for the first mon with HP left.  Blindly
    -- doing enemyIndex+1 softlocks after an AI switch (Agatha): a later
    -- slot can already be fainted, so the empty-HP mon comes out, the
    -- FIGHT menu returns, and executeAction no-ops on target.hp <= 0.
    local nextIndex
    for i, mon in ipairs(self.enemyParty) do
      if mon.hp > 0 then
        nextIndex = i
        break
      end
    end
    if nextIndex then
      self.enemyIndex = nextIndex
      -- EnemySendOutFirstMon (core.asm:1366-1443): SHIFT offers a free
      -- switch when party count > 1, the active mon is alive, and the
      -- battle-style bit is clear.  pokered counts party slots (not
      -- remaining HP); SET / single-mon / fainted active skip the prompt.
      local nextMon = self.enemyParty[self.enemyIndex]
      local nextName = nextMon.nickname or self.data.pokemon[nextMon.species].name
      local style = self:battleStyle()
      local partyCount = #self:playerPartyView()
      -- ReplaceFaintedEnemyMon (core.asm:892-896): DrawEnemyPokeballs puts the
      -- foe's party ball row -- and the HUD chrome PlaceEnemyHUDTiles lays
      -- down under it (draw_hud_pokeball_gfx.asm:9-11, 33-45, 134-141) -- into
      -- the block FaintEnemyPokemon just cleared, after the exp text and
      -- BEFORE the next send-out.  It survives EnemySendOutFirstMon's
      -- SlideTrainerPicOffScreen (core.asm:1308-1310, 8 steps x DelayFrames 2)
      -- so SET style gets the brief flash, and stays up through the whole
      -- SHIFT prompt below (#283).
      self:act(function() self.showEnemyBalls = true end)
      table.insert(self.queue, { wait = 16 })
      -- SwitchPlayerMon runs AFTER TrainerSentOutText (core.asm:1436-1443)
      local shiftSwitchMon = nil
      if style ~= "set" and partyCount > 1 and self.player.mon.hp > 0 then
        -- _TrainerAboutToUseText (data/text/text_2.asm): "X is" / "about to
        -- use" then a CONT to the nick, not a fresh box -- the box scrolls
        -- "X is" off so "about to use" stays above the name, instead of the
        -- page ending on a bare nick (#565).  Then para "Will PLAYER" /
        -- "change POKéMON?" with YES/NO.
        --
        -- _TrainerAboutToUseText combines both \f-paged, but unlike
        -- _ItemUseBallText00's say()+say() merge above, this is say()+
        -- sayChoice(): tried merging into one romText/sayChoice call and
        -- confirmed via tests/engine/trainer_shift_prompt_bug565.lua that
        -- the battle queue's own \f handling (not TextBox.lua's) does not
        -- page a sayChoice string the same way -- left as two calls.
        -- engine/battle/core.asm:1378
        local aboutToUse = romPages(self:romLine("_TrainerAboutToUseText",
          self.trainer.name, nextName, self.game.save.player.name))
        self:say(aboutToUse[1])
        -- EnemySendOutFirstMon .next9/.next8 (core.asm:1390-1409) and
        -- HasMonFainted's NoWillText (core.asm:1473-1488)
        self:sayChoice(
          aboutToUse[2],
          function(yes)
            if not yes then return end
            local game = self.game
            local shiftOpts, reopenShift
            reopenShift = function(text)
              table.insert(self.queue, 1, { ui = function()
                return self:buildScreen("PartyMenu", shiftOpts)
              end })
              table.insert(self.queue, 1, { text = text })
            end
            shiftOpts = {
              battle = self,
              party = self:playerPartyView(),
              forceSwitch = true,
              keepOpen = true,
              onSwitch = function(mon, menu)
                local refusal
                if mon == self.player.mon then
                  refusal = self:romLine("_AlreadyOutText", self.player.name)
                elseif mon.hp <= 0 then
                  refusal = self:romLine("_NoWillText")
                end
                if refusal then
                  if menu then menu:refuse(refusal) else reopenShift(refusal) end
                  return
                end
                if menu then menu:close() end
                shiftSwitchMon = mon
              end,
            }
            Screens.push(game, "PartyMenu", shiftOpts)
          end, { box = Theme.trainerSwitchBox })
      end
      self:act(function()
        local previous = self.enemy
        self.enemy = makeBattler(self.data, self.enemyParty[self.enemyIndex], false)
        -- EnemySendOutFirstMon (core.asm:1359-1363): the fresh foe's HP is the
        -- new wLastSwitchInEnemyMonHP baseline RetreatMon measures from
        self.lastSwitchInEnemyHP = self.enemy.mon.hp
        -- EnemySendOutFirstMon (core.asm:1314-1315): clears player's trap
        clearTrapping(self.player)
        self:syncSides()
        Runtime.emit("battle.battler_switched", {
          battle = self, side = self.sides[2], battler = self.enemy,
          previous = previous,
        })
        self.aiUses = self:aiUsesFor()
        markSeen(self.game, self.enemy.mon.species)
        -- EnemySendOutFirstMon .next4 (core.asm:1413-1417): ClearSprites and
        -- the 4x11 ClearScreenArea take the ball row away with the rest of
        -- the enemy HUD block, right before TrainerSentOutText (#283)
        self.showEnemyBalls = nil
        self:markParticipant()
        -- EnemySendOutFirstMon (core.asm:1413-1435): the enemy HUD area
        -- clears, TrainerSentOutText prints, THEN the pic appears
        -- (AnimateSendingOutMon) with the cry; no POOF -- that animation
        -- belongs to the player-side SendOutMon (core.asm:1757-1762)
        self.enemySendingOut = true
        -- La fila de envío fotografía al entrante: sin evento, la foto
        -- presentada conserva el estado del debilitado (veneno heredado).
        self:sayNextAuto(self:romLine("_TrainerSentOutText",
          self.trainer.name, self.enemy.name), nil,
          TurnEvent.of("send_out", self.enemy))
        self:actNext(function()
          self.enemySendingOut = false
          self:startGrowIn(self.enemy)
          self:queueEnemySendOutCry(false)
        end)
      end)
      -- SwitchPlayerMon after the enemy is out (core.asm:1436-1443)
      self:act(function()
        local mon = shiftSwitchMon
        if not mon then return end
        -- SwitchPlayerMon (core.asm:2419-2423): RetreatMon, the 50-frame
        -- hold, AnimateRetreatingPlayerMon, then the recall and the send-out
        self.nextInsert = 0
        self:sayNextAuto(self:withdrawText(self.player.name),
                         Timing.SWITCH_PLAYER_MON,
                         TurnEvent.of("recall", self.player))
        self:queueRetreatAnim()
        self:actNext(function()
          local previous = self.player
          self.player = makeBattler(self.data, mon, true, self.game.save)
          clearTrapping(self.enemy)
          self:syncSides()
          Runtime.emit("battle.battler_switched", {
            battle = self, side = self.sides[1],
            battler = self.player, previous = previous,
          })
          -- Taking the SHIFT offer ZEROES wPartyGainExpFlags and
          -- wPartyFoughtCurrentEnemyFlags before jumping to SwitchPlayerMon
          -- (EnemySendOutFirstMon tail, core.asm:1436-1443), and SwitchPlayerMon
          -- then FLAG_SETs only the mon coming in (core.asm:2424-2433).  Without
          -- the reset the mon that was out when the enemy fainted -- marked by
          -- the send-out act above, which mirrors EnemySendOut's own re-flag
          -- (core.asm:1276-1289) -- stayed a participant, so the exp divisor in
          -- enemyMonFainted counted two mons and the switch-in earned half the
          -- next KO (#275).  Voluntary switches (resolveSwitch) and post-faint
          -- replacements (openReplacementMenu) must NOT do this: pokered's
          -- party-menu SwitchPlayerMon keeps the outgoing mon flagged, which is
          -- the deliberate exp-share, and a fainted mon is already dropped by
          -- onFaint mirroring RemoveFaintedPlayerMon (core.asm:1002-1007).
          self.participants = {}
          self:markParticipant()
          self.nextInsert = 0
          sendOutMonCursors(self)
          self.sendingOut = true
          self:sayNextAuto(self:sendOutText(self.player.name), nil,
            TurnEvent.of("send_out", self.player))
          self:queueSendOutAnim(false)
        end)
      end)
      return
    end
    local prize = (self.trainer.baseMoney or 0) * self.enemy.mon.level
    self.game.save.money = self.game.save.money + prize
    -- TrainerBattleVictory (core.asm:915-949) in order: EndLowHealthAlarm
    -- and the victory theme, TrainerDefeatedText, ScrollTrainerPicAfterBattle
    -- (the beaten trainer scrolls back in from the right, one column every 4
    -- frames, resting two tiles right of the battle slot), DelayFrames 40,
    -- PrintEndBattleText -- the trainer's OWN loss line, on the battle
    -- screen -- and only then MoneyForWinningText.  Every row rides the
    -- *Next inserters so it keeps that order behind the running queue item;
    -- the plain act() the pic used to ride appended to the END of the queue,
    -- which is why the trainer only flashed up for a frame or two as the
    -- battle popped and the loss line had to be printed by the overworld
    -- afterwards, stranding any evolution between two cuts (#282).
    -- endBattleText is filled in by whoever started the battle
    -- (OverworldState:engageTrainer in src/world/OverworldController.lua);
    -- scripted battles that print their own follow-up leave it nil.
    self:actNext(function() self:playVictoryMusic() end)
    -- _TrainerDefeatedText: "<PLAYER> defeated\nTRAINER!"
    self:sayNext(self:romLine("_TrainerDefeatedText", self.game.save.player.name,
                                             self.trainer.name))
    self:actNext(function()
      self.showEnemyTrainer = self.trainerPic ~= nil
      if self.showEnemyTrainer then self:slidePic("foe", 64, 16, 2) end
    end)
    -- the 24-frame scroll-in plus the DelayFrames 40 that follows it
    self.nextInsert = (self.nextInsert or 0) + 1
    table.insert(self.queue, self.nextInsert, { wait = 64 })
    if self.endBattleText then
      -- PrintEndBattleText prints one text box; a `para` (\f) inside it
      -- starts a fresh page, which is a message row of its own here (five
      -- EndBattleTexts carry one, e.g. _Route9Youngster1EndBattleText)
      -- TrainerEndBattleText (home/trainers.asm) prints _TrainerNameText
      -- (wNameBuffer then ": ", data/text/text_1.asm) and only then the
      -- saved pointer, so the loss line opens with the trainer class tag on
      -- its first line (RIVAL1/2/3 tag with the rival's name:
      -- TrainerNamePointers aims those entries at wTrainerName).  The tag
      -- prints once, so a `para` page carries no second copy (#566).
      local tag = self.trainer and self.trainer.name
      -- scripts/PewterGym.asm:156-159
      local sfx = self.endBattleSound
      local sfxPage = self.endBattleSoundPage or 1
      local shown = 0
      local data = self.data
      for page in (self.endBattleText .. "\f"):gmatch("(.-)\f") do
        if page ~= "" then
          shown = shown + 1
          local line = tag and (tag .. ": " .. page) or page
          if sfx and shown >= sfxPage then
            local id = sfx
            self:sayNextWaitSfx(line, function()
              return require("src.core.Sound").play(data, id)
            end)
            sfx = nil
          else
            self:sayNext(line)
          end
          tag = nil
        end
      end
    end
    self:sayNext(self:romLine("_MoneyForWinningText", self.game.save.player.name, prize))
  end
  self.result = "win"
  self.afterQueue = "finish"
end

-- Queue the learn-a-move flow (auto if a slot is free, else the forget UI)
function BattleState:learnMove(mon, moveId)
  local mdef = self.data.moves[moveId]
  if not mdef then return end
  for _, mv in ipairs(mon.moves) do
    if mv.id == moveId then return end
  end
  if #mon.moves < 4 then
    table.insert(mon.moves, { id = moveId, pp = mdef.pp })
    require("src.world.PikachuFollower")
      .onMoveLearned(self.game.save, mon, moveId)
    Runtime.emit("pokemon.move_learned", { mon = mon, moveId = moveId })
    -- engine/pokemon/learn_move.asm:93
    self:sayNextWaitSfx(self:romLine("_LearnedMove1Text", mon.nickname or self.data.pokemon[mon.species].name,
                                            mdef.name), function()
      return require("src.core.Sound").play(self.data, "Level_Up")
    end)
    return
  end
  -- the "trying to learn" preamble lives inside MoveLearnMenu:enter;
  -- ordered insert so multi-level gains keep each level's checks
  -- between its own stat box and the next "grew to level" text
  self:uiNext(function()
    return self:buildScreen("MoveLearnMenu", mon, moveId, function(learned)
      local name = mon.nickname or self.data.pokemon[mon.species].name
      self:holdPage(learned
        and self:romLine("_LearnedMove1Text", name, mdef.name)
        or self:romLine("_DidNotLearnText", name, mdef.name))
    end, "Level_Up")
  end)
end

-- engine/pokemon/learn_move.asm:87-95
function BattleState:holdPage(text)
  local lines = {}
  for chunk in (require("src.render.TextBox").strip(text) .. "\n"):gmatch("([^\n\v]*)[\n\v]") do
    lines[#lines + 1] = Font.encode(chunk)
  end
  self.shown = {}
  for i = math.max(1, #lines - 1), #lines do self.shown[#self.shown + 1] = lines[i] end
  self.current, self.msgHold, self.msgPrompt, self.msgWaiting = nil, true, nil, nil
end

-- Map the battle was fought on (overworld wins; save.player.map is fallback).
function BattleState.currentMapId(self)
  local game = self.game
  local ow = game and game.overworld
  if ow and ow.map then return ow.map.id end
  local player = game and game.save and game.save.player
  return player and player.map
end

-- pret HandlePlayerBlackOut: OPP_RIVAL1 in OAKS_LAB prints Rival1WinText
-- and returns without blacking out.  OaksLabRivalEndBattleScript then heals.
function BattleState.isOaksLabStarterRival(self)
  return self.oppClass == "OPP_RIVAL1"
    and BattleState.currentMapId(self) == "OAKS_LAB"
end

function BattleState:playerMonFainted()
  local nextMon = Party.firstHealthy(self:playerPartyView())
  -- Being out of useable POKéMON blacks you out even when the battle was
  -- already decided in our favour.  A double faint -- our last mon dying
  -- to residual damage on the turn it lands the KO -- used to hit the
  -- "battle is decided" guard below and return with result = "win", so
  -- afterBattle never took the lose branch: no revive, no warp to the
  -- heal point, and the player was left standing on the map with a party
  -- at 0 HP.  Nothing recovers from that state (every later encounter
  -- aborts with "no healthy party"), and it is not reachable in pokered:
  -- HandlePlayerMonFainted runs the player-side check on its own, so
  -- losing your last mon always blacks you out whatever the enemy did.
  -- Exception: the Oak's Lab starter rival (HandlePlayerBlackOut).
  if not nextMon and self.result ~= "lose" then
    if self.oppClass == "OPP_RIVAL1" then
      -- HandlePlayerBlackOut (core.asm:1139-1146): ClearScreenArea, the pic
      -- scroll-in and DelayFrames 40 all run before Rival1WinText (#1721)
      self:actNext(function()
        self.showEnemyTrainer = self.trainerPic ~= nil
        if self.showEnemyTrainer then self:slidePic("foe", 64, 16, 2) end
      end)
      self.nextInsert = (self.nextInsert or 0) + 1
      table.insert(self.queue, self.nextInsert, { wait = 64 })
      local TextBox = require("src.render.TextBox")
      self:sayNext(TextBox.substitute(self.game, self:romLine("_Rival1WinText")))
    end
    -- Oak's Lab starter rival: Rival1WinText only (no blackout lines).
    -- Any other wipe, including Route 22 RIVAL1, still blacks out.
    if not BattleState.isOaksLabStarterRival(self) then
      -- HandlePlayerBlackOut (core.asm:1150-1159): SET_PAL_BATTLE_BLACK runs
      -- BEFORE PlayerBlackedOutText2, so the enemy pic and both HP bars are
      -- already dark under the blackout lines (#292).  The Oak's Lab starter
      -- rival returns one line above that call and never darkens.  Set here
      -- rather than queued: this whole function already runs from a queued
      -- act after "<mon> fainted!" was dismissed, which is where the palette
      -- command sits.  (The Route 22 RIVAL1 wipe darkens one box early, over
      -- Rival1WinText, which pokered prints just before the same command.)
      self.blackedOut = true
      -- engine/battle/core.asm:1153
      local playerName = self.game.save.player.name
      for _, page in ipairs(romPages(self:romLine("_PlayerBlackedOutText2", playerName, playerName))) do
        self:sayNext(page)
      end
    end
    self.result = "lose"
    self.afterQueue = "finish"
    return
  end
  if self.result then return end -- double faint: the battle is decided
  -- DoUseNextMonDialogue (core.asm:1052-1078): only WILD battles ask
  -- "Use next POKéMON?"; NO goes through the run check with party slot
  -- 1's speed, and a failed run still forces the party menu.  Trainer
  -- battles go straight to the party menu (the menu-phase guard).
  if self.kind ~= "wild" then return end
  local game = self.game
  -- engine/battle/core.asm:1052-1078
  self:sayChoice(self:romLine("_UseNextMonText"),
    function(yes)
      if yes then return end -- the menu-phase guard opens the party menu
      local pSpd = (game.save.party[1].stats or { speed = 0 }).speed or 0
      if self:runRoll(pSpd, TurnOrder.effectiveSpeed(self.enemy)) then
        require("src.core.Sound").play(self.data, "Run")
        self:say(self:romLine("_GotAwayText"))
        self.result = "run"
        self.playerRan = true
        self.afterQueue = "finish"
      else
        self:say(self:romLine("_CantEscapeText"))
      end
    end, { box = require("src.ui.Theme").useNextMonBox })
end

-- ChooseNextMon (core.asm:1086-1128): the battle party menu; a fainted
-- pick re-prompts (via the menu-phase guard), a healthy pick is sent
-- out with no free enemy move.
function BattleState:openReplacementMenu()
  local game = self.game
  self.phase = "messages"
  self.afterQueue = "menu"
  self:ui(function()
    return self:buildScreen("PartyMenu", {
      battle = self,
      party = self:playerPartyView(),
      -- ChooseNextMon: pick immediately (no SWITCH/STATS/CANCEL)
      forceSwitch = true,
      keepOpen = true,
      onSwitch = function(mon, menu)
        -- core.asm:1473-1488
        if mon.hp <= 0 then
          if menu then
            menu:refuse(self:romLine("_NoWillText"))
          else
            self:say(self:romLine("_NoWillText"))
          end
          return -- the menu-phase guard reopens the menu
        end
        if menu then menu:close() end
        self:restoreMimicked(self.player)
        local previous = self.player
        self.player = makeBattler(self.data, mon, true,
                                  self.kind ~= "link" and game.save or nil)
        clearTrapping(self.enemy) -- SendOutMon clears foe trap
        self:syncSides()
        Runtime.emit("battle.battler_switched", {
          battle = self, side = self.sides[1], battler = self.player,
          previous = previous,
        })
        self:markParticipant()
        self.nextInsert = 0
        sendOutMonCursors(self)
        self.sendingOut = true
        self:sayNextAuto(self:sendOutText(self.player.name), nil,
          TurnEvent.of("send_out", self.player))
        self:queueSendOutAnim(false)
      end,
    })
  end)
end

-- ---------------------------------------------------------------------
end

return M
