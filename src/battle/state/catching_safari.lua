-- Módulo de Zona Safari, huida, lanzamiento de Poké Balls y almacenamiento para BattleState.
local Font = require("src.render.Font")
local Party = require("src.pokemon.Party")
local Runtime = require("src.mods.Runtime")
local Screens = require("src.ui.Screens")
local Timing = require("src.core.Timing")
local TurnEvent = require("src.battle.TurnEvent")
local TurnOrder = require("src.battle.TurnOrder")

local M = {}

function M.install(BattleState, S)
  local displayName = S.displayName
  local stampOT = S.stampOT
  local markOwned = S.markOwned
  local startPicKind = S.startPicKind
  local shownHP = S.shownHP
  local prefixEnemy = S.prefixEnemy

-- BAIT halves the working catch rate and raises the bait factor by 1-5
-- (zeroing the escape factor); ROCK doubles the catch rate and raises
-- the escape factor by 1-5 (zeroing bait) -- ItemUseBait/ItemUseRock,
-- engine/items/item_effects.asm.
function BattleState:safariAction(choice)
  self.phase = "messages"
  self.afterQueue = "menu"
  local st = self.safari
  local playerName = self.game.save.player.name

  if choice == "run" then
    require("src.core.Sound").play(self.data, "Run")
    self:say(self:romLine("_GotAwayText"), TurnEvent.of("flee", self.player))
    self.result = "run"
    self.playerRan = true
    self.afterQueue = "finish"
    return
  end

  if choice == "ball" then
    if require("src.inventory.ItemEffects").ballBoxFull(self.game.save, self) then
      -- engine/battle/core.asm:171-173
      self:say(self.data.text._BoxFullCannotThrowBallText)
      return
    end
    st.balls = st.balls - 1
    -- engine/items/item_effects.asm:146-147
    self:sayAuto(require("src.inventory.ItemEffects").itemUseLine(self.data, self.game.save,
                                                     self.data.items.SAFARI_BALL.name))
    self:act(function()
      self.lastBall = "SAFARI_BALL"
      local caught, shakes = self:catchAttempt("SAFARI_BALL", self.safariCatchRate)
      Runtime.emit("battle.ball_thrown", {
        battle = self, ball = "SAFARI_BALL", caught = caught, shakes = shakes,
      })
      -- SAFARI_BALL is neither POKE nor GREAT, so TossBallAnimation
      -- lands on the ULTRATOSS arc (no flicker: SAFARI_BALL is $08,
      -- above DoBallTossSpecialEffects's <= ULTRA_BALL check)
      self:ballChain(self:tossAnimFor("SAFARI_BALL"), caught, shakes, "SAFARI_BALL")
      if caught then
        -- ItemUseBallText05: text_far, sound_caught_mon, text_promptbutton --
        -- the fanfare follows the caught text and holds the prompt
        self:sayNextWaitSfx(self:caughtText(),
          function() return require("src.core.Sound").play(self.data, "Caught_Mon") end)
        -- same ItemUseBall .captured flow as a regular ball
        self:act(function() self:storeCaughtMon() end)
      else
        self:sayNext(self:ballMissMessage(shakes))
        self:act(function() self:safariEnemyTurn() end)
      end
    end)
    return
  end

  if choice == "bait" then
    -- engine/items/item_effects.asm:1434
    self:sayAuto(self:romLine("_ThrewBaitText", playerName))
    self.safariCatchRate = math.floor(self.safariCatchRate / 2)
    self.baitFactor = math.min(255, self.baitFactor + self.rng(1, 5))
    self.escapeFactor = 0
  else -- rock
    self:sayAuto(self:romLine("_ThrewRockText", playerName))
    self.safariCatchRate = math.min(255, self.safariCatchRate * 2)
    self.escapeFactor = math.min(255, self.escapeFactor + self.rng(1, 5))
    self.baitFactor = 0
  end
  -- engine/items/item_effects.asm:1479
  table.insert(self.queue, { anim = choice == "bait" and "BAIT_ANIM" or "ROCK_ANIM",
                             attackerIsPlayer = true, animDelayed = true })
  table.insert(self.queue, { wait = 70 })
  self:act(function() self:safariEnemyTurn() end)
end

-- Per-turn factor decay (PrintSafariZoneBattleText,
-- engine/battle/safari_zone.asm: when the escape factor runs out the
-- catch rate resets) then the flee check (engine/battle/core.asm:
-- b = 2*speed, quartered while eating, doubled while angry; the mon
-- flees when speed > 127 or rand(0,255) < b).
function BattleState:safariEnemyTurn()
  if self.baitFactor > 0 then
    self.baitFactor = self.baitFactor - 1
    self:sayNext(self:romLine("_SafariZoneEatingText", self.enemy.name))
  elseif self.escapeFactor > 0 then
    self.escapeFactor = self.escapeFactor - 1
    if self.escapeFactor == 0 then
      self.safariCatchRate = self.enemy.def.catchRate
    end
    self:sayNext(self:romLine("_SafariZoneAngryText", self.enemy.name))
  end
  self:act(function()
    local speed = self.enemy.curStats.speed % 256
    local fled = speed > 127
    local b = (speed * 2) % 256
    if not fled then
      if self.baitFactor > 0 then
        b = math.floor(b / 4)
      end
      if self.escapeFactor > 0 then
        b = math.min(255, b * 2)
      end
      fled = self.rng(0, 255) < b
    end
    if fled then
      self:sayNext(self:romLine("_WildRanText", self.enemy.name),
        TurnEvent.of("flee", self.enemy))
      self:actNext(function()
        require("src.core.Sound").play(self.data, "Run")
        startPicKind(self:picFxFor(self.enemy), "slideOff")
      end)
      self.nextInsert = (self.nextInsert or 0) + 1
      table.insert(self.queue, self.nextInsert, { wait = 24 })
      self.result = "run"
      self.afterQueue = "finish"
    end
  end)
end

-- ---------------------------------------------------------------------
-- run / items / party
-- ---------------------------------------------------------------------

-- Gen 1 escape formula (engine/battle/core.asm TryRunningFromBattle),
-- shared by the RUN menu choice and the faint dialogue's NO branch;
-- counts a run attempt each call.  Hooked as battle.run.
function BattleState:runRoll(pSpd, eSpd)
  self.runAttempts = (self.runAttempts or 0) + 1
  if Runtime.wantsHook("battle.run") then
    local battle = self
    return Runtime.call("battle.run", function(c)
      return battle:runRollVanilla(c.pSpd, c.eSpd)
    end, { battle = self, pSpd = pSpd, eSpd = eSpd,
           attempts = self.runAttempts, rng = self.rng })
  end
  return self:runRollVanilla(pSpd, eSpd)
end

function BattleState:runRollVanilla(pSpd, eSpd)
  if self.ghost then
    return true -- IsGhostBattle -> always escapes
  end
  if pSpd >= eSpd then return true end
  local b = math.floor(eSpd / 4) % 256
  if b == 0 then
    return true -- divisor of zero auto-escapes
  end
  local x = math.floor(pSpd * 32 / b)
  -- +30 per PREVIOUS attempt, escape on 8-bit overflow or on
  -- rand <= x (the original's jr nc keeps the equal case)
  x = x + 30 * (self.runAttempts - 1)
  return x >= 256 or self.rng(0, 255) <= x
end

-- Gen 1 escape formula (engine/battle/core.asm TryRunningFromBattle)
function BattleState:tryRun()
  self.phase = "messages"
  self.afterQueue = "menu"
  if self.kind == "trainer" then
    -- _NoRunningText is three lines in a two-line box, so the third arrives
    -- on a \v scroll (ContText: ▼ then a button press) rather than a \n.
    -- Spelling it with three \n dropped "trainer battle!" and handed the
    -- menu straight back (#239).
    self:say(self:romLine("_NoRunningText"))
    return
  end
  -- modified in-battle speeds (stat stages + paralysis), like the
  -- wBattleMonSpeed the original hands to TryRunningFromBattle
  local escaped = self:runRoll(TurnOrder.effectiveSpeed(self.player),
                               TurnOrder.effectiveSpeed(self.enemy))
  if escaped then
    require("src.core.Sound").play(self.data, "Run")
    self:say(self:romLine("_GotAwayText"), TurnEvent.of("flee", self.player))
    self.result = "run"
    self.playerRan = true
    self.afterQueue = "finish"
  else
    self:say(self:romLine("_CantEscapeText"))
    self:act(function()
      self:executeAction(self.enemy, self.player, self:enemyAction())
    end)
    -- a failed escape loses the turn (core.asm:1572): the player's
    -- residual still ticks, same as an item turn
    self:queueResidual(self.player, self.enemy)
    self:act(function() self:endOfTurn() end)
  end
end

function BattleState:openItems()
  self.phase = "messages"
  self.afterQueue = "menu"
  self:ui(function()
    return self:buildScreen("BagMenu", { battle = self })
  end)
end

-- called by BagMenu after an item is used in battle (consumes the turn)
function BattleState:itemUsed(messages, opts)
  -- bag cures clear mon.status before the message UI; refresh the HUD
  -- once control returns (pokered DrawHUDsAndHPBars after item use)
  self:syncShownStatus()
  -- engine/battle/core.asm:2280
  local barShown = opts and opts.barShown
  if barShown then
    for _, b in ipairs({ self.player, self.enemy }) do
      if b and b.shownHP then
        b.shownHP = b.mon.hp
        b.shownPx = Timing.hpBarPixels(b.mon.hp, math.max(1, b.mon.stats.hp))
      end
    end
  end
  if opts and opts.anim then
    table.insert(self.queue, { anim = opts.anim, attackerIsPlayer = true })
  end
  for _, m in ipairs(messages or {}) do self:say(m) end
  if not barShown then
    table.insert(self.queue, { drain = true })
  end
  self:act(function()
    self:executeAction(self.enemy, self.player, self:enemyAction())
  end)
  -- the item spends the player's move, but its residual still ticks:
  -- ExecutePlayerMove rets early on wActionResultOrTookBattleTurn and
  -- MainInBattleLoop calls HandlePoisonBurnLeechSeed anyway
  -- (core.asm:3086-3088, 3275-3279)
  self:queueResidual(self.player, self.enemy)
  self:act(function() self:endOfTurn() end)
end

-- data/text/text_6.asm:29-35
function BattleState:caughtText()
  return self:romLine("_ItemUseBallText05",
    self.enemy.name)
end

-- Wobble messages by shake count (ItemUseBallText01..04)
function BattleState:ballMissMessage(shakes)
  if shakes == 0 then
    return self:romLine("_ItemUseBallText01")
  elseif shakes == 1 then
    return self:romLine("_ItemUseBallText02")
  elseif shakes == 2 then
    return (self:romLine("_ItemUseBallText03"):gsub("%s+$", ""))
  end
  return self:romLine("_ItemUseBallText04")
end

-- ------- battle rules a mode may own
--
-- Two decisions the OPTION screen and the cart make for the player that a
-- game mode may want to make instead: whether a faint offers a free switch,
-- and whether a catch asks for a nickname.  Each is a hook around the vanilla
-- answer, so a mode can force it without touching the player's saved
-- preference and without the player being able to change it mid-match.
--
-- The vanilla links are file-locals so an empty chain allocates no closure.

local function styleFromOptions(battle)
  return tostring(((battle.game.save or {}).options or {}).battleStyle or "shift")
    :lower()
end

local function alwaysAsk() return true end

-- "shift" or "set" for this battle.  battle.style wraps the OPTION row: a
-- mod returns "set" or "shift"; anything else reads as the vanilla answer.
function BattleState:battleStyle()
  if not Runtime.wantsHook("battle.style") then return styleFromOptions(self) end
  local style = Runtime.call("battle.style", styleFromOptions, self)
  if style == "set" then return "set" end
  if style == "shift" then return "shift" end
  return styleFromOptions(self)
end

-- AskName for a catch (AddPartyMon / SendNewMonToBox).  Vanilla queues the
-- yes/no prompt.  catch.nickname may answer for the player: false keeps the
-- species name and shows nothing; a string is the nickname, shown nothing;
-- anything else asks as usual.  Returns whether a prompt was queued.
--
-- The same verdict a script gift already takes from pokemon.before_give's
-- gift.nickname, for the other way a Pokemon joins the party.
function BattleState:offerNickname(mon, displayName)
  if Runtime.wantsHook("catch.nickname") then
    local verdict = Runtime.call("catch.nickname", alwaysAsk, mon,
      { battle = self, name = displayName, game = self.game })
    if verdict == false then return false end
    if type(verdict) == "string" then
      verdict = require("src.core.TextClip").clip(verdict, 10, Font.split)
      if #verdict > 0 then mon.nickname = verdict end
      return false
    end
  end
  self:uiNext(function() return self:askNicknameUI(mon, displayName) end)
  return true
end

-- AskName (engine/menus/naming_screen.asm): ClearSprites, wild field blank,
-- PrintText, YES/NO while text stays (TextBox opts.choice). Shared by party
-- AddPartyMon and SendNewMonToBox (#172).
function BattleState:askNicknameUI(mon, displayName)
  local game = self.game
  self.lockedBall = nil
  self.blankForAskName = true
  local TextBox = require("src.render.TextBox")
  local text = self:romLine("_DoYouWantToNicknameText", displayName):gsub("\t", "\n")
  return TextBox.new(game, text, nil, {
    choice = function(yes)
      self.blankForAskName = false
      if not yes then return end
      pcall(Screens.push, game, "NamingScreen", {
        title = self:romLine("NicknameTextString"), maxLen = 10, mon = mon,
        onDone = function(name)
          if name and #name > 0 then mon.nickname = name end
        end,
      })
    end,
  })
end

-- The caught mon joins the party or a PC box (ItemUseBall .captured,
-- item_effects.asm:518-566): the caught text, then for a NEW species
-- "New POKéDEX data will be added" + the dex entry page, then
-- AddPartyMon or SendNewMonToBox (both call AskName), then the PC
-- transfer text when the party was full.
-- Where a caught mon goes when the party has no room for it (RFC 0018):
-- "box", as AddPartyMon falling through to SendNewMonToBox always did, or
-- "mod" when the catch.party_full hook claims it -- a game mode that has
-- done away with storage hands the decision to the player instead of
-- laundering the catch through a PC it has locked.  A method rather than
-- an inline read, so a mod or a compatibility shim can tell a seam engine
-- from a stock one by name.
function BattleState:partyFullDestination(mon)
  if not Runtime.wantsHook("catch.party_full") then return "box" end
  local claimed = Runtime.call("catch.party_full", function() return false end,
    { battle = self, mon = mon, name = self.enemy and self.enemy.name,
      game = self.game })
  if claimed then return "mod" end
  return "box"
end

function BattleState:storeCaughtMon()
  -- ItemUseBall reloads the caught mon via LoadEnemyMonData
  -- (item_effects.asm:472-501), regenerating its move list from the
  -- base data -- a Mimic'd slot never leaves the battle with it
  self:restoreMimicked(self.enemy)
  -- battle.catch_exp: vanilla catches never grant exp; a mod can flip
  -- this to true to pay out the same award a faint would have.
  if Runtime.wantsHook("battle.catch_exp")
     and Runtime.call("battle.catch_exp", function() return false end, { battle = self }) then
    self:awardExp()
  end
  local game = self.game
  local dex = game.save.pokedex
  local species = self.enemy.mon.species
  local isNew = dex ~= nil and not dex.owned[species]
  local destination = "party"
  markOwned(game, species)
  stampOT(game.save, self.enemy.mon)
  if isNew then
    -- _ItemUseBallText06 + ShowPokedexData: text_far, sound_dex_page_added,
    -- text_promptbutton (item_effects.asm:624-629), so the fanfare follows
    -- the box rather than firing when the dex bit is set
    self:sayNextWaitSfx(
      self:romLine("_ItemUseBallText06", self.enemy.name),
      function() return require("src.core.Sound").play(self.data, "Dex_Page_Added") end)
    self:uiNext(function()
      return self:buildScreen("DexEntryMenu", species)
    end)
    -- engine/menus/pokedex.asm:581-582
    self:actNext(function() self.fieldCleared = true end)
  end
  -- engine/items/item_effects.asm:564
  if require("src.core.GameVersion").isYellow() then
    game.save.pikachuEmotionModifier = 1
    game.save.pikachuMood = 0x85
  end
  local function askCaughtNickname()
    self:offerNickname(self.enemy.mon, self.enemy.name)
  end
  if Party.add(game.save.party, self.enemy.mon) then
    askCaughtNickname()
  else
    destination = self:partyFullDestination(self.enemy.mon)
    if destination == "box" then
      -- engine/items/item_effects.asm:2649
      table.insert(require("src.pokemon.Boxes").active(game.save), self.enemy.mon)
      askCaughtNickname()
      -- engine/items/item_effects.asm:561-566
      -- data/text/text_6.asm:37-38
      local function transferText()
        local metBill = game.save.flags and game.save.flags.EVENT_MET_BILL
        return self:romLine(
          metBill and "_ItemUseBallText07" or "_ItemUseBallText08",
          self.enemy.mon.nickname or self.enemy.name)
      end
      local transferRow
      self:actNext(function() transferRow.text = transferText() end)
      self:sayNext(transferText())
      transferRow = self.queue[self.nextInsert]
    end
  end
  Runtime.emit("pokemon.caught", {
    battle = self, mon = self.enemy.mon, species = species, isNew = isNew,
    ball = self.lastBall, destination = destination, game = game,
  })
  self.result = "caught"
  self.afterQueue = "finish"
end

-- TossBallAnimation (engine/battle/animations.asm:2582): the tier's toss
-- anim, then wPokeBallAnimData's upper-nybble count of .PokeBallAnimations
-- entries -- POOF+HIDEPIC+SHAKE for a capture ($43), all five (plus a
-- reappearing POOF+SHOWPIC) for a breakout ($6x); a clean miss ($20)
-- stops after the poof, so the mon never hides
function BattleState:ballChain(tossAnim, caught, shakes, ball)
  self:animNext(tossAnim, true, nil, ball)
  self:animNext("POOF_ANIM", true)
  if not caught and shakes == 0 then return end
  self:animNext("HIDEPIC_ANIM", true)
  self:animNext("SHAKE_ANIM", true, shakes)
  if not caught then
    self:animNext("POOF_ANIM", true)
    self:animNext("SHOWPIC_ANIM", true)
    return
  end
  -- on a capture the $43 chain simply ends after SHAKE_ANIM
  -- (TossBallAnimation returns): the GB leaves the resting closed ball
  -- in OAM, so it stays on screen through the caught text
  self:actNext(function()
    self.lockedBall = self.animPlayer and self.animPlayer:finalSprites() or nil
  end)
end

-- TossBallAnimation picks the toss arc from the ball record's tossAnim;
-- an unknown ball keeps the wCurItem mapping: POKE->TOSS,
-- GREAT->GREATTOSS, everything else (ULTRA/MASTER/SAFARI...)->ULTRATOSS
function BattleState:tossAnimFor(ball)
  local def = self:ballDef(ball)
  if def and def.tossAnim then return def.tossAnim end
  return ball == "POKE_BALL" and "TOSS_ANIM"
         or ball == "GREAT_BALL" and "GREATTOSS_ANIM"
         or "ULTRATOSS_ANIM"
end

-- the Master/Ultra OBJ-palette flicker, from the ball record
function BattleState:ballFlicker(ball)
  local def = self:ballDef(ball)
  return (def and def.flicker) or false
end

-- called by BagMenu when a ball is thrown
function BattleState:throwBall(ball)
  if require("src.inventory.ItemEffects").ballBoxFull(self.game.save, self) then
    -- engine/items/item_effects.asm:2309-2311
    self.phase = "messages"
    self.afterQueue = "menu"
    self:say(self.data.text._BoxFullCannotThrowBallText)
    return false
  end
  -- ItemUseBall branches to ThrowBallAtTrainerMon on wIsInBattle != 1
  -- (item_effects.asm:109-113) BEFORE it reaches `ld hl, ItemUseText00 /
  -- call PrintText` (:146-147), so a trainer battle never shows the
  -- "<PLAYER> used <ITEM>!" line (#291).  Safari and the old man demo are
  -- still wIsInBattle == 1, and this port models both as kind == "wild".
  if self.kind == "wild" then
    self:sayAuto(require("src.inventory.ItemEffects").itemUseLine(self.data, self.game.save,
                                                     self.data.items[ball].name))
  end
  self:act(function()
    if self.kind ~= "wild" then
      -- ThrowBallAtTrainerMon (item_effects.asm:2292-2303) still animates the
      -- toss: MoveAnimation routes TOSS_ANIM to TossBallAnimation, which takes
      -- its .BlockBall branch in a trainer battle (animations.asm:2582-2585,
      -- 2629-2637) -- the plain TOSS arc whatever the ball tier, then
      -- SFX_FAINT_THUD and BLOCKBALL_ANIM, and only then the two texts.  The
      -- ball still counts as used: UseItem_ sets
      -- wActionResultOrTookBattleTurn = 1 (item_effects.asm:1-3) and this path
      -- never clears it, so UseBagItem does not fall back to the bag
      -- (core.asm:2257-2259) and the turn is spent -- the foe moves (#291).
      local t = self.data.text
      self:animNext("TOSS_ANIM", true, nil, ball)
      self:actNext(function()
        require("src.core.Sound").play(self.data, "Faint_Thud")
      end)
      self:animNext("BLOCKBALL_ANIM", true)
      self:sayNext(t._ThrowBallAtTrainerMonText1
                   or self:romLine("_ThrowBallAtTrainerMonText1"))
      self:sayNext(t._ThrowBallAtTrainerMonText2
                   or self:romLine("_ThrowBallAtTrainerMonText2"))
      self:act(function()
        self:executeAction(self.enemy, self.player, self:enemyAction())
      end)
      -- a thrown ball spends the turn like an item: the player's residual
      -- still ticks (core.asm:3275-3279)
      self:queueResidual(self.player, self.enemy)
      self:act(function() self:endOfTurn() end)
      return
    end
    if self.ghost or self.noCatch then
      -- ItemUseBall's can't-be-caught path (item_effects.asm:149-153):
      -- the ball is thrown (TossBallAnimation still picks the arc from
      -- wCurItem, so a Master/Ultra toss keeps its flicker), dodged
      -- ($10 anim data, no wobbles), and the turn is spent like any
      -- failed throw.  battle.noCatch is the .notOldManBattle half of the
      -- same check (item_effects.asm:166-175): the POKEMON_TOWER_6F
      -- RESTLESS SOUL dodges balls even once the scope has revealed it,
      -- so it is not a ghost battle any more (#444)
      self:animNext(self:tossAnimFor(ball), true, nil, ball)
      -- _ItemUseBallText00 is one label for both lines, \f-paged.  Unlike
      -- TextBox.new() (which splits \f itself), the battle queue's own
      -- startMessage() only splits on \n/\v -- confirmed live: the \f
      -- landed mid-line and the second sentence overflowed off the box
      -- instead of starting a fresh page.  Resolve the label once, then
      -- split it the same way TextBox.lua does and queue one sayNext per
      -- page, so the two ROM sentences still render as two pages.
      local dodgeText = self:romLine("_ItemUseBallText00")
      for page in (dodgeText .. "\f"):gmatch("(.-)\f") do
        self:sayNext(page)
      end
      self:act(function()
        self:executeAction(self.enemy, self.player, self:enemyAction())
      end)
      -- a thrown ball spends the turn like an item: the player's residual
      -- still ticks (core.asm:3275-3279)
      self:queueResidual(self.player, self.enemy)
      self:act(function() self:endOfTurn() end)
      return
    end
    self.lastBall = ball
    local caught, shakes = self:catchAttempt(ball)
    Runtime.emit("battle.ball_thrown", {
      battle = self, ball = ball, caught = caught, shakes = shakes,
    })
    -- ItemUseBall's 20-frame beat, then the toss chain for the outcome
    self.nextInsert = (self.nextInsert or 0) + 1
    table.insert(self.queue, self.nextInsert, { wait = 20 })
    self:ballChain(self:tossAnimFor(ball), caught, shakes, ball)
    if caught then
      -- ItemUseBallText05 carries sound_caught_mon (item_effects.asm:
      -- 608-614): text_far, sound_caught_mon, text_promptbutton -- the
      -- fanfare follows the caught message and holds the prompt
      self:sayNextWaitSfx(self:caughtText(),
        function() return require("src.core.Sound").play(self.data, "Caught_Mon") end)
      self:act(function() self:storeCaughtMon() end)
    else
      self:sayNext(self:ballMissMessage(shakes))
      self:act(function()
        self:executeAction(self.enemy, self.player, self:enemyAction())
      end)
      -- a thrown ball spends the turn like an item: the player's residual
      -- still ticks (core.asm:3275-3279)
      self:queueResidual(self.player, self.enemy)
      self:act(function() self:endOfTurn() end)
    end
  end)
end
end

return M
