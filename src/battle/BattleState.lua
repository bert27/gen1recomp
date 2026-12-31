-- The battle state: wild and trainer battles driven entirely by generated
-- data (species, moves, type chart, trainer parties, encounter tables).
--
-- Flow: intro -> menu (FIGHT/PKMN/ITEM/RUN) -> move select -> turn
-- resolution (a queue of messages/actions/UI pushes) -> back to menu,
-- until one side is out, then finish.  Pops itself and calls
-- onFinish("win"|"lose"|"run"|"caught").
--
-- The Gen 1 move-effect pipeline (multi-hit, charge, trapping, thrash,
-- bide, recharge, confusion, screens, substitute, transform, ...) is
-- ported from engine/battle/core.asm; see docs/behavior-porting-notes.md.

local Assets = require("src.render.Assets")
local Catching = require("src.battle.Catching")
local Damage = require("src.battle.Damage")
local EffectRegistry = require("src.battle.EffectRegistry")
local Experience = require("src.battle.Experience")
local Font = require("src.render.Font")
local LevelDisplay = require("src.ui.LevelDisplay")
local Logger = require("src.core.Logger")
local MoveEffects = require("src.battle.MoveEffects")
local Party = require("src.pokemon.Party")
local Pokemon = require("src.pokemon.Pokemon")
local Runtime = require("src.mods.Runtime")
local BattleSafety = require("src.battle.BattleSafety")
local Screens = require("src.ui.Screens")
local Status = require("src.battle.Status")
local Theme = require("src.ui.Theme")
local Timing = require("src.core.Timing")
local TrainerAI = require("src.battle.TrainerAI")
local TurnEvent = require("src.battle.TurnEvent")
local TurnOrder = require("src.battle.TurnOrder")
local TypeChart = require("src.battle.TypeChart")
local UIVisibility = require("src.battle.UIVisibility")
local RomText = require("src.core.RomText")
local Strings = require("src.core.Strings")
local WideBattle = require("src.battle.WideBattle")

local Chrome2
do
  local ok, v = pcall(require, "src.ui.gen2.Chrome")
  Chrome2 = ok and v or nil
end

local romText = RomText

local function romTexts(...)
  local parts = { ... }
  for i = 1, #parts do parts[i] = parts[i]:gsub("{DONE}$", "") end
  return table.concat(parts)
end

local function romPages(text)
  local pages = {}
  for page in (text .. "\f"):gmatch("(.-)\f") do pages[#pages + 1] = page end
  return pages
end

local BattleState = {}
BattleState.__index = BattleState
BattleState.isOpaque = true
BattleState.isBattleState = true

-- Category identity for per-category GAME SPEED (RFC 0007), the same
-- style OverworldController.isOverworld already uses. Every battle --
-- wild, trainer, link, safari, the old-man demo -- is this metatable, so
-- Game.speedCategoryInStack needs no special-casing beyond this one flag.
BattleState.isBattle = true

function BattleState:romLine(label, ...)
  return romText(self.data, label, nil, ...)
end

-- Letterbox voids around the 160x144 battle canvas fill white so the
-- window reads as one continuous battle screen (no black bars).
BattleState.letterboxWhite = true

-- A battle is a self-contained SCREEN, not the window.  The overworld's
-- dialogue box docks to the window edge on purpose (Renderer:setUIAnchor) --
-- a box floating in the middle of a zoomed-out map reads as detached.  A
-- battle is the opposite: pokered draws its text box and YES/NO in the same
-- 160x144 tilemap as the HUD, and pulling them out to the window edge splits
-- the composition in two -- the caught-mon nickname prompt lands a whole
-- letterbox below the white field it is supposed to be printed on.  Anchors
-- are held off for as long as a battle is in the stack.
BattleState.holdsUIAnchors = true

-- BATTLE LAYOUT: the classic 160x144 arrangement, or the widescreen one on
-- a 304x144 surface (src/battle/WideBattle.lua).  Only the composition
-- differs; every battler, queue and animation below is shared.  Menus and
-- prompts pushed during a wide battle keep its wide canvas, while drawing
-- their classic 160px UI centred within it (Game:draw).
function BattleState:isWideBattleLayout()
  local options = self.game and self.game.save and self.game.save.options
  return options and options.battleLayout == "wide" or false
end

function BattleState:wideLayout()
  return self:isWideBattleLayout()
end

-- BATTLE SIZE: "fixed" keeps the classic integer-scaled letterbox (a GB pixel
-- is a whole number of screen pixels, and the battle is the same size at any
-- zoom); "fill" scales the battle surface to the window instead, so it fills
-- vertically.  Filling means a fractional scale, so pixels stop being evenly
-- sized -- that is the trade, which is why it is a setting rather than a
-- change.  Only the battle surface is affected; the overworld is unchanged.
function BattleState:wantsFillScale()
  local options = self.game and self.game.save and self.game.save.options
  return options and options.battleFit == "fill" or false
end

-- EXTENDED HUD configurations are admitted one at a time after their own
-- placement and screenshot review.  FIXED supports the three authored battle
-- backgrounds; FILL uses one adaptive presentation stored as WHITE: stock
-- battles retain the paper field required by Gen 1 back sprites, while arena
-- providers may replace it with their own scene.  Only the HUD moves to window
-- space.
function BattleState:extendedHUD()
  local options = self.game and self.game.save and self.game.save.options
  local bg = options and self:bgMode()
  return self:wideLayout()
     and options and options.battleHud == "extended"
     and ((options.battleFit == "fixed"
           and (bg == "world" or bg == "white" or bg == "black"))
       or (options.battleFit == "fill" and bg == "white"))
end

function BattleState:extendedWorldHUD()
  local options = self.game and self.game.save and self.game.save.options
  return self:extendedHUD() and options
     and options.battleFit == "fixed" and self:bgMode() == "world"
end

function BattleState:extendedBlackHUD()
  local options = self.game and self.game.save and self.game.save.options
  return self:extendedHUD() and options and self:bgMode() == "black"
end

-- BATTLE BG: what fills the screen AROUND the battle -- the letterbox voids
-- that grow as the window gets bigger or the view is zoomed out.  The battle
-- screen itself is untouched: it keeps its white paper field in every mode.
--
--   "white"  the display mode's paper shade (the classic look)
--   "black"  plain black bars
--   "world"  the frozen overworld, dimmed
--
-- "world" works by making the battle NON-opaque: StateStack:visibleBase then
-- finds the overworld below it and Game:draw keeps drawing the map, so the
-- voids show it instead of a flat clear.  The battle still paints its own
-- opaque 160x144 field over the top, so only the surround changes.
function BattleState:bgMode()
  local options = self.game and self.game.save and self.game.save.options
  if options and self:wideLayout() and options.battleFit == "fill"
     and options.battleHud == "extended" then
    return "white"
  end
  local mode = options and options.battleBg
  if mode == "black" or mode == "world" then return mode end
  return "white"
end

-- Resume a semantic checkpoint directly at the command menu. Unlike enter(),
-- this deliberately does not replay the battle transition, intro queues,
-- cries, happiness changes, or battle-start events.
function BattleState:resumeCheckpoint()
  self.isOpaque = self:bgMode() ~= "world"
  require("src.core.Music").playBattle(self.data,
    self.musicKind or self:computeMusicKind())
end

-- How far to dim the overworld behind a "world" background, 0..1.  Enough
-- that the battle reads as the foreground rather than competing with a fully
-- lit map behind it.
BattleState.BG_WORLD_DIM = 0.55

-- Renderer:setUISize asks the top state for its surface before anything draws
function BattleState:uiSize()
  if self:wideLayout() then return WideBattle.WIDTH, WideBattle.HEIGHT end
  return 160, 144
end

-- Battle colors itself per-pixel (species pics + HP bar tints), so the
-- SGB whole-screen remap must not run over it.  The wide layout still
-- needs a zone list of its own: the invented 160x144 one would leave its
-- extra columns unremapped in the forced-mono modes (WideBattle.zones).
function BattleState:sgbPalettes()
  if self:wideLayout() then return WideBattle.zones() end
  return nil
end

function BattleState:bottomUIVisible()
  return UIVisibility.bottomVisible(self, true)
end

function BattleState:statusHUDVisible()
  if not Runtime.wantsHook("battle.status_hud_visible") then return true end
  return Runtime.call("battle.status_hud_visible", function() return true end,
                      self) ~= false
end

function BattleState:caughtMarkerVisible()
  local dex = self.game and self.game.save and self.game.save.pokedex
  if not self.enemy or (self.kind ~= "wild" and self.kind ~= "safari")
      or not (dex and dex.owned and dex.owned[self.enemy.mon.species]) then
    return false
  end
  if not Runtime.wantsHook("battle.caught_marker_visible") then return false end
  return Runtime.call("battle.caught_marker_visible",
                      function() return false end, self) == true
end

function BattleState:catchChance(ball, rateOverride)
  if Runtime.wantsHook("catch.rate") then return nil end
  return Catching.chance(ball, self.enemy.mon, self.enemy.def, rateOverride,
    { ballDef = self:ballDef(ball), statuses = self.data.statuses,
      battle = self })
end

function BattleState:moveGridNavigation()
  if self:wideLayout() then return true end
  if not Runtime.wantsHook("battle.move_grid_navigation") then return false end
  return Runtime.call("battle.move_grid_navigation", function() return false end,
                      self) == true
end

local Rulesets = {
  gen1_faithful = require("src.battle.rulesets.gen1_faithful"),
  modern_clean = require("src.battle.rulesets.modern_clean"),
}

-- the Poké Ball toss chain (TossBallAnimation) plays even with battle
-- animations off: PlayMoveAnimation jumps to it before checking wOptions
local BALL_ANIMS = {
  TOSS_ANIM = true, GREATTOSS_ANIM = true, ULTRATOSS_ANIM = true,
  BLOCKBALL_ANIM = true, POOF_ANIM = true, HIDEPIC_ANIM = true,
  SHAKE_ANIM = true, SHOWPIC_ANIM = true,
}

-- engine/battle/effects.asm:552
local ENEMY_STAT_DOWN_MISS = {
  ATTACK_DOWN1_EFFECT = true, DEFENSE_DOWN1_EFFECT = true,
  DEFENSE_DOWN2_EFFECT = true, SPEED_DOWN1_EFFECT = true,
  ACCURACY_DOWN1_EFFECT = true,
}


-- Submódulos de BattleState (contexto compartido)
local StateShared = { BALL_ANIMS = BALL_ANIMS, Chrome2 = Chrome2,
  romTexts = romTexts, romPages = romPages }
require("src.battle.state.media").install(BattleState, StateShared)
local WEAK_KEYS = StateShared.WEAK_KEYS
local imagePadBottom = StateShared.imagePadBottom
local imagePadLeft = StateShared.imagePadLeft
local imageBackCrop = StateShared.imageBackCrop
local BACK_PIC_CROP = StateShared.BACK_PIC_CROP
local getImage = StateShared.getImage
local monPalette = StateShared.monPalette
local objPicPalette = StateShared.objPicPalette
local objPic = StateShared.objPic
local namedPalette = StateShared.namedPalette
local imagePathOf = StateShared.imagePathOf

-- Gen 1 trainer Pokémon have fixed DVs (engine/battle/core.asm);
-- constants.trainerDvs overrides, this is the imported-cache fallback
local TRAINER_DVS = { attack = 9, defense = 8, speed = 8, special = 8, hp = 8 }

-- engine/battle/effects.asm:1032-1054
local CHARGE_TEXT = {
  FLY = "_FlewUpHighText",
  DIG = "_DugAHoleText",
  RAZOR_WIND = "_MadeWhirlwindText",
  SOLARBEAM = "_TookInSunlightText",
  SKULL_BASH = "_LoweredItsHeadText",
  SKY_ATTACK = "_SkyAttackGlowingText",
}

-- home/text.asm:185
local function displayName(battle, b)
  return b.isPlayer and b.name or battle:romLine("EnemyText") .. b.name
end

local function prefixEnemy(battle, msg, battler)
  if battler.isPlayer then return msg end
  local s = msg:find(battler.name, 1, true)
  if not s then return msg end
  return msg:sub(1, s - 1) .. displayName(battle, battler)
      .. msg:sub(s + #battler.name)
end

-- Level-up stats window (PrintStatsBox .LevelUpStatsBox: box (9,2)
-- 11x10 over the battle, dismissed with A/B)
local StatBox = {}
StatBox.__index = StatBox

-- ../pokered/engine/items/item_effects.asm:1403-1411
function StatBox.new(game, mon, onDone, keepOpen)
  return setmetatable({ game = game, mon = mon, onDone = onDone,
                        keepOpen = keepOpen or nil }, StatBox)
end

function StatBox:update()
  local input = self.game.input
  if input:wasPressed("a") or input:wasPressed("b") then
    if not self.keepOpen then self.game.stack:pop() end
    if self.onDone then self.onDone() end
  end
end

function StatBox:draw()
  Font.drawBox(9, 2, 11, 10)
  love.graphics.setColor(0, 0, 0, 1)
  local s = self.mon.stats
  local values = { s.attack, s.defense, s.speed, s.special }
  -- engine/pokemon/status_screen.asm:283-287
  local i = 0
  for label in RomText(self.game.data, "PrintStatsBox.StatsText", nil):gmatch("[^\n]+") do
    i = i + 1
    Font.draw(label, 88, 24 + (i - 1) * 16)
    Font.draw(("%3d"):format(values[i]), 128, 32 + (i - 1) * 16)
  end
  love.graphics.setColor(1, 1, 1, 1)
end

-- ---------------------------------------------------------------------
-- construction
-- ---------------------------------------------------------------------

local function makeBattler(data, mon, isPlayer, save)
  local def = data.pokemon[mon.species]
  require("src.pokemon.Stats").ensure(def, mon)
  local badgeBoosts = data.constants and data.constants.badgeBoosts
  local badges = nil
  if isPlayer and save then
    -- Gen 1 badge stat boosts (x9/8); the badge set follows the merged
    -- badgeBoosts rows so a retuned list changes what gets baked in
    badges = {}
    for _, row in ipairs(badgeBoosts or Damage.BADGE_BOOSTS) do
      if save.inventory[row.badge] then badges[row.badge] = true end
    end
  end
  return {
    mon = mon,
    def = def,
    name = mon.nickname or def.name,
    isPlayer = isPlayer,
    badges = badges,
    -- merged registry views consumed by the pure battle modules
    badgeBoosts = badgeBoosts,
    statuses = data.statuses,
    shownHP = mon.hp, -- the HP the bar displays (UpdateHPBar drain)
    -- the bar's own length in GetHPBarLength pixels; it trails shownHP
    -- because UpdateHPBar_AnimateHPBar slides it one pixel at a time
    shownPx = Timing.hpBarPixels(mon.hp, math.max(1, mon.stats.hp)),
    -- HUD status label (DrawHUDsAndHPBars); mon.status can land mid-move
    -- while the tilemap still shows the prior condition until the next
    -- post-action HUD refresh (core.asm after Execute*Move)
    shownStatus = mon.status,
    sleepTurns = mon.status == "SLP" and mon.sleepTurns or nil, -- engine/battle/core.asm:3331
    stages = {},
    -- volatile state; Transform/Conversion/Mimic override the cur* fields
    curStats = mon.stats,
    curTypes = def.types,
    curMoves = mon.moves,
    sprite = (function()
      local Sprites = require("src.pokemon.Sprites")
      local path, tc = Sprites.path(data, mon.species,
        isPlayer and "back" or "front",
        { mon = mon, kind = "battle" })
      return getImage(path, monPalette(data, mon.species), tc)
    end)(),
  }
end

-- LinkBattle builds clamped copies with save=nil (no badge boosts); wild
-- and trainer constructors pass the live save for the player side.
BattleState.makeBattler = makeBattler

-- The battle pic for `species` on the given side (back pic for the
-- player side, front pic for the enemy side), tinted PAL_GRAYMON --
-- the same path makeBattler uses, but forced gray -- since this is only
-- ever used for a Transformed mon's swapped-in pic (transform.asm:31-53
-- AnimationTransformMon; the SGB color comes from DeterminePaletteID,
-- which forces PAL_GRAYMON for a Transformed mon rather than the copied
-- species' own palette).
function BattleState:speciesSprite(species, isPlayerSide)
  local def = self.data.pokemon[species]
  if not def then return nil end
  local Sprites = require("src.pokemon.Sprites")
  local path, tc = Sprites.path(self.data, species,
    isPlayerSide and "back" or "front", { kind = "battle" })
  local PaletteFX = require("src.render.PaletteFX")
  local colors = PaletteFX.monPal(self.data, species, true)
  local name = "GRAYMON"
  if PaletteFX.usesGbcPack() then name = "redpp:GRAYMON" end
  return getImage(path,
                  colors and { name = name, colors = colors } or nil,
                  tc)
end

local function markSeen(game, species)
  local dex = game.save.pokedex
  if dex then dex.seen[species] = true end
end

-- newly obtained mons carry the player's OT name/ID (status screen)
local function stampOT(save, mon)
  save.player.id = save.player.id or require("src.core.SaveData").rollTrainerId()
  mon.ot = mon.ot or save.player.name
  -- engine/battle/experience.asm:69
  if not mon.traded then mon.otId = mon.otId or save.player.id end
end
BattleState.stampOT = stampOT

local function markOwned(game, species)
  local dex = game.save.pokedex
  if dex then
    dex.seen[species] = true
    dex.owned[species] = true
  end
end
BattleState.markOwned = markOwned
BattleState.StatBox = StatBox -- the level-up stat window (PrintStatsBox)

local function newBattle(game)
  local self = setmetatable({}, BattleState)
  self.game = game
  -- InitBattleVariables (engine/battle/init_battle_variables.asm) zeroes
  -- wPartyAndBillsPCSavedMenuItem, so entering a battle drops the party
  -- cursor the field menu has been carrying (src/ui/PartyMenu.lua). #768
  game.partyMenuSavedIndex = nil
  -- the same run covers wBagSavedMenuItem, and wListScrollOffset follows it
  -- (init_battle_variables.asm:7-12) #1732
  game.bagSavedMenuItem, game.bagListScrollOffset = nil, nil
  self.data = game.data
  -- ruleset from the merged registry (the requires above are the same
  -- records on a mod-free boot); an unknown save value falls back to the
  -- default with a notice instead of silently switching behavior
  local rulesets = game.data.rulesets or Rulesets
  local selected = game.save.options and game.save.options.ruleset
  local fallback = (game.data.constants and game.data.constants.defaultRuleset)
                   or "gen1_faithful"
  local ruleset = selected and rulesets[selected]
  if selected and not ruleset then
    Logger.warn("unknown ruleset %s; using %s", tostring(selected), fallback)
  end
  self.ruleset = ruleset or rulesets[fallback] or Rulesets.gen1_faithful
  self.rng = function(a, b) return love.math.random(a, b) end
  -- side/field substrate: vanilla writes nothing here, but every battle
  -- carries the stable shape mods hang screens/hazards/tokens on
  self.sides = {
    { index = 1, battlers = {}, screens = {}, hazards = {}, tokens = {} },
    { index = 2, battlers = {}, screens = {}, hazards = {}, tokens = {} },
  }
  self.field = { weather = nil, tokens = {}, sides = self.sides }
  TypeChart.load(game.data)
  -- the subanimation player (data/battle_anims via battle_anims.lua)
  if game.data.battle_anims then
    local ok, AnimPlayer = pcall(require, "src.battle.AnimPlayer")
    if ok then
      self.animPlayer = AnimPlayer.new(game.data.battle_anims)
    end
  end
  self.queue = {}
  self.phase = "intro"
  self.menuIndex = 1
  self.moveIndex = 1
  self.playerMoveListIndex = 1
  self.frame = 0
  return self
end

local function scopedPlayerParty(game, indices)
  if indices == nil then return nil, nil end
  if type(indices) ~= "table" then
    Logger.warn("trainer battle party scope is not a table; using full party")
    return nil, nil
  end
  local count = #indices
  local keyCount = 0
  for key in pairs(indices) do
    keyCount = keyCount + 1
    if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > count then
      Logger.warn("trainer battle party scope is malformed; using full party")
      return nil, nil
    end
  end
  if count == 0 or keyCount ~= count then
    Logger.warn("trainer battle party scope is empty or sparse; using full party")
    return nil, nil
  end
  local party, normalized, seen = {}, {}, {}
  for i = 1, count do
    local index = indices[i]
    if type(index) ~= "number" or index % 1 ~= 0
        or not game.save.party[index] or seen[index] then
      Logger.warn("trainer battle party scope contains an invalid index; using full party")
      return nil, nil
    end
    seen[index] = true
    normalized[i] = index
    party[i] = game.save.party[index]
  end
  return party, normalized
end

function BattleState:playerPartyView()
  return self.playerParty or self.game.save.party
end

-- Queue the battle's first two cries on the chip audio worker while the
-- transition runs, so the entrance cries don't render on the frame they
-- play.  A no-op without a worker; playCry renders as before on a miss.
-- Then, in the order the battle needs them (the worker renders FIFO): both
-- leads' move sounds, the hit sounds, the rest of both parties' cries and the
-- generic battle SFX.
local BATTLE_SFX = {
  "Faint_Fall", "Faint_Thud", "Ball_Toss", "Ball_Poof", "Run",
  "Level_Up", "Caught_Mon",
}

local function prewarmLeadCries(Sound, data, leads)
  for _, mon in ipairs(leads) do pcall(Sound.prewarmCry, data, mon.species) end
end

local function prewarmCries(self)
  local Sound = package.loaded["src.core.Sound"]
  if not (Sound and Sound.prewarmCry) then return end
  local data = self.data
  local leads = {}
  for _, battler in ipairs({ self.enemy, self.player }) do
    local mon = battler and battler.mon
    if mon and mon.species then leads[#leads + 1] = mon end
  end
  local ChipAudio = package.loaded["src.core.ChipAudio"]
  if ChipAudio and ChipAudio.prewarmFront then
    pcall(ChipAudio.prewarmFront, prewarmLeadCries, Sound, data, leads)
  else
    prewarmLeadCries(Sound, data, leads)
  end
  local moves = data and data.moves
  for _, mon in ipairs(leads) do
    for _, move in ipairs(mon.moves or {}) do
      local mdef = moves and moves[type(move) == "table" and move.id or move]
      if mdef then pcall(Sound.prewarmMove, data, mdef.anim) end
    end
  end
  -- the hit sounds, as EffectRegistry plays them through Sound.playMove
  local hits = EffectRegistry.HIT_SOUNDS
  for _, kind in ipairs({ "neutral", "superEffective", "notVeryEffective" }) do
    pcall(Sound.prewarmMove, data, hits[kind])
  end
  for _, party in ipairs({ self.enemyParty or {}, self:playerPartyView() or {} }) do
    for _, mon in ipairs(party) do
      if type(mon) == "table" and mon.species then
        pcall(Sound.prewarmCry, data, mon.species)
      end
    end
  end
  for _, name in ipairs(BATTLE_SFX) do pcall(Sound.prewarmSfx, data, name) end
end
BattleState.prewarmCries = prewarmCries -- test hook

-- opts.hooked: rod encounter, announced with _HookedMonAttackedText
function BattleState.newWild(game, species, level, opts)
  local self = newBattle(game)
  self.kind = "wild"
  local playerMon = Party.firstHealthy(game.save.party)
  if not playerMon then
    Logger.warn("wild battle with no healthy party; skipping")
    self.dead = true
  else
    self.player = makeBattler(game.data, playerMon, true, game.save)
  end
  self.enemy = makeBattler(game.data, Pokemon.new(game.data, species, level), false)
  markSeen(game, species)
  if opts and opts.hooked then
    self.introText = self:romLine("_HookedMonAttackedText", self.enemy.name)
  else
    self.introText = self:romLine("_WildMonAppearedText", self.enemy.name)
  end
  prewarmCries(self)
  return self
end

-- data/trainers/special_moves.asm + read_trainer_party.asm: boss move
-- overrides, always written into the mon's THIRD move slot.
--   LoneMoves: the gym scripts write the gym number to wGymLeaderNo, so
--   these fire only for the leaders' gym battles (Giovanni: party 3);
--   the table's "index n" lands on the (n+1)-th party mon via AddNTimes.
--   TeamMoves: despite the "whole team" comment, the code writes only
--   wEnemyMon5Moves+2,  the FIFTH mon of each Elite Four member.
--   RIVAL3 (Champion): Pidgeot gets SKY ATTACK, the starter's final
--   form gets MEGA DRAIN / FIRE BLAST / BLIZZARD.
local LONE_MOVES = {
  OPP_BROCK = { 2, "BIDE" },
  OPP_MISTY = { 2, "BUBBLEBEAM" },
  OPP_LT_SURGE = { 3, "THUNDERBOLT" },
  OPP_ERIKA = { 3, "MEGA_DRAIN" },
  OPP_KOGA = { 4, "TOXIC" },
  OPP_SABRINA = { 4, "PSYWAVE" },
  OPP_BLAINE = { 4, "FIRE_BLAST" },
  OPP_GIOVANNI = { 5, "FISSURE", onlyParty = 3 },
}
local TEAM_MOVES = {
  OPP_LORELEI = "BLIZZARD", OPP_BRUNO = "FISSURE",
  OPP_AGATHA = "TOXIC", OPP_LANCE = "BARRIER",
}
local RIVAL_STARTER_MOVES = {
  VENUSAUR = "MEGA_DRAIN", CHARIZARD = "FIRE_BLAST", BLASTOISE = "BLIZZARD",
}

local function setThirdMove(data, mon, moveId)
  if not mon then return end
  local mdef = data.moves[moveId]
  local entry = { id = moveId, pp = mdef and mdef.pp or 0 }
  mon.moves[math.min(3, #mon.moves + 1)] = entry
end

local function applySpecialMoves(data, oppClass, partyIndex, party)
  -- pokeyellow engine/battle/read_trainer_party.asm:87
  if require("src.core.GameVersion").isYellow() then
    local trainer = data.trainers and data.trainers[oppClass]
    for _, entry in ipairs(trainer and trainer.specialMoves or {}) do
      if entry.party == partyIndex then
        for _, row in ipairs(entry.moves) do
          local mon = party[row.mon]
          if mon then
            local mdef = data.moves[row.move]
            mon.moves[math.min(row.slot, #mon.moves + 1)] =
              { id = row.move, pp = mdef and mdef.pp or 0 }
          end
        end
        return
      end
    end
    return
  end
  local lone = LONE_MOVES[oppClass]
  if lone and (not lone.onlyParty or lone.onlyParty == partyIndex) then
    setThirdMove(data, party[lone[1]], lone[2])
    return
  end
  local team = TEAM_MOVES[oppClass]
  if team then
    setThirdMove(data, party[5], team)
    return
  end
  if oppClass == "OPP_RIVAL3" then
    setThirdMove(data, party[1], "SKY_ATTACK")
    local starter = party[6]
    if starter and RIVAL_STARTER_MOVES[starter.species] then
      setThirdMove(data, starter, RIVAL_STARTER_MOVES[starter.species])
    end
  end
end

function BattleState.newTrainer(game, oppClass, partyIndex, opts)
  local self = newBattle(game)
  self.kind = "trainer"
  self.oppClass = oppClass
  -- the object_event trainer arg (roster index).  computeMusicKind keys
  -- data/scripts/victories.lua on class#party, so keep it on the battle (#782).
  self.partyIndex = partyIndex or 1
  self.playerParty, self.playerPartyIndices = scopedPlayerParty(game,
    type(opts) == "table" and opts.playerPartyIndices or nil)
  self.trainer = game.data.trainers[oppClass]
  assert(self.trainer, "unknown trainer class " .. tostring(oppClass))
  -- pret GetTrainerName_: RIVAL1/2/3 copy wRivalName into wTrainerName
  -- instead of TrainerNames ("RIVAL1" etc.).  Overlay so we don't mutate
  -- the shared data table.
  if oppClass == "OPP_RIVAL1" or oppClass == "OPP_RIVAL2"
     or oppClass == "OPP_RIVAL3" then
    local rivalName = (game.save.player and game.save.player.rival) or "BLUE"
    self.trainer = setmetatable({ name = rivalName }, { __index = self.trainer })
  end
  local personal = self.trainer.partyNames
    and self.trainer.partyNames[partyIndex or 1]
  if personal and personal ~= "" then
    self.trainer = setmetatable({ name = self.trainer.name .. " " .. personal,
      className = self.trainer.name, personalName = personal },
      { __index = self.trainer })
  end
  self.enemyAIMods = self.trainer.aiMods
  local partyDef = self.trainer.parties[partyIndex or 1]
  assert(partyDef, ("trainer %s has no party %s"):format(oppClass, tostring(partyIndex)))
  if Runtime.wantsHook("trainer.party") then
    partyDef = Runtime.call("trainer.party", function(_, _, party)
      return party
    end, oppClass, partyIndex or 1, partyDef) or partyDef
  end
  local trainerDvs = (game.data.constants and game.data.constants.trainerDvs)
                     or TRAINER_DVS
  self.enemyParty = {}
  for _, slot in ipairs(partyDef) do
    local mon = Pokemon.new(game.data, slot.species, slot.level)
    if type(slot.nickname) == "string" and slot.nickname ~= "" then
      local tenth = Font.split(slot.nickname)[10]
      mon.nickname = tenth and slot.nickname:sub(1, tenth.to) or slot.nickname
    end
    -- fixed trainer DVs, recomputed stats
    mon.dvs = trainerDvs
    mon.stats = require("src.pokemon.Stats").calc(game.data.pokemon[slot.species],
                                                  slot.level, trainerDvs)
    mon.hp = mon.stats.hp
    table.insert(self.enemyParty, mon)
  end
  applySpecialMoves(game.data, oppClass, partyIndex or 1, self.enemyParty)
  -- a party slot's own moves list wins over the legacy boss-move tables
  for i, slot in ipairs(partyDef) do
    local mon = self.enemyParty[i]
    if mon and slot.moves then
      mon.moves = {}
      for _, moveId in ipairs(slot.moves) do
        local mdef = game.data.moves[moveId]
        table.insert(mon.moves, { id = moveId, pp = mdef and mdef.pp or 0 })
      end
    end
  end
  self.enemyIndex = 1
  local playerMon = Party.firstHealthy(self:playerPartyView())
  if not playerMon then
    Logger.warn("trainer battle with no healthy party; skipping")
    self.dead = true
  else
    self.player = makeBattler(game.data, playerMon, true, game.save)
  end
  self.enemy = makeBattler(game.data, self.enemyParty[1], false)
  self.aiUses = self:aiUsesFor() -- wAICount, reset per enemy mon
  markSeen(game, self.enemyParty[1].species)
  -- SGB: the enemy-side battle palette while the trainer pic is up is
  -- MonsterPalettes[0] = PAL_MEWMON -- InitBattleCommon zeroes
  -- wEnemyMonSpecies2 before the intro's SET_PAL_BATTLE
  -- (engine/battle/core.asm:6682, engine/gfx/palettes.asm SetPal_Battle)
  self.trainerPic = BattleState.trainerSprite(
    game.data, self.trainer, oppClass, partyIndex)
  -- engine/battle/common_text.asm:86
  self.introText = self:romLine("_TrainerWantsToFightText", self.trainer.name)
  prewarmCries(self)
  return self
end

-- The disguise itself.  InitWildBattle .isGhost (engine/battle/core.asm)
-- swaps only the pic and the nick -- wEnemyMonSpecies2 still holds the real
-- species, so the SGB palette stays the disguised mon's.  ghostReal keeps
-- what LoadEnemyMonData puts back when the scope unveils.
local function disguiseAsGhost(self)
  self.ghostReal = { name = self.enemy.name, sprite = self.enemy.sprite }
  self.enemy.name = "GHOST"
  self.enemy.sprite = getImage("assets/generated/battle/front/ghost.png",
                               monPalette(self.data, self.enemy.mon.species))
  -- _EnemyAppearedText (data/text/text_2.asm:1251-1255) has no article
  self.introText = self:romLine("_EnemyAppearedText", self.enemy.name)
end

-- Pokémon Tower ghosts (engine/battle/core.asm): without the Silph Scope
-- the enemy is "GHOST", you're too scared to attack, and balls fail.
function BattleState:makeGhost()
  self.ghost = true
  disguiseAsGhost(self)
end

-- The RESTLESS SOUL with the SILPH SCOPE in the bag.  Mechanically this is
-- not a ghost battle at all -- IsGhostBattle (core.asm) returns false the
-- moment the scope is in the bag, so the mon attacks, is attacked and rolls
-- for flight normally -- but InitWildBattle still enters disguised: its
-- .isGhost branch fires on wCurOpponent == RESTLESS_SOUL as well.  Taking
-- the disguise off is PrintBeginningBattleText .isMarowak's job
-- (engine/battle/common_text.asm), which enter() queues through
-- queueScopeReveal (#492).
function BattleState:makeUnveiledGhost()
  self.scopeReveal = true
  disguiseAsGhost(self)
end

-- MarowakAnim (engine/battle/ghost_marowak_anim.asm) counted in frames: the
-- ghost pic is copied into OAM and flashed 8 times by xor-ing rOBP1 with
-- $80 (10 frames a side), the BG pic underneath is swapped to the RESTLESS
-- SOUL, rOBP1 is shifted left two bits every 10 frames until the ghost has
-- faded into the paper (3 shifts), and the Marowak copy fades back in the
-- same way (4 shifts).  Alpha over the paper is what those OBP shifts look
-- like on screen.
BattleState.GHOST_FLASH_FRAMES = 80
BattleState.GHOST_FADE_OUT_FRAMES = 30
BattleState.GHOST_FADE_IN_FRAMES = 40
BattleState.GHOST_REVEAL_FRAMES = 150

-- The rows .isMarowak prints over the disguise, after the "GHOST appeared!"
-- box enter() has already queued: the unveil line, MarowakAnim, then "Wild
-- MAROWAK appeared!" under the restored name.  The fall-through into
-- .playSFX at the end is the same SFX_TRAINER_APPEARED the port does not
-- play for trainer intros either, so it is left out here too.
function BattleState:queueScopeReveal()
  self:say(self:romLine("_UnveiledGhostText"))
  self:act(function()
    self.ghostReveal = { t = 0 }
    local ghostObj = objPic("assets/generated/battle/front/ghost.png")
    if ghostObj then self.enemy.sprite = ghostObj end
  end)
  table.insert(self.queue, { wait = BattleState.GHOST_REVEAL_FRAMES })
  self:say(self:romLine("_WildMonAppearedText",
                   self.ghostReal and self.ghostReal.name or self.enemy.name))
end

-- The old man's catch tutorial (BATTLE_TYPE_OLD_MAN,
-- engine/battle/core.asm DisplayBattleMenu .oldManName branch): no
-- player mon; the battle menu appears under the OLD MAN's name and a
-- scripted cursor hovers FIGHT, hops to ITEM and forces the item menu
-- (one POKé BALL x50).  Nothing is kept.
-- Yellow's Pallet intro (BATTLE_TYPE_PIKACHU) is the same simulated
-- script under .profOakName (pokeyellow core.asm:2117).
-- The throw catches everywhere except Yellow's FIRST Viridian training.
-- ItemUseBall's .oldManBattle branch checks EVENT_INITIAL_CATCH_TRAINING
-- and, when it is set, stores anim data $63 in place of the $43 capture
-- value -- three shakes, then a breakout (pokeyellow
-- engine/items/item_effects.asm).  Red/Blue's ItemUseBall has no such
-- branch and jumps straight to .captured, and Yellow's repeat "Watch
-- closely!" demo resets the event before its battle
-- (ViridianCityOldManStartCatchTrainingScript), so only the initial
-- tutorial passes failThrow -- it stands in for that event (#636).
function BattleState:makeOldManDemo(kind, failThrow)
  self.demo = true
  -- pokeyellow engine/battle/core.asm:2109-2121
  self.oakDemo = kind == "oak"
  self.demoName = self.data.text[self.oakDemo and "DisplayBattleMenu.profOakName"
    or "DisplayBattleMenu.oldManName"]
  self.demoFails = failThrow and true or false
  -- Yellow's Pallet intro runs this before the player owns any mon
  -- (BATTLE_TYPE_PIKACHU precedes the lab gift), so newWild flagged the
  -- battle dead for lack of a party.  The demo never sends out, draws, or
  -- acts with the player side; a hidden placeholder battler keeps the
  -- shared battle phases nil-safe.
  if not self.player then
    self.dead = false
    self.player = makeBattler(self.game.data,
      Pokemon.new(self.game.data, self.enemy.mon.species, 5), true)
  end
end

-- Safari Zone battles (engine/battle/core.asm safari sections +
-- engine/battle/safari_zone.asm): no player mon acts; the menu is
-- BALL / BAIT / ROCK / RUN.  state is save.safari ({balls, steps}).
function BattleState:makeSafari(state)
  self.safari = state
  self.safariCatchRate = self.enemy.def.catchRate
  self.baitFactor = 0
  self.escapeFactor = 0
end


require("src.battle.state.queue").install(BattleState, StateShared)
local shownHP = StateShared.shownHP

-- update / menus
-- ---------------------------------------------------------------------

-- PrintSendOutMonMessage (engine/battle/common_text.asm): the shout
-- scales with the enemy's remaining HP percentage, approximated as
-- curHP * 25 / (maxHP / 4): >=70 "Go!", 40-69 "Do it!", 10-39
-- "Get'm!", below 10 "The enemy's weak!  Get'm!".
function BattleState:sendOutText(name)
  local e = self.enemy and self.enemy.mon
  local pct = 100
  if e and e.hp > 0 then
    -- the same routine stamps wLastSwitchInEnemyMonHP
    -- (engine/battle/common_text.asm:105-110)
    self.lastSwitchInEnemyHP = e.hp
    if math.floor(e.stats.hp / 4) > 0 then
      pct = math.floor(e.hp * 25 / math.floor(e.stats.hp / 4))
    end
  end
  -- engine/battle/common_text.asm:127-165
  local label = pct >= 70 and "_GoText" or pct >= 40 and "_DoItText"
    or pct >= 10 and "_GetmText" or "_EnemysWeakText"
  return romTexts(self:romLine(label), self:romLine("_PlayerMon1Text", name))
end

-- RetreatMon / PlayerMon2Text (engine/battle/common_text.asm:167-243): the
-- adjective reads the enemy HP lost since this mon switched in
function BattleState:withdrawText(name)
  local e = self.enemy and self.enemy.mon
  local drop = 0
  if e and self.lastSwitchInEnemyHP and math.floor(e.stats.hp / 4) > 0 then
    drop = math.floor((self.lastSwitchInEnemyHP - e.hp) * 25
                      / math.floor(e.stats.hp / 4))
  end
  local word = ""
  if drop <= 0 then
    word = self:romLine("_EnoughText")
  elseif drop >= 70 then
    word = self:romLine("_GoodText")
  elseif drop >= 30 then
    word = self:romLine("_OKExclamationText")
  end
  return romTexts(self:romLine("_PlayerMon2Text", name), word,
                       self:romLine("_ComeBackText"))
end

-- The cry a mon makes as it takes the field.  Yellow does not run its
-- starter Pikachu through PlayCry at all: SendOutMon branches to
-- .starterPikachu (engine/battle/core.asm:1807-1817) and voices PCM
-- PikachuCry11, the short "Pika!", or PikachuCry37 when the Pikachu is
-- asleep (IsPlayerPikachuAsleepInParty); PrintBeginningBattleText does the
-- same for the BATTLE_TYPE_PIKACHU intro (engine/battle/common_text.asm:
-- 12-19).  Without a clip the bare playCry reached for clip 1, the long
function BattleState:playEntranceCry(battler)
  local mon = battler and battler.mon
  if not mon then return end
  return require("src.core.Sound").playCry(self.data, mon.species,
    mon.status == "SLP" and 37 or 11)
end

-- audio/play_battle_music.asm: gym leaders (wGymLeaderNo) get the
-- gym-leader theme, Lance does too, and the Champion (OPP_RIVAL3)
-- gets the final-battle theme
function BattleState:computeMusicKind()
  local isBoss = false
  if self.kind == "trainer" and self.oppClass then
    -- wGymLeaderNo is written only by the eight gym scripts
    -- (scripts/PewterGym.asm .. ViridianGym.asm), so the badge rosters in
    -- victories.lua are exactly the fights that set it.  The lookup must
    -- include the party index: a class-wide prefix match also caught
    -- Giovanni's Rocket Hideout (#1) and Silph Co (#2) battles, which never
    -- touch wGymLeaderNo and take MUSIC_TRAINER_BATTLE like any other
    -- trainer (#782).
    local victories = require("data.scripts.victories")
    local reward = victories[self.oppClass .. "#" .. tostring(self.partyIndex or 1)]
    isBoss = reward ~= nil and reward.badge ~= nil
  end
  -- init_battle.asm: challenging a gym leader (wGymLeaderNo, the badge
  -- fights only -- not Lance or the Champion) bumps the companion's
  -- happiness the moment the battle starts
  self.isGymLeader = isBoss
  if self.kind == "trainer" and self.trainer
     and self.trainer.id == "OPP_RIVAL3" then
    return "final"
  elseif isBoss or (self.trainer and self.trainer.id == "OPP_LANCE") then
    return "gym"
  elseif self.kind == "trainer" or self.kind == "link" then
    return "trainer"
  end
  return "wild"
end

-- a mod-set battle theme (trainers.battleTheme, else the wild species'
-- pokemon.battleTheme); nil for vanilla content (#782)
function BattleState:battleTheme()
  local trainer = self.trainer
  if trainer and trainer.battleTheme then return trainer.battleTheme end
  if self.kind == "wild" then
    local def = self.enemy and self.enemy.def
    if def and def.battleTheme then return def.battleTheme end
  end
  return nil
end

-- the battle-theme cue for this battle: the mod-set trainer battleTheme
-- when the class has one, else the kind default.  The single choke point
-- both the transition-wipe start (OverworldController:pushBattle) and
-- enter() route through, so a per-trainer override can't drift between
-- them.  self.musicKind is set by enter(); pushBattle runs before that,
-- so compute it here when absent.
function BattleState:playBattleTheme()
  require("src.core.Music").playBattle(self.data,
    self.musicKind or self:computeMusicKind(),
    self.trainer and self.trainer.id, self:battleTheme())
end

-- side tables mirror the singles battlers; called before every
-- battler-switch notification so sides[i].battlers[1] stays honest
function BattleState:syncSides()
  self.sides[1].battlers[1] = self.player
  self.sides[2].battlers[1] = self.enemy
end

function BattleState:sideOf(battler)
  return (battler and battler.isPlayer) and self.sides[1] or self.sides[2]
end

-- battle.started's kind verb: the mutated ghost/safari/oldman variants
-- override the constructor's wild/trainer/link
function BattleState:battleKind()
  if self.ghost then return "ghost" end
  if self.safari then return "safari" end
  if self.demo then return "oldman" end
  return self.kind
end

function BattleState:enter()
  -- Out of useable POKéMON before the battle even starts.  pokered does not
  -- skip the battle: .checkAnyPartyAlive (engine/battle/core.asm:158-162)
  -- runs right after the intro and jumps to HandlePlayerBlackOut, so the
  -- player blacks out and afterBattle's "lose" path revives the party at the
  -- last heal point.  Handing the map back with a 0 HP party instead bricked
  -- the save: every later encounter aborted here too and sighted trainers
  -- re-engaged forever (#425).  self.dead alone is not the test --
  -- makeOldManDemo and LinkBattle install a player battler after the
  -- constructor flagged the battle dead.
  if self.dead and not self.player then
    local name = self.game.save.player.name
    self.result = "lose"
    self.game.stack:pop()
    require("src.core.Music").restoreMap(self.data)
    Runtime.emit("battle.ended", { battle = self, result = "lose", skipped = true })
    local onFinish = self.onFinish
    local function blackedOut()
      if onFinish then onFinish("lose") end
    end
    -- the Oak's Lab starter rival returns above PlayerBlackedOutText2 and
    -- afterBattle keeps the player in the lab, so print nothing there
    if BattleState.isOaksLabStarterRival(self) then return blackedOut() end
    -- _PlayerBlackedOutText2 (data/text/text_2.asm:896): the two paragraphs
    -- playerMonFainted queues on the battle screen; there is no battle
    -- screen to queue them on here, so they print over the map.
    self.game.stack:push(require("src.render.TextBox").new(self.game,
      self:romLine("_PlayerBlackedOutText2", name, name),
      blackedOut))
    return
  end
  self.musicKind = self:computeMusicKind()
  if self.isGymLeader then
    require("src.world.PikachuFollower")
      .modifyHappiness(self.game.save, "GYMLEADER")
  end
  -- normally already playing: the transition wipe starts the theme
  -- (audio/play_battle_music.asm runs before the transition, and
  -- Music.play no-ops on the same song); this covers battles pushed
  -- without a transition (link battles, scripted pushes)
  self:playBattleTheme()
  -- intro presentation (SlidePlayerAndEnemySilhouettesOnScreen): both
  -- sides slide in; the trainer pics stay up until the send-outs
  -- BATTLE BG "world" drops this battle's opacity so StateStack keeps drawing
  -- the overworld underneath it (see bgMode).  Per instance, so the class
  -- default stays opaque for every other battle and for older saves.
  self.isOpaque = self:bgMode() ~= "world"
  self.introSlide = Timing.BATTLE_SLIDE_IN_FRAMES
  -- GetTrainerInformation .linkBattle (home/trainers2.asm:26-31): the link
  -- foe's pic is RedPicFront whatever either save looks like, and
  -- InitBattleCommon loads and tilemaps it at hlcoord 12,0 for every
  -- wIsInBattle == 2 battle (core.asm:6681-6688), the link one included.
  -- wEnemyMonSpecies2 is zeroed under it, so the pic palette is PAL_MEWMON
  -- exactly as it is for a trainer.
  if self.kind == "link" and not self.trainerPic then
    local frontPath, frontTrueColor =
      require("src.pokemon.Sprites").playerPath(self.data, "front",
        { kind = "battle", battle = self })
    if frontPath and require("src.render.Assets").exists(frontPath) then
      self.trainerPic = getImage(frontPath, namedPalette(self.data, "MEWMON"),
                                 frontTrueColor)
    end
  end
  self.showEnemyTrainer = (self.kind == "trainer" or self.kind == "link")
                          and self.trainerPic ~= nil
  -- DrawAllPokeballs (common_text.asm:27) puts the party ball rows AND the
  -- HUD corner/underline tiles under them (PlacePlayerHUDTiles /
  -- PlaceEnemyHUDTiles, draw_hud_pokeball_gfx.asm:119-165) on screen with
  -- the intro text; _InitBattleCommon (core.asm:6755-6762) ClearScreenArea's
  -- both HUD blocks and ClearSprites's the balls the moment that text is
  -- dismissed.  This flag is exactly that window: drawHUDs draws the intro
  -- chrome while it is up and holds the real enemy HUD back, since a wild
  -- battle's DrawEnemyHUDAndHPBar only runs after the text (#317).  The
  -- draw is still gated on the slide having landed, so nothing shows while
  -- the silhouettes are still coming in.
  self.introBalls = "pending"
  -- SGB: the player-side battle palette while the back pic is up is
  -- MonsterPalettes[0] = PAL_MEWMON (wBattleMonSpecies is still 0 when
  -- the intro's SET_PAL_BATTLE runs -- SetPal_Battle,
  -- engine/gfx/palettes.asm:28)
  -- field.playerPics picks the pic (the catch tutorial's old man fights in
  -- the player's place), then the player.sprite hook gets the last word so
  -- a mod can vary it per save.  It loads through getImage like every other
  -- battle pic, so a replacement keeps the SGB recolor, the transition
  -- fade, the ground-padding measurement and battle_sprite_scales.
  local backPath, backTrueColor =
    require("src.pokemon.Sprites").playerPath(self.data, "back",
      { kind = "battle", demo = self.demo, oakDemo = self.oakDemo,
        battle = self })
  self.playerBackPic = getImage(backPath,
    namedPalette(self.data, "MEWMON"), backTrueColor)
  self.showPlayerBack = self.playerBackPic ~= nil
  -- the enemy's cry as it appears (data/pokemon/cries.asm); PlayCry sits at
  -- a different point in each battle kind, so queue it per branch
  local function queueEnemyCry()
    self:act(function()
      self:waitSfxNext(self:playEntranceCry(self.enemy))
    end)
  end
  -- PrintBeginningBattleText (engine/battle/common_text.asm:10-19): a wild
  -- battle calls PlayCry BEFORE PrintText WildMonAppearedText, and PlayCry
  -- ends in WaitForSoundToFinish, so the cry runs to its end and only then
  -- does the "Wild X appeared!" box open (#303).  The Silph-Scope-less tower
  -- ghost gets no cry at all (common_text.asm:43-48), and neither does the
  -- unveiled MAROWAK: .isMarowak never reaches PlayCry (#492).
  if self.kind ~= "trainer" and self.kind ~= "link"
     and not self.ghost and not self.scopeReveal then
    queueEnemyCry()
  end
  -- PrintBeginningBattleText .trainerBattle (common_text.asm): a trainer
  -- battle gives SFX_SILPH_SCOPE a clear window -- PlaySound, then
  -- WaitForSoundToFinish, which blocks -- and only after `ld c, 20 /
  -- DelayFrames` do DrawAllPokeballs and the "wants to fight!" text run.
  -- The balls and the text used to appear on the same frame the silhouettes
  -- landed, so the sound had to share its whole duration with the ball draw
  -- and the text scroll instead of landing on its own.
  --
  -- The sfx is extracted as "Trainer_Appeared" (tools/rom_manifest.json
  -- sfxHeaders, bank 8 / $42bb -- the same header pokered names
  -- SFX_Silph_Scope); nothing had ever played it.
  --
  -- A link battle is wIsInBattle == 2, so PrintBeginningBattleText takes the
  -- same .trainerBattle arm and owes the sfx too (common_text.asm:20-23).
  if self.kind == "trainer" or self.kind == "link" then
    self:act(function()
      self.introSfx = require("src.core.Sound").play(self.data,
                                                     "Trainer_Appeared")
    end)
    table.insert(self.queue, { waitSound = function() return self.introSfx end })
    table.insert(self.queue, { wait = Timing.TRAINER_INTRO_SFX_GAP })
  end
  -- engine/battle/common_text.asm:25
  if not self.ghost and not self.scopeReveal
     and not (require("src.core.GameVersion").isYellow()
              and (self.safari or self.demo)) then
    self:act(function() self.introBalls = true end)
  end
  self:say(self.introText)
  -- engine/battle/common_text.asm:46
  if self.ghost then
    self:say(self:romLine("_GhostCantBeIDdText"))
  end
  -- the unveil rides on that same box, before _InitBattleCommon clears the
  -- intro chrome below (#492)
  if self.scopeReveal then self:queueScopeReveal() end
  -- engine/battle/core.asm:6753-6759
  self:act(function()
    self.introBalls = nil
    -- engine/battle/core.asm:6741-6742
    self.msgHold = nil
    self.shown = nil
  end)
  if self.kind == "trainer" or self.kind == "link" then
    local foeName = self.trainer and self.trainer.name
                    or self.opponentName or Strings("FOE")
    if self.showEnemyTrainer then
      -- EnemySendOutFirstMon (core.asm:1308-1310): SlideTrainerPicOffScreen
      -- walks the foe's pic off the RIGHT edge (hlcoord 18,0, a = 8 tiles,
      -- one tile every 2 frames) BEFORE TrainerSentOutText -- the pic does
      -- not blink out under the text (#317)
      self:act(function() self:slidePic("foe", 0, 64, 4) end)
      table.insert(self.queue, { wait = 16 })
    end
    self:act(function()
      self.showEnemyTrainer = false
      -- the slot is EMPTY from here until AnimateSendingOutMon runs below:
      -- the pic has walked off and the mon is still in its ball, so nothing
      -- stands in the enemy slot while TrainerSentOutText prints.  Without
      -- this the front sprite popped in full-size the instant the trainer
      -- left, sat there through the whole text box, and the grow-in then
      -- restarted it from nothing -- the mon appearing before it was sent
      -- out.  Mirrors the flag the mid-battle replacement already sets.
      self.enemySendingOut = true
      self:slidePic("foe")
    end)
    -- _TrainerSentOutText ends `done`, not `prompt` (data/text/text_2.asm:923)
    self:sayAuto(self:romLine("_TrainerSentOutText",
      foeName, self.enemy.name))
    self:act(function()
      -- EnemySendOutFirstMon (core.asm:1421-1434): after the text the
      -- pic grows out of the ball (AnimateSendingOutMon), then the cry
      self.enemySendingOut = false
      self:startGrowIn(self.enemy)
    end)
    self:queueEnemySendOutCry(true)
  end
  -- StartBattle .foundFirstAliveEnemyMon (core.asm:152-156): the `call nz`
  -- gates only EnemySendOutFirstMon -- the `ld c, 40 / call DelayFrames`
  -- after it is unconditional, so a wild battle pays it too, between
  -- "Wild X appeared!" and "Go! Y!".  It lands before .playerSendOutFirstMon
  -- (:166), not at the end of the intro.  Appended, not waitNext'd: the
  -- intro is built linearly, and waitNext's insert point is for rows added
  -- while the queue is already running.
  table.insert(self.queue, { wait = Timing.BATTLE_START_SENDOUT })
  if not self.safari and not self.demo then
    -- StartBattle .playerSendOutFirstMon (core.asm:236-240): the back pic
    -- walks off the LEFT edge (SlideTrainerPicOffScreen, hlcoord 1,5,
    -- a = 9 tiles, one tile every 2 frames) BEFORE SendOutMon prints
    -- "Go! X!" -- Red does not simply vanish under the message (#317)
    self:act(function() self:slidePic("back", 0, -72, 4) end)
    table.insert(self.queue, { wait = 18 })
    self:act(function()
      self.showPlayerBack = false
      self.sendingOut = true
      self:slidePic("back")
    end)
    -- _GoText.._PlayerMon1Text carry no prompt (data/text/text_2.asm:1274-1294)
    self:sayAuto(self:sendOutText(self.player.name))
    -- then the POOF plays and the mon appears with its cry
    -- (SendOutMon: message -> AnimateSendingOutMon -> PlayCry)
    self:queueSendOutAnim(true)
    self:markParticipant()
  end
  self.phase = "messages"
  self.afterQueue = "menu"
  self:syncSides()
  Runtime.emit("battle.started", {
    battle = self, kind = self:battleKind(),
    trainerId = self.trainer and self.trainer.id,
    species = self.enemy and self.enemy.mon.species,
    level = self.enemy and self.enemy.mon.level,
  })
end

-- any pop (finish, script teardown) must silence the alarm loop
-- (end_of_battle.asm clears wLowHealthAlarm when a battle ends)
function BattleState:exit()
  self.enemyHudPending = nil
  require("src.core.Sound").stopLoop("Low_Health_Alarm")
  -- end_of_battle.asm clears wPartyAndBillsPCSavedMenuItem as well, so the
  -- field party menu comes back on slot 1 after a battle. #768
  self.game.partyMenuSavedIndex = nil
  -- and wBagSavedMenuItem / wListScrollOffset (end_of_battle.asm:57-62) #1732
  self.game.bagSavedMenuItem, self.game.bagListScrollOffset = nil, nil
  -- Free this battle's own GPU objects now rather than waiting on a GC
  -- finalizer: the two full-screen wavy-effect canvases (colorMode) and
  -- the AnimPlayer's per-instance tilesheet images/quads.  The shared
  -- module caches (imageCache/imagePadBottom, keyed by path+palette) are
  -- reused by the next battle, so they are deliberately left alone -- only
  -- the per-instance objects, which are dead once this battle is popped,
  -- are released here.
  local function rel(o) if o and o.release then pcall(o.release, o) end end
  rel(self.bgCanvas); self.bgCanvas = nil
  rel(self.waveCanvas); self.waveCanvas = nil
  self.colorFxReady = nil
  if self.animPlayer and self.animPlayer.release then
    self.animPlayer:release()
  end
end

-- End a trapping sequence (USING_TRAPPING_MOVE).  SendOutMon clears the
-- foe's bit (core.asm:1761-1762); EnemySendOutFirstMon clears the
-- player's (core.asm:1314-1315).  Any switch frees the other side.
local function clearTrapping(battler)
  if not battler then return end
  battler.trappingTurns = nil
  battler.trapMove = nil
  battler.trapDamage = nil
  battler.trapHitSfx = nil
end

-- SendOutMon (core.asm:1733-1735) clears both battle cursors, though the
-- disassembly only names one of them: `ld hl, wBattleAndStartSavedMenuItem /
-- ld [hli], a / ld [hl], a` writes zero to that byte AND to the byte behind
-- it, which is wPlayerMoveListIndex (wram.asm:242-244).  So every player
-- send-out puts the main menu back on FIGHT and the move list back on the
-- first slot; the cursors are only remembered across sub-menus of the mon
-- that is already out (#737).  Enemy send-outs run EnemySendOutFirstMon,
-- not SendOutMon, and leave both alone.
local function sendOutMonCursors(self)
  self.menuIndex = 1
  self.moveIndex = 1
  self.playerMoveListIndex = 1
end

-- core.asm:297-300: both sides' FLINCHED bits are cleared as a turn's move
-- selection opens, but the clear is skipped for a mon that must recharge or
-- is locked into Rage (core.asm:293-295 -- the Hyper Beam flinch-recharge
-- glitch).
--
-- A method rather than three lines inside the menu branch, because two
-- other places need the identical rule at the identical point in the turn
-- and both got it wrong by not having it:
--
--   * guarded PER BATTLER, not off self.player alone.  This runs on
--     whichever machine is looking at its own menu, and in a lockstep link
--     battle "self.player" is the host's mon on one peer and the guest's on
--     the other, so one shared guard let one peer clear both flags while
--     the other cleared neither -- a bogus desync draw in a winnable match.
--   * a tournament spectator never enters the menu phase at all (it has no
--     decision to make), so nothing cleared a flinch in its replay: the
--     flag survived into the next turn, ate a move the real players saw
--     land, and from there the replay was watching a different battle.
--     LinkBattle.newSpectator calls this at the head of every turn.
local function clearFlinch(b)
  if not (b.mustRecharge or b.rageMove) then b.flinched = false end
end

function BattleState:clearTurnFlinches()
  -- ipairs({ self.player, self.enemy }) without the per-call table: the
  -- enemy is only visited when the player slot is set, like ipairs did
  local p = self.player
  if p then
    clearFlinch(p)
    if self.enemy then clearFlinch(self.enemy) end
  end
end

-- Actions that skip DisplayBattleMenu entirely (core.asm:300-310):
-- recharge, Rage, thrash, charge.  Bide / trapping / being held do NOT
-- skip the menu -- the player can still item/switch (and must press
-- FIGHT to continue a trapping sequence).
function BattleState:menuLockedAction(battler)
  if battler.mustRecharge then return { special = "recharge" } end
  if battler.charging then return battler.charging end
  if battler.thrashTurns and battler.thrashTurns > 0 then return battler.thrashMove end
  if battler.rageMove then return battler.rageMove end
  return nil
end

-- engine/battle/core.asm:293
function BattleState:enterCommandMenu()
  self.phase = "menu"
  if self.kind == "link" or self.safari or self.demo then return end
  if not (self.player and self.player.mon and self.player.mon.hp > 0) then return end
  local locked = self:menuLockedAction(self.player)
  if locked then
    self:snapIdleBars()
    self:clearTurnFlinches()
    self:resolveTurn(locked)
  end
end

-- After FIGHT: skip MoveSelectionMenu (core.asm:320-329).  Own
-- trapping/Bide continues; foe trapping forces CANNOT_MOVE ($ff).
function BattleState:fightLockedAction(battler)
  if battler.trappingTurns and battler.trappingTurns > 0 then
    return { special = "trapping" }
  end
  if battler.bideTurns then return { special = "bide" } end
  -- held while the OPPONENT's trapping bit is set (live mirror so a
  -- trap ended early by paralysis/faint frees the victim immediately).
  -- Read, not written: executeAction refreshes battler.boundTurns from the
  -- same expression when the action actually runs, and that site runs on
  -- both peers of a link battle.  Storing it here instead wrote a hashed
  -- field on whichever machine happened to open its own FIGHT menu, which
  -- left the two peers holding boundTurns=0 against nil for the same
  -- battler and ended the match as a desync over a mirror of a mirror.
  local opp = battler.isPlayer and self.enemy or self.player
  local bound = opp and opp.trappingTurns
                and math.max(1, opp.trappingTurns) or nil
  if bound then
    return { special = "bound" }
  end
  return nil
end

-- Full lock for AI / callers that need any forced action.
function BattleState:lockedAction(battler)
  return self:menuLockedAction(battler) or self:fightLockedAction(battler)
end

function BattleState:playerHasPP()
  for i, mv in ipairs(self.player.curMoves) do
    if mv.pp > 0 and self.player.disabledSlot ~= i then return true end
  end
  return false
end

-- One semantic path for the native command menu and mod.battle intents.
function BattleState:chooseMenu(choice)
  if self.phase ~= "menu" then return nil, "battle menu is not active" end
  if not self.player or not self.player.mon or self.player.mon.hp <= 0
      or self:menuLockedAction(self.player) then
    return nil, "battle menu is not ready"
  end
  self:clearTurnFlinches()
  if choice == "fight" then
    -- Trapping, Bide, and similar locks skip the move list.
    local fightLock = self:fightLockedAction(self.player)
    local status = self.player.mon.status
    if fightLock then
      self:resolveTurn(fightLock)
    -- engine/battle/core.asm:310
    elseif status == "SLP" or status == "FRZ" then
      local moves = self.player.curMoves
      self:resolveTurn(moves[self.playerMoveListIndex or 1] or moves[1])
    elseif not self:playerHasPP() then
      -- No usable PP goes straight to Struggle.
      -- engine/battle/core.asm:2751-2754
      self:sayAuto(self:romLine("_NoMovesLeftText",
        self.player.name), 60)
      self:resolveTurn({ id = "STRUGGLE", pp = 1, struggle = true })
    else
      self.phase = "moveSelect"
      self.moveIndex = math.min(self.moveIndex, #self.player.curMoves)
      self.moveSwapIndex = nil
    end
  elseif choice == "run" then
    self:tryRun()
  elseif choice == "item" then
    self:openItems()
  elseif choice == "party" then
    self:openParty()
  else
    return nil, "unknown battle menu choice"
  end
  return true
end

function BattleState:chooseMove(index)
  if self.phase ~= "moveSelect" then return nil, "move menu is not active" end
  local move = self.player.curMoves[index]
  if not move then return nil, "invalid move slot" end
  self.moveIndex = index
  if self.player.disabledSlot == index then
    self:say(self:romLine("_MoveDisabledText"))
    self.phase = "messages"
    -- engine/battle/core.asm:2679
    self.afterQueue = "moveSelect"
  elseif move.pp <= 0 then
    self:say(self:romLine("_MoveNoPPText"))
    self.phase = "messages"
    self.afterQueue = "moveSelect"
  else
    self.playerMoveListIndex = index
    self:resolveTurn(move)
  end
  return true
end

function BattleState:cancelMove()
  if self.phase ~= "moveSelect" then return nil, "move menu is not active" end
  self.moveSwapIndex = nil
  self.phase = "menu"
  return true
end

local SAFARI_ACTION_INDEX = { ball = 1, bait = 2, rock = 3, run = 4 }

function BattleState:chooseSafari(action)
  if self.phase ~= "menu" or not self.safari then
    return nil, "safari menu is not active"
  end
  if self.safari.balls <= 0 then return nil, "no safari balls remain" end
  local index = SAFARI_ACTION_INDEX[action]
  if not index then return nil, "invalid safari action" end
  self.menuIndex = index
  self:safariAction(action)
  return true
end

function BattleState:chooseMimic(index)
  if self.phase ~= "mimicSelect" then
    return nil, "mimic menu is not active"
  end
  if type(index) ~= "number" or index % 1 ~= 0 then
    return nil, "invalid mimic slot"
  end
  local pick = self.mimicMoves and self.mimicMoves[index]
  local ctx = self.mimicCtx
  if not pick or not ctx then return nil, "invalid mimic slot" end
  self.mimicIndex = index
  self.mimicMoves, self.mimicCtx = nil, nil
  self.phase = "messages"
  self.nextInsert = 0 -- the copy's anim + text go to the queue head
  self:applyMimic(ctx.user, ctx.target, ctx.moveInst, pick.slot)
  return true
end

function BattleState:swapMoves(i, j)
  if i == j then return end
  local moves = self.player.curMoves
  local a, b = moves[i], moves[j]
  if not (a and b) then return end
  moves[i], moves[j] = b, a
  local stored = self.player.mon and self.player.mon.moves
  if stored and stored ~= moves and stored[i] and stored[j] then
    stored[i], stored[j] = stored[j], stored[i]
  end
  local disabled = self.player.disabledSlot
  if disabled == i then
    self.player.disabledSlot = j
  elseif disabled == j then
    self.player.disabledSlot = i
  end
  require("src.core.Sound").play(self.data, "Swap")
end

-- One frame of the presentational clock: the BGP flash sequences, the
-- per-battler pic slide/hide programs, the send-out grow-in, the intro
-- slide and the screen-shake programs all advance in updateFx and nowhere
-- else.  It lives behind its own entry point because a caller that has to
-- skip the rest of update() for a frame must still tick this, and a link
-- battle does exactly that on two hot paths -- waiting on the peer's action,
-- and draining a resolved lockstep turn.  Skipping it there froze whatever
-- was mid-flight: a flash stuck on its inverted BGP step repainted the whole
-- UI in inverted shades, and a pic part-way through a slide-off or a grow-in
-- simply stayed gone -- for as long as the opponent took to choose.
function BattleState:tickFx()
  self.frame = self.frame + 1
  self:updateFx()
end

-- ScrollTextUpOneLine's pixel scroll (beginMsgLine sets scrollPx = 8):
-- 2px per logic step while the message box shows the rolling window.  It
-- used to count down inside drawTextArea / WideBattle's drawMessageBox, so
-- a 144Hz display scrolled 2.4x too fast; update() now runs this once per
-- step AFTER the queue typed, which is the order the draw-side decrement
-- saw it (8 is set and the box already draws at 6 on that frame).
function BattleState:tickTextScroll()
  local px = self.scrollPx
  if px and px > 0 and self.phase == "messages"
     and (self.current or self.animPlaying or self.msgHold) then
    px = px - 2
    self.scrollPx = px > 0 and px or nil
  end
end

local function snapIdleBar(b)
  if b.shownHP then
    b.shownHP = b.mon.hp
    b.shownPx = Timing.hpBarPixels(b.mon.hp, math.max(1, b.mon.stats.hp))
  end
  b.drainFloor = nil
  b.shownStatus = b.mon.status
end

-- runs every menu-phase step: no per-call { player, enemy } table (the
-- enemy is only visited when the player slot is set, like ipairs did)
function BattleState:snapIdleBars()
  local p = self.player
  if p then
    snapIdleBar(p)
    if self.enemy then snapIdleBar(self.enemy) end
  end
end

function BattleState:update(dt)
  self:tickFx()
  local input = self.game.input

  -- safety net: HP/status changed outside a queued drain (level-up heals,
  -- field effects, bag cures) snaps once the queue is idle
  if self.phase == "menu" then
    self:snapIdleBars()
  end

  if self.phase == "messages" then
    -- Nothing queued starts until the silhouettes have finished sliding in:
    -- SlidePlayerAndEnemySilhouettesOnScreen ends with `jpfar
    -- PrintBeginningBattleText` (engine/battle/core.asm:100), so the enemy
    -- cry and the "Wild X appeared!" box belong at the end of the slide, not
    -- on its first frame (#303).  The hold sits here rather than in
    -- updateQueue because only this loop has a frame clock: updateFx above
    -- counts introSlide down, and a headless caller driving updateQueue on
    -- its own has no slide to wait for.
    if (self.introSlide or 0) > 0 then return end
    if not self:updateQueue() then
      local destination = self.afterQueue
      -- These fields are queue/presentation cursors, not durable battle
      -- state. Once the queue has drained, keeping their terminal values
      -- makes the real command menu look busy to BattleSafety even though
      -- every message, wait and intro animation has settled.
      self.afterQueue = nil
      self.nextInsert = nil
      self.waitFrames = nil
      if destination == "menu" then
        self.introSlide = nil
        -- engine/battle/core.asm:2007
        self.msgHold = nil
        self.shown = nil
        self:enterCommandMenu()
      elseif destination == "moveSelect" then
        self.msgHold = nil
        self.shown = nil
        self.phase = "moveSelect"
      elseif destination == "finish" then
        self:finish()
      end
    end
    self:tickTextScroll()
    return
  end

  if self.phase == "menu" and self.demo then
    -- engine/battle/core.asm:2038-2049
    local fight, item = self:demoDelays()
    self.demoTimer = (self.demoTimer or 0) + 1
    if self.demoTimer > fight + item then
      self.demoTimer = nil
      self:openOldManBag()
    end
    return
  end

  if self.phase == "menu" and self.safari then
    if self.safari.balls <= 0 then
      -- engine/battle/core.asm:174-179
      self:say(self:romLine("_OutOfSafariBallsText"))
      self.phase = "messages"
      self.result = "run"
      self.afterQueue = "finish"
      return
    end
    local col = (self.menuIndex - 1) % 2
    local row = math.floor((self.menuIndex - 1) / 2)
    if input:wasPressed("left") then
      col = math.max(0, col - 1)
    elseif input:wasPressed("right") then
      col = math.min(1, col + 1)
    elseif input:wasPressed("up") then
      row = math.max(0, row - 1)
    elseif input:wasPressed("down") then
      row = math.min(1, row + 1)
    end
    self.menuIndex = row * 2 + col + 1
    if input:wasPressed("a") then
      require("src.core.Sound").play(self.data, "Press_AB")
      self:chooseSafari(({ "ball", "bait", "rock", "run" })[self.menuIndex])
    end
    return
  end

  if self.phase == "menu" then
    -- forced replacement after a faint: ChooseNextMon (core.asm:1086)
    -- loops the party menu until a healthy mon is picked, so B and
    -- fainted picks land back here and reopen it
    if self.player.mon.hp <= 0 then
      if Party.firstHealthy(self:playerPartyView()) then
        self:openReplacementMenu()
      end
      return
    end
    self:clearTurnFlinches()
    -- only recharge/Rage/thrash/charge skip DisplayBattleMenu; trapping
    -- victims (and wrappers) still get FIGHT/PKMN/ITEM/RUN (core.asm:312)
    local locked = self:menuLockedAction(self.player)
    if locked then
      self:resolveTurn(locked)
      return
    end
    -- START has no vanilla action at a settled supported player-decision
    -- boundary.  A tool mod may claim this semantic auxiliary action through
    -- the public hook, receiving only game plus a data-only kind.  The shared
    -- safety predicate keeps every unsupported/forced/animated phase inert.
    if input:wasPressed("start") and Runtime.wantsHook("battle.menu_auxiliary") then
      local safe = BattleSafety.inspect(self.game, self)
      if safe and Runtime.call("battle.menu_auxiliary", function() return false end,
          self.game, { kind = self.kind }) == true then
        return
      end
    end
    local col = (self.menuIndex - 1) % 2
    local row = math.floor((self.menuIndex - 1) / 2)
    if input:wasPressed("left") then
      col = math.max(0, col - 1)
    elseif input:wasPressed("right") then
      col = math.min(1, col + 1)
    elseif input:wasPressed("up") then
      row = math.max(0, row - 1)
    elseif input:wasPressed("down") then
      row = math.min(1, row + 1)
    end
    self.menuIndex = row * 2 + col + 1
    if input:wasPressed("a") then
      require("src.core.Sound").play(self.data, "Press_AB")
      self:chooseMenu(({ "fight", "party", "item", "run" })[self.menuIndex])
    end
    return
  end

  if self.phase == "moveSelect" then
    local moves = self.player.curMoves
    -- The widescreen layout lays the four slots out as a 2x2 grid, so all
    -- four directions navigate it; nil means no direction was pressed and
    -- A / B / SELECT below behave the same in either layout.
    local grid = self:moveGridNavigation()
                 and WideBattle.navigate(self.moveIndex, #moves, input)
    if grid then
      self.moveIndex = grid
    elseif input:wasPressed("up") then
      self.moveIndex = self.moveIndex > 1 and self.moveIndex - 1 or #moves
    elseif input:wasPressed("down") then
      self.moveIndex = self.moveIndex < #moves and self.moveIndex + 1 or 1
    elseif input:wasPressed("select") then
      if self.moveSwapIndex then
        self:swapMoves(self.moveSwapIndex, self.moveIndex)
        self.moveSwapIndex = nil
        self.moveIndex = math.min(self.playerMoveListIndex or 1, #moves)
      else
        self.moveSwapIndex = self.moveIndex
        self.moveIndex = math.min(self.playerMoveListIndex or 1, #moves)
      end
    elseif input:wasPressed("b") then
      require("src.core.Sound").play(self.data, "Press_AB")
      self:cancelMove()
    elseif input:wasPressed("a") then
      require("src.core.Sound").play(self.data, "Press_AB")
      if self.moveSwapIndex then
        self:swapMoves(self.moveSwapIndex, self.moveIndex)
        self.moveSwapIndex = nil
        return
      end
      self:chooseMove(self.moveIndex)
    end
    return
  end

  -- Mimic's mid-move copy menu (MimicEffect .letPlayerChooseMove,
  -- effects.asm:1243-1260): opened by the queue AFTER the hit test
  -- passes.  MoveSelectionMenu's mimic type watches only UP/DOWN/A
  -- (core.asm:2553-2557), so there is no backing out with B.
  if self.phase == "mimicSelect" then
    local moves = self.mimicMoves
    -- the copy menu shares the widescreen move grid, so it navigates the
    -- same way there (the classic layout keeps the vertical list)
    local grid = self:moveGridNavigation()
                 and WideBattle.navigate(self.mimicIndex, #moves, input)
    if grid then
      self.mimicIndex = grid
    elseif input:wasPressed("up") then
      self.mimicIndex = self.mimicIndex > 1 and self.mimicIndex - 1 or #moves
    elseif input:wasPressed("down") then
      self.mimicIndex = self.mimicIndex < #moves and self.mimicIndex + 1 or 1
    elseif input:wasPressed("a") then
      require("src.core.Sound").play(self.data, "Press_AB")
      self:chooseMimic(self.mimicIndex)
    end
    return
  end
end

-- MimicEffect (engine/battle/effects.asm:1203-1273) runs MID-move: a
-- 50-frame beat, MoveHitTest, and only on a hit does the player's copy
-- menu open (.letPlayerChooseMove).  The enemy's Mimic -- and either
-- side of a link battle -- copies a RANDOM non-empty slot instead
-- (.getRandomMove).  Both failure paths (accuracy roll, mid-Fly/Dig
-- target) print PrintButItFailedText_ and skip the move animation.
function BattleState:resolveMimic(user, target, move, moveInst)
  -- ld c, 50 / call DelayFrames before anything happens
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert, { wait = 50 })
  if target.invulnerable
     or not self:accuracyRoll(move, user, target) then
    self:sayNext(self:romLine("_ButItFailedText"))
    return
  end
  local slots = {}
  for i, m in ipairs(target.curMoves) do
    if m.id and m.pp ~= nil then slots[#slots + 1] = i end
  end
  if #slots == 0 then
    -- .getRandomMove rerolls empty slots forever; a moveless target
    -- can't happen in practice, so just fail instead of hanging
    self:sayNext(self:romLine("_ButItFailedText"))
    return
  end
  if user.isPlayer and self.kind ~= "link" then
    if self.mimicChoice then -- test-injection hook for the player pick
      local slot = self:mimicChoice(target)
      if slot and target.curMoves[slot] and target.curMoves[slot].pp ~= nil then
        self:applyMimic(user, target, moveInst, slot)
        return
      end
    end
    -- pause the queue on a chooser row; the mimicSelect phase applies
    -- the pick and resumes
    self.nextInsert = self.nextInsert + 1
    table.insert(self.queue, self.nextInsert, {
      mimicSelect = { user = user, target = target, moveInst = moveInst },
    })
    return
  end
  self:applyMimic(user, target, moveInst, slots[self.rng(1, #slots)])
end

-- The copied move OVERWRITES the used slot's move id in place; the PP
-- byte is untouched (only wBattleMonMoves is written, effects.asm:
-- 1261-1266), so the copy inherits Mimic's remaining PP and keeps
-- draining that same slot (DecrementPP hits both the battle copy and
-- the party struct).  curMoves aliases mon.moves, so the original id is
-- remembered and restored when the battler leaves play -- pokered never
-- writes the party copy, and the battle copy is rebuilt from it on a
-- switch or at battle end.  Then PlayCurrentMoveAnimation and
-- _MimicLearnedMoveText.
function BattleState:applyMimic(user, target, moveInst, slot)
  local src = target.curMoves[slot]
  if not (src and src.id) then return end
  local mySlot
  for i, m in ipairs(user.curMoves) do
    if m == moveInst then mySlot = i break end
  end
  if not mySlot then
    -- a called Mimic (Metronome) isn't in the list.  For the player,
    -- non-link case, MimicEffect snapshots wCurrentMenuItem BEFORE the
    -- copy-picker menu opens and restores it afterward as the write
    -- index (effects.asm:1247, 1256/1261) -- it reuses whatever slot
    -- was left highlighted by the FIGHT menu.  That's provably always
    -- the calling move's own slot (e.g. METRONOME's): selecting a move
    -- syncs wCurrentMenuItem and wPlayerMoveListIndex together
    -- (core.asm's SelectMenuItem), and nothing touches either before
    -- the effect runs.  self.moveIndex mirrors this exactly -- it's
    -- frozen at the FIGHT-menu confirm and untouched through mid-move
    -- resolution -- so it already equals the calling move's slot here;
    -- there's no separate "reused index" to chase.  (Enemy/link Mimic
    -- instead reads w*MoveListIndex directly, effects.asm:1235-1241.)
    mySlot = user.isPlayer and math.min(self.moveIndex or 1, #user.curMoves) or 1
  end
  local entry = user.curMoves[mySlot]
  self.mimicRestores = self.mimicRestores or {}
  table.insert(self.mimicRestores, { battler = user, entry = entry, id = entry.id })
  entry.id = src.id
  entry.mimic = true
  self:animNext("MIMIC", user.isPlayer)
  -- _MimicLearnedMoveText: "<USER> / learned / MOVE!"
  self:sayNext(self:romLine("_MimicLearnedMoveText", displayName(self, user),
                                           self.data.moves[src.id].name))
end

-- Undo Mimic's in-place id overwrite for a battler leaving play (the GB
-- battle copy is discarded; the party struct never changed).
function BattleState:restoreMimicked(battler)
  if not self.mimicRestores then return end
  local keep = {}
  -- iterate newest-first so the oldest snapshot (the true pre-Mimic
  -- move id, from before any repeated Mimic-on-Mimic via Metronome)
  -- is applied last and wins, instead of a stale intermediate id
  for i = #self.mimicRestores, 1, -1 do
    local r = self.mimicRestores[i]
    if r.battler == battler then
      r.entry.id, r.entry.mimic = r.id, nil
    else
      keep[#keep + 1] = r
    end
  end
  self.mimicRestores = #keep > 0 and keep or nil
end

-- engine/battle/core.asm:2041
-- engine/battle/core.asm:2046
-- home/list_menu.asm:71
function BattleState:demoDelays()
  if require("src.core.GameVersion").isYellow() then
    -- pokeyellow engine/battle/core.asm:2125
    -- pokeyellow engine/battle/core.asm:2130
    return 20, 20, 20
  end
  return 80, 50, 80
end

-- home/list_menu.asm:65-80
function BattleState:openOldManBag()
  local ListMenu = require("src.ui.ListMenu")
  local game = self.game
  self.phase = "messages"
  self.afterQueue = "menu"
  self:ui(function()
    local list
    -- The canned bag (POKE_BALL, not read from the player's real
    -- inventory) differs by version: pokered's OldManItemList has 50
    -- POKé BALLs; pokeyellow's SimulatedInputBattleItemList, shared by
    -- the Viridian tutorial and Oak's catch, has one.
    local qty = require("src.core.GameVersion").isYellow() and 1 or 50
    -- the tutorial bag rides DisplayBagMenu's LIST_MENU_BOX over the battle
    -- screen (engine/battle/core.asm:2210)
    list = ListMenu.new(game, "ITEMS", {
      { value = "POKE_BALL", label = self.data.items.POKE_BALL.name, count = qty },
      -- home/list_menu.asm:523-524
      { cancel = true, label = self:romLine("CancelTextString") },
    }, {
      itemBox = true,
      script = function(l)
        local _, _, bag = self:demoDelays()
        l.scriptTimer = (l.scriptTimer or 0) + 1
        if l.scriptTimer == bag + 1 then
          -- home/list_menu.asm:91
          l.hollowIndex = l.index
        elseif l.scriptTimer > bag + 8 then
          l:close()
          self:oldManThrow()
        end
      end,
    })
    return list
  end)
end

-- ItemUseBall for BATTLE_TYPE_OLD_MAN: the party/box-full checks are
-- skipped (item_effects.asm:114-118), every capture calculation is
-- skipped -- the old man branch jumps straight to .captured, $43 anim
-- data = 3 shakes and caught (:155-164 + :193-200) -- and
-- .oldManCaughtMon prints the caught text WITHOUT adding the mon to
-- the party or the dex (:568-570).  Yellow's initial training is the one
-- exception (demoFails, #636): its .oldManBattle branch forces $63, so
-- the same chain ends in a breakout and ItemUseBallText04 instead.
-- The "used" line reads OLD MAN
-- because DisplayBattleMenu swapped wPlayerName (core.asm:2024-2037);
-- no ball is consumed (.done returns early, :576-578).
function BattleState:oldManThrow()
  self.phase = "messages"
  self.afterQueue = "finish"
  self.result = "run" -- nothing is kept; wBattleResult only ends the demo
  -- engine/items/item_effects.asm:148
  self:sayAuto(require("src.inventory.ItemEffects").itemUseLine(self.data, self.game.save,
    self.data.items.POKE_BALL.name, self.demoName))
  self:act(function()
    -- ItemUseBall's beat before the toss chain (like throwBall)
    self.nextInsert = (self.nextInsert or 0) + 1
    table.insert(self.queue, self.nextInsert, { wait = 20 })
    if self.demoFails then
      -- $63 instead of $43: the same three shakes, then POOF+SHOWPIC and
      -- ItemUseBallText04.  No sound_caught_mon, and .captured is never
      -- reached, so nothing touches the party or the dex either (#636).
      self:ballChain("TOSS_ANIM", false, 3, "POKE_BALL")
      self:sayNext(self:ballMissMessage(3))
      return
    end
    self:ballChain("TOSS_ANIM", true, 3, "POKE_BALL")
    -- ItemUseBallText05: text_far, sound_caught_mon, text_promptbutton --
    -- the fanfare follows the caught text and holds the prompt
    self:sayNextWaitSfx(self:caughtText(),
      function() return require("src.core.Sound").play(self.data, "Caught_Mon") end)
  end)
end

-- ---------------------------------------------------------------------
-- turn resolution
-- ---------------------------------------------------------------------

function BattleState:moveDef(moveInst)
  return self.data.moves[moveInst.id]
end

-- the merged move_effects record for an effect id; the module records
-- cover battles built without a loader
function BattleState:effectRecord(effect)
  local effects = self.data.move_effects
  if effects then return effects[effect] end
  return MoveEffects.RECORDS[effect]
end

-- the merged ball record (Catching.attempt handles the unknown-id default)
function BattleState:ballDef(ball)
  local balls = self.data.balls
  return balls and balls[ball] or Catching.BALLS[ball]
end

-- the HUD label drawn in place of the level for a statused mon
function BattleState:statusLabel(mon)
  return Status.hudLabelFor(self.data.statuses, mon.status)
end

-- the one accuracy roll (MoveHitTest), hooked as battle.accuracy
function BattleState:accuracyRoll(move, user, target)
  if Runtime.wantsHook("battle.accuracy") then
    return Runtime.call("battle.accuracy", function(c)
      return Damage.accuracyRoll(c.ruleset, c.move, c.user, c.target, c.rng)
    end, { battle = self, ruleset = self.ruleset, move = move,
           user = user, target = target, rng = self.rng })
  end
  return Damage.accuracyRoll(self.ruleset, move, user, target, self.rng)
end

-- Damage.compute, hooked as battle.damage; the ctx table is only built
-- when a chain is installed, so the no-mod path allocates nothing
function BattleState:computeDamage(user, target, move, opts)
  if Runtime.wantsHook("battle.damage") then
    return Runtime.call("battle.damage", function(c)
      return Damage.compute(c.ruleset, c.user, c.target, c.move, c.opts)
    end, { battle = self, ruleset = self.ruleset, user = user,
           target = target, move = move, opts = opts, rng = self.rng })
  end
  return Damage.compute(self.ruleset, user, target, move, opts)
end

-- Catching.attempt against the merged registry, hooked as catch.rate
function BattleState:catchAttempt(ball, rateOverride)
  if Runtime.wantsHook("catch.rate") then
    local battle = self
    return Runtime.call("catch.rate", function(b, mon, def, o)
      return Catching.attempt(b, mon, def, o.rng, o.rateOverride,
        { ballDef = battle:ballDef(b), statuses = battle.data.statuses,
          battle = battle })
    end, ball, self.enemy.mon, self.enemy.def,
    { rng = self.rng, rateOverride = rateOverride, battle = self })
  end
  return Catching.attempt(ball, self.enemy.mon, self.enemy.def, self.rng,
    rateOverride, { ballDef = self:ballDef(ball),
                    statuses = self.data.statuses, battle = self })
end

-- wAICount: item/switch uses per enemy Pokémon for this trainer class
function BattleState:aiUsesFor()
  if self.kind ~= "trainer" or not self.trainer then return 0 end
  local class = TrainerAI.classFor(self)
  return class and class.uses or 0
end

-- Exp participants: every player mon that has been in against the
-- current enemy mon (wPartyGainExpFlags).
function BattleState:markParticipant()
  self.participants = self.participants or {}
  if self.player and self.player.mon then
    self.participants[self.player.mon] = true
  end
end

-- rewrite any trainer's choice without registering brains
-- engine/battle/core.asm:339 (SelectEnemyMove)
function BattleState:enemyAction()
  self.enemyActionForced = nil
  if Runtime.wantsHook("battle.enemy_action") then
    local vanilla, sawVanilla = nil, false
    local hooked = Runtime.call("battle.enemy_action", function(battle)
      vanilla = battle:vanillaEnemyAction()
      sawVanilla = true
      return vanilla
    end, self)
    if not sawVanilla or hooked ~= vanilla then
      self.enemyActionForced = true
    end
    return hooked
  end
  return self:vanillaEnemyAction()
end

function BattleState:vanillaEnemyAction()
  local locked = self:lockedAction(self.enemy)
  if locked then return locked end
  -- an ai_classes brain (or one on the trainer record) supersedes the
  -- class action and move scoring entirely
  if self.kind == "trainer" and self.trainer then
    local class = TrainerAI.classFor(self)
    local brain = self.trainer.brain or (class and class.brain)
    if brain then return brain(self) end
  end
  return TrainerAI.chooseMove(self.enemy, self.rng, self)
end

-- engine/battle/core.asm:416,454 (callfar TrainerAI)
-- engine/battle/trainer_ai.asm:290-320, 453-456
function BattleState:trainerAIAction()
  return TrainerAI.classAction(self)
end

local function orderMove(action, data)
  if action and action.id then return data.moves[action.id] end
  return nil
end

function BattleState:resolveTurn(playerAction)
  local enemyAction = self:enemyAction()
  self.turnCount = (self.turnCount or 0) + 1
  Runtime.emit("battle.turn_started", {
    battle = self, turn = self.turnCount,
    playerAction = playerAction, enemyAction = enemyAction,
  })
  local pMove = orderMove(playerAction, self.data)
  local eMove = orderMove(enemyAction, self.data)
  local pFirst
  if Runtime.wantsHook("battle.turn_order") then
    pFirst = Runtime.call("battle.turn_order", function(a, aMove, b, bMove, c)
      return TurnOrder.firstMover(a, aMove, b, bMove, c.rng, c.invertTie)
    end, self.player, pMove, self.enemy, eMove, { rng = self.rng })
  else
    pFirst = TurnOrder.firstMover(self.player, pMove, self.enemy, eMove, self.rng)
  end
  local order
  if pFirst then
    order = { { true, playerAction }, { false, enemyAction } }
  else
    order = { { false, enemyAction }, { true, playerAction } }
  end

  self.phase = "messages"
  self.afterQueue = "menu"

  for _, entry in ipairs(order) do
    self:act(function()
      local user = entry[1] and self.player or self.enemy
      local target = entry[1] and self.enemy or self.player
      self:executeAction(user, target, entry[2])
    end)
  end
  self:act(function() self:endOfTurn() end)
end

-- A switch action: replace the player's mon, enemy gets a free move.
function BattleState:resolveSwitch(newMon)
  self.phase = "messages"
  self.afterQueue = "menu"
  self:act(function()
    -- SwitchPlayerMon (core.asm:2419-2423): RetreatMon prints over the
    -- outgoing pic and holds 50 frames, then AnimateRetreatingPlayerMon
    -- runs before the mon is recalled
    self:sayNextAuto(self:withdrawText(self.player.name),
                     Timing.SWITCH_PLAYER_MON,
                     TurnEvent.of("recall", self.player))
    self:queueRetreatAnim()
    self:actNext(function()
      self:restoreMimicked(self.player) -- the battle copy leaves with it
      local previous = self.player
      self.player = makeBattler(self.data, newMon, true, self.game.save)
      -- SendOutMon (core.asm:1761-1762): player's send-out clears the
      -- foe's USING_TRAPPING_MOVE -- Wrap/Bind/etc. ends on any switch
      clearTrapping(self.enemy)
      self:syncSides()
      Runtime.emit("battle.battler_switched", {
        battle = self, side = self.sides[1], battler = self.player,
        previous = previous,
      })
      self:markParticipant()
      sendOutMonCursors(self)
      self.sendingOut = true
      self:sayNextAuto(self:sendOutText(self.player.name), nil,
        TurnEvent.of("send_out", self.player))
      self:queueSendOutAnim(false)
    end)
  end)
  self:act(function()
    self:executeAction(self.enemy, self.player, self:enemyAction())
  end)
  self:act(function() self:endOfTurn() end)
end

-- Gen 1 calls HandlePoisonBurnLeechSeed right after the acting side's
-- move (core.asm:426-464), so the drain lands before the slower mon acts;
-- the modern ruleset sweeps residuals at end of round instead (Gen 3+).
local function residualAfterMove(battle)
  local ruleset = battle.ruleset
  return not ruleset or ruleset.residualAfterMove ~= false
end

-- HandlePoisonBurnLeechSeed for one side, run right after its action.
-- Skipped when the action settled the battle (a Teleport escape rets
-- before the call), when an AI switch swapped the side out mid-action, or
-- when the move already knocked the opponent out (core.asm:423-425,
-- 452-454) -- the same bypass the end-of-round sweep applies.
function BattleState:residualFor(b, opp)
  if self.result then return end
  if self.player ~= b and self.enemy ~= b then return end
  if opp.mon.hp <= 0 then return end
  if b.mon.hp <= 0 and b.faintQueued then return end
  -- engine/battle/core.asm:435-473
  if b.residualDone then return end
  b.residualDone = true
  local msgs, events = Status.residualStatus(b, opp, self)
  local rec = Status.recordFor(self.data and self.data.statuses, b.mon.status)
  for i, m in ipairs(msgs) do
    self:sayNext(prefixEnemy(self, m, b), events and events[i] or nil)
  end
  -- engine/battle/core.asm:490-493
  if rec and rec.residual then
    self:animNext("BURN_PSN_ANIM", b.isPlayer, nil, nil,
      TurnEvent.of(b.mon.status == "BRN" and "residual_burn"
        or "residual_poison", b))
  end
  if #msgs > 0 then self:drainNext() end
  self:actNext(function() self:residualSeedFor(b, opp) end)
end

-- engine/battle/core.asm:497-530
function BattleState:residualSeedFor(b, opp)
  local msgs, events = Status.residualSeed(b, opp, self)
  if #msgs > 0 then
    self:animNext("ABSORB", opp.isPlayer, nil, nil,
      TurnEvent.of("residual_leech_seed", b))
    self:drainNext()
    for i, m in ipairs(msgs) do
      self:sayNext(prefixEnemy(self, m, b), events and events[i] or nil)
    end
  end
  if b.mon.hp <= 0 then self:waitNext(20) end
  self.sideToxic = self.sideToxic or {}
  if b.toxicCounter then
    self.sideToxic[b.isPlayer and "player" or "enemy"] = b.toxicCounter
  end
  if b.mon.hp <= 0 then
    self:onFaint(b)
  end
end

-- append one side's residual to the queue under Gen 1 timing; a no-op
-- under the modern ruleset, whose sweep runs in endOfTurn instead
function BattleState:queueResidual(b, opp)
  if residualAfterMove(self) then
    self:act(function() self:residualFor(b, opp) end)
  end
end

local function fieldBattlerView(battler, side)
  local types = {}
  for index, typeId in ipairs(battler.curTypes or {}) do
    types[index] = typeId
  end
  local mon = battler.mon or {}
  return {
    side = side,
    name = battler.name,
    hp = tonumber(mon.hp) or 0,
    maxHp = tonumber(mon.stats and mon.stats.hp) or tonumber(mon.hp) or 0,
    types = types,
    vanished = battler.invulnerable and true or false,
  }
end

local function publicScalar(value)
  local kind = type(value)
  if kind == "string" or kind == "boolean" then return value, true end
  if kind == "number" and value == value
      and value < math.huge and value > -math.huge then
    return value, true
  end
  return nil, false
end

local function publicDataCopy(value, visiting)
  local scalar, ok = publicScalar(value)
  if ok then return scalar, true end
  if type(value) ~= "table" then return nil, false end

  visiting = visiting or {}
  if visiting[value] then return nil, false end
  visiting[value] = true

  local copy = {}
  for key, child in next, value do
    local copiedKey, keyOk = publicScalar(key)
    local copiedChild, childOk = publicDataCopy(child, visiting)
    if keyOk and childOk then copy[copiedKey] = copiedChild end
  end
  visiting[value] = nil
  return copy, true
end

local function checkpointFieldView(field)
  field = field or {}
  local view = publicDataCopy({
    weather = field.weather,
    tokens = field.tokens or {},
  })
  return view
end

-- Public field residuals are data-only requests. Mods can inspect a detached
-- checkpoint-shaped field view and detached battler views, but only the engine
-- mutates HP, animates the bar, or enters the faint pipeline.
function BattleState:applyFieldResiduals()
  if not Runtime.wantsHook("battle.field_residual") then return end
  local views = {
    player = fieldBattlerView(self.player, "player"),
    enemy = fieldBattlerView(self.enemy, "enemy"),
  }
  local rows = Runtime.call("battle.field_residual", function() return {} end, {
    field = checkpointFieldView(self.field),
    battlers = views,
    turn = self.turnCount or 0,
  })
  if type(rows) ~= "table" then return end

  local fainted = {}
  for _, row in ipairs(rows) do
    local battler = type(row) == "table" and row.side == "player"
      and self.player or type(row) == "table" and row.side == "enemy"
      and self.enemy or nil
    local amount = type(row) == "table" and row.amount or nil
    if battler and battler.mon.hp > 0 and type(amount) == "number"
        and amount > 0
        and amount < math.huge and amount == math.floor(amount)
        and (row.message == nil or type(row.message) == "string") then
      amount = math.min(amount, battler.mon.hp)
      if type(row.message) == "string" and row.message ~= "" then
        self:sayNext(row.message,
          type(row.event) == "table" and row.event or nil)
      end
      battler.mon.hp = battler.mon.hp - amount
      self:drainNext(battler, battler.mon.hp)
      if battler.mon.hp <= 0 then fainted[battler] = true end
    end
  end
  -- A terminal player faint owns a simultaneous field-residual batch. Queue
  -- only that authority so its blackout cannot race an enemy EXP/replacement
  -- path from the same hook response. Native faint paths remain untouched.
  if fainted[self.player]
      and not Party.firstHealthy(self:playerPartyView()) then
    self:onFaint(self.player)
    return
  end

  -- Otherwise resolve the two sides in engine order after every accepted
  -- descriptor has landed. Descriptor order must not decide resolution.
  for _, battler in ipairs({ self.player, self.enemy }) do
    if fainted[battler] then self:onFaint(battler) end
  end
end

function BattleState:endOfTurn()
  -- the same ret: a decided battle never reaches HandlePoisonBurnLeechSeed
  -- or CheckNumAttacksLeft (core.asm:417-421, 456-460), so the residual
  -- sweep and the trapping-counter release are skipped on the turn a
  -- Teleport escape (or a win/loss/capture) settles it (#441).  The
  -- turn_ended hook still fires: mods count turns, not residuals.
  if self.result then
    Runtime.emit("battle.turn_ended", { battle = self, turn = self.turnCount or 0 })
    return
  end
  -- sideToxic mirrors w*ToxicCounter: it advances only while the
  -- battler's badly-poisoned flag (toxicCounter) is set, an item/AI
  -- cure clears the flag but NOT the side counter, and a fresh Toxic
  -- re-seeds it (effects.asm:137-139 zeroes the counter when setting
  -- BADLY_POISONED).  It is never copied back onto a battler: pokered
  -- reads the counter only while the flag is set, and the only code
  -- that sets the flag also zeroes the counter, so a stale value is
  -- unobservable (a switch or cure downgrades Toxic to plain poison).
  self.sideToxic = self.sideToxic or {}
  -- Gen 1 timing already ran each side's residual right after its move
  -- (see executeAction); the end-of-round sweep is the modern ruleset's
  local sweep = not residualAfterMove(self)
  -- a battler whose opponent was already knocked out by a move this turn
  -- skips its own residual (HandlePoisonBurnLeechSeed is bypassed when the
  -- move faints the target); snapshot before residual so one side's
  -- residual faint can't suppress the other's
  local playerAlive = self.player.mon.hp > 0
  local enemyAlive = self.enemy.mon.hp > 0
  for _, pair in ipairs({ { self.player, self.enemy, "player", enemyAlive },
                          { self.enemy, self.player, "enemy", playerAlive } }) do
    local b, opp, side, oppAlive = pair[1], pair[2], pair[3], pair[4]
    if sweep and not b.residualDone and b.mon.hp > 0 and oppAlive then
      b.residualDone = true
      local msgs, events = Status.residual(b, opp, self)
      for i, m in ipairs(msgs) do
        self:sayNext(prefixEnemy(self, m, b), events and events[i] or nil)
      end
      -- Same residual anim rows the Gen 1 timing queues, so presentation
      -- has one structured residual beat in either ruleset.
      for _, event in ipairs(events or {}) do
        if event.kind == "residual_poison" or event.kind == "residual_burn" then
          self:animNext("BURN_PSN_ANIM", b.isPlayer, nil, nil, event)
        elseif event.kind == "residual_leech_seed" then
          self:animNext("ABSORB", opp.isPlayer, nil, nil, event)
        end
      end
      if #msgs > 0 then self:drainNext() end -- poison/burn/seed HP moved
      if b.toxicCounter then
        self.sideToxic[side] = b.toxicCounter
      end
      if b.mon.hp <= 0 then
        self:onFaint(b)
      end
    elseif sweep and b.mon.hp <= 0 and not b.faintQueued then
      self:onFaint(b)
    end
    -- the Haze move-forfeit only covers the turn Haze was used; if the
    -- cured mon had already moved, drop the flag before next turn
    b.skipMove = nil
    b.residualDone = nil
    -- CheckNumAttacksLeft (core.asm:683-697): a trapping counter that
    -- hit 0 this turn releases its bit only now, at the end of the turn
    if b.trappingTurns and b.trappingTurns <= 0 then
      b.trappingTurns = nil
    end
  end
  self:applyFieldResiduals()
  self:tickTokens()
  Runtime.emit("battle.turn_ended", { battle = self, turn = self.turnCount or 0 })
end

-- side/field tokens ({ id, turns?, onResidual?, onExpire? }) tick after
-- the residual sweep; with the tables empty this is a nil check per list
local function tickTokenList(battle, tokens, holder)
  if tokens[1] == nil then return end
  for i = #tokens, 1, -1 do
    local token = tokens[i]
    if token.turns then token.turns = token.turns - 1 end
    if token.onResidual then token.onResidual(battle, holder) end
    if token.turns and token.turns <= 0 then
      if token.onExpire then token.onExpire(battle, holder) end
      table.remove(tokens, i)
    end
  end
end

function BattleState:tickTokens()
  for _, side in ipairs(self.sides) do
    tickTokenList(self, side.tokens, side)
  end
  tickTokenList(self, self.field.tokens, self.field)
end

-- ---------------------------------------------------------------------
-- battle animation layer
-- ---------------------------------------------------------------------
--
-- An approximation of the original's subanimation bytecode engine
-- (docs/known-differences.md): the move's real sound (data/moves/sfx.asm
-- via each move's anim table), screen shake / flash for moves whose
-- animation data uses SE_SHAKE_SCREEN / screen-flash effects, target
-- blink on damage, and a faint slide with the cry.  The Poké Ball toss
-- chain (toss/poof/hide/shake/show) rides the queue as anim rows.


require("src.battle.state.fx").install(BattleState, StateShared)
local startPicKind = StateShared.startPicKind
local SLOW_SHAKE_EFFECTS = StateShared.SLOW_SHAKE_EFFECTS

-- move execution pipeline
-- ---------------------------------------------------------------------

-- Mirror DrawHUDsAndHPBars: reveal mon.status on the HUD only after the
-- current action's queued anim/text have played (PoisonEffect sets the
-- bit before PlayCurrentMoveAnimation2 + PrintText, but the HUD redraw
-- waits until after Execute*Move returns).
function BattleState:syncShownStatus()
  for _, b in ipairs({ self.player, self.enemy }) do
    if b then b.shownStatus = b.mon.status end
  end
end

function BattleState:executeAction(user, target, action)
  -- MainInBattleLoop reads wEscapedFromBattle right after Execute*Move and
  -- rets (core.asm:417-421, 456-460): a Teleport/Roar/Whirlwind escape ends
  -- the turn where it lands and the second mover never moves.  self.result
  -- is only ever set once the battle is over (run/win/lose/caught), and the
  -- faint cases are already covered by the HP guard below (#441)
  if self.result then return end
  if user.mon.hp <= 0 or target.mon.hp <= 0 then return end
  -- engine/battle/core.asm:416,454
  -- engine/battle/trainer_ai.asm:453-456
  if user == self.enemy and not user.isPlayer then
    local forced = self.enemyActionForced
    self.enemyActionForced = nil
    if not forced then action = self:trainerAIAction() or action end
  end
  if not action then return end

  local function run()
    -- ghost battles: the ghost never attacks; its whole turn is the
    -- GetOutText (ExecuteEnemyMove -> PrintGhostText, core.asm:5462-5463)
    if self.ghost and not user.isPlayer then
      self:sayNext(self:romLine("_GetOutText"))
      return
    end
    -- engine/battle/core.asm:3089
    if self.ghost and user.isPlayer and action.special ~= "bound"
       and user.mon.status ~= "SLP" and user.mon.status ~= "FRZ" then
      self:sayNext(self:romLine("_ScaredText", displayName(self, user)))
      return
    end

    -- refresh the held-in-place mirror before the status checks (see
    -- lockedAction): the victim is held exactly while the opponent's
    -- trapping bit is set -- including a counter sitting at 0 until the
    -- end-of-turn CheckNumAttacksLeft clear
    user.boundTurns = target.trappingTurns
                      and math.max(1, target.trappingTurns) or nil

    -- wPlayerSelectedMove / wEnemySelectedMove as the status gauntlet
    -- reads it: the locked specials keep continuing the move they
    -- started, so they carry a move id too.  Resolved once here and
    -- handed to every statusInterrupt below, which is where
    -- .TriedToUseDisabledMoveCheck lives (#860).
    local selectedId = action.id
                       or (action.special == "trapping" and user.trapMove)
                       or (action.special == "bide" and "BIDE")
                       or nil

    -- trainer class AI actions (engine/battle/trainer_ai.asm)
    if action.special == "aiItem" then
      self.aiUses = (self.aiUses or 1) - 1
      -- useItem's messages arrive final: its item line prints the raw
      -- nickname on purpose (no "Enemy " in AIPrintItemUseText), so the
      -- prefix splice must not touch them.
      for _, m in ipairs(TrainerAI.useItem(self, action.item)) do
        if type(m) == "table" then
          self:animNext(m.anim, false)
        else
          self:sayNext(m)
        end
      end
      self:drainNext()
      if TrainerAI.playsRestoringSfx(action.item) then
        require("src.core.Sound").play(self.data, "Heal_Ailment")
      end
      return
    end
    if action.special == "aiSwitch" then
      self.aiUses = (self.aiUses or 1) - 1
      local previous = self.enemy
      local oldName = self.enemy.name
      local index = action.index
      -- The outgoing mon stays on the field while the withdraw line
      -- presents (the player switch already defers its swap the same
      -- way); swapping here showed the incoming mon under the recall
      -- text and gave presentation no outgoing mon to recall.
      self:sayNext(self:romLine("_AIBattleWithdrawText",
        self.trainer.name, oldName), TurnEvent.of("recall", previous))
      self:actNext(function()
        self.enemyIndex = index
        self.enemy = makeBattler(self.data, self.enemyParty[index], false)
        -- EnemySendOutFirstMon (core.asm:1314-1315): clears player's trap
        clearTrapping(self.player)
        self:syncSides()
        -- EnemySendOut (core.asm:1276-1289): only the mon on the field
        -- stays flagged
        self.participants = {}
        self:markParticipant()
        Runtime.emit("battle.battler_switched", {
          battle = self, side = self.sides[2], battler = self.enemy,
          previous = previous,
        })
        self.aiUses = self:aiUsesFor()
        markSeen(self.game, self.enemy.mon.species)
        -- EnemySendOut falls into EnemySendOutFirstMon:
        -- TrainerSentOutText, then AnimateSendingOutMon and PlayCry
        -- (core.asm:1276-1434)
        self.enemySendingOut = true
        self:sayNextAuto(self:romLine("_TrainerSentOutText",
          self.trainer.name, self.enemy.name), nil,
          TurnEvent.of("send_out", self.enemy))
        self:actNext(function()
          self.enemySendingOut = false
          self:startGrowIn(self.enemy)
          self:queueEnemySendOutCry(false)
        end)
      end)
      return
    end

    -- special locked actions.  All of them still run the status gauntlet:
    -- CheckPlayerStatusConditions (core.asm:3328-3583) evaluates sleep ->
    -- freeze -> held-in-place -> flinch -> recharge -> disable tick ->
    -- confusion -> paralysis BEFORE the bide/thrash/trapping handling.
    if action.special == "recharge" then
      -- only reaching .HyperBeamCheck consumes the flag (core.asm:3384-
      -- 3392): sleep/freeze/held/flinch keep the mon recharging next turn
      if self:preRechargeChecks(user, target) then return end
      user.mustRecharge = nil
      self:sayNext(self:romLine("_MustRechargeText", displayName(self, user)),
        TurnEvent.of("recharge", user))
      return
    end
    if action.special == "bound" then
      if not target.trappingTurns then
        -- the trap ended earlier this turn: the CANNOT_MOVE selection is
        -- simply lost (ExecutePlayerMove returns immediately on $ff)
        return
      end
      -- sleep/freeze take precedence over the held-in-place message
      if self:statusInterrupt(user, target) then return end
      return
    end
    if action.special == "trapping" then
      if self:statusInterrupt(user, target, selectedId) then return end
      self:continueTrapping(user, target)
      return
    end
    if action.special == "bide" then
      if self:statusInterrupt(user, target, selectedId) then return end
      self:continueBide(user, target)
      return
    end

    if self:statusInterrupt(user, target, selectedId) then return end
    self:performMove(user, target, action, false)
  end
  run()
  -- after announce/anim/effect text (pokered DrawHUDsAndHPBars)
  self:actNext(function() self:syncShownStatus() end)
  -- MainInBattleLoop calls HandlePoisonBurnLeechSeed right after each
  -- Execute*Move (core.asm:426-464): the acting side's poison/burn/leech
  -- seed ticks before the slower mon acts, not at end of round
  if residualAfterMove(self) then
    self:actNext(function() self:residualFor(user, target) end)
  end
end

-- Sleep / confusion onomatopoeia from Check*StatusConditions
-- (core.asm): side-specific SLP_*/CONF_* anims, not the Rest/Amnesia
-- move rows.  Player sleep plays the anim before FastAsleepText;
-- enemy sleep and both confusion sides print the text first.
function BattleState:statusOnomatopoeia(user, kind, event)
  local isPlayer = user.isPlayer
  local anim
  if kind == "sleep" then
    anim = isPlayer and "SLP_PLAYER_ANIM" or "SLP_ANIM"
  else
    anim = isPlayer and "CONF_PLAYER_ANIM" or "CONF_ANIM"
  end
  local text = kind == "sleep"
    and self:romLine("_FastAsleepText", displayName(self, user))
    or self:romLine("_IsConfusedText", displayName(self, user))
  event = event or TurnEvent.of(kind == "sleep" and "asleep" or "confused",
    user)
  if kind == "sleep" and isPlayer then
    self:animNext(anim, isPlayer)
    self:sayNext(text, event)
  else
    self:sayNext(text, event)
    self:animNext(anim, isPlayer)
  end
end

-- Queue status text (+ sleep/confusion FX when `kind` says this is the
-- still-asleep/still-confused line). Wake / snap-out / flinch / etc. stay
-- text-only (kind omitted) -- see Status.beforeMove's own doc comment for
-- why `kind` is structured state, never derived from `msg`.
function BattleState:sayStatusMsg(user, msg, kind, event)
  if kind then
    self:statusOnomatopoeia(user, kind, event)
  else
    self:sayNext(prefixEnemy(self, msg, user), event)
  end
end

-- The pre-recharge slice of CheckPlayerStatusConditions (core.asm:
-- 3328-3382): sleep -> freeze -> held-in-place -> flinch, each losing
-- the turn WITHOUT consuming the recharge flag.  The disable/confusion/
-- paralysis ticks come after the recharge consume in the asm, so they
-- must not run on a recharge turn.  Mirrors Status.beforeMove's early
-- checks (kept there for normal moves).
function BattleState:preRechargeChecks(user, target)
  if user.skipMove then -- Haze forfeit (selected move = CANNOT_MOVE)
    user.skipMove = nil
    return true
  end
  local mon = user.mon
  if mon.status == "SLP" then
    user.sleepTurns = (user.sleepTurns or 1) - 1
    mon.sleepTurns = user.sleepTurns > 0 and user.sleepTurns or nil
    if user.sleepTurns <= 0 then
      mon.status = nil
      self:sayNext(self:romLine("_WokeUpText", displayName(self, user)),
        TurnEvent.of("woke", user))
    else
      self:statusOnomatopoeia(user, "sleep")
    end
    return true
  end
  if mon.status == "FRZ" then
    self:sayNext(self:romLine("_IsFrozenText", displayName(self, user)),
      TurnEvent.of("frozen", user))
    return true
  end
  if target.trappingTurns then
    self:sayNext(self:romLine("_CantMoveText", displayName(self, user)),
      TurnEvent.of("cant_move", user))
    return true
  end
  if user.flinched then
    -- reachable: the turn-start flinch reset is skipped while the
    -- player recharges, so the flinch eats the recharge turn and the
    -- flag survives (the Hyper Beam flinch glitch)
    user.flinched = false
    self:sayNext(self:romLine("_FlinchedText", displayName(self, user)),
      TurnEvent.of("flinched", user))
    return true
  end
  return false
end

-- Runs Status.beforeMove plus the shared interruption bookkeeping;
-- returns true when the user's action is interrupted.
function BattleState:statusInterrupt(user, target, selectedId)
  local canMove, msgs, selfHit, onomatopoeiaKind, onomatopoeiaIndex,
    statusBlockedId, events =
    Status.beforeMove(user, self.rng, self, selectedId)
  -- onomatopoeiaIndex: see Status.beforeMove's doc comment -- not
  -- necessarily the last message in `msgs`.
  for i, m in ipairs(msgs) do
    self:sayStatusMsg(user, m,
      i == onomatopoeiaIndex and onomatopoeiaKind or nil,
      events and events[i] or nil)
  end
  if selfHit then
    -- confusion self-hit (core.asm:3428-3434): clears everything in
    -- status1 except CONFUSED, then HandleSelfConfusionDamage deals a
    -- 40-power typeless hit against the mon's own defense -- with the
    -- OPPONENT's Reflect still applying (the screen check keeps
    -- reading the opponent's battle status)
    local dmg = self:computeDamage(user, user,
                                   { id = "CONFUSED", power = 40, type = "NORMAL", accuracy = 100 },
                                   { rng = self.rng, forceCrit = false, typeless = true,
                                     screens = target })
    self:sayNext(self:romLine("_HurtItselfText"),
      TurnEvent.of("hurt_itself", user))
    -- HandleSelfConfusionDamage (core.asm:3706-3714, enemy side :5807-5811)
    self:animNext("POUND", not user.isPlayer)
    self:clearVolatiles(user, true)
    self:applyDamage(user, dmg)
    if user.mon.hp <= 0 then self:onFaint(user) end
    return true
  end
  if not canMove then
    -- full paralysis (core.asm:3459-3464) clears bide/thrash/charge/
    -- trapping; sleep, freeze, flinch and held-in-place leave every
    -- volatile in place (a sleeping wrapper keeps its victim held).
    -- statusBlockedId, not mon.status == "PAR" -- see Status.beforeMove's
    -- doc comment for why the two differ (#644-class bug).
    if statusBlockedId == "PAR" then
      self:clearVolatiles(user, false)
    end
    return true
  end
  return false
end

-- The status1 volatile clears shared by full paralysis and the
-- confusion self-hit.  selfHit additionally clears INVULNERABLE and
-- FLINCHED (status1 &= CONFUSED); full paralysis does NOT touch
-- INVULNERABLE -- the famous Fly/Dig invulnerability glitch.
function BattleState:clearVolatiles(user, selfHit)
  user.bideTurns, user.bideDamage = nil, nil
  user.thrashTurns, user.thrashMove, user.thrashAnnounced = nil, nil, nil
  user.charging, user.chargeReady = nil, nil
  user.trappingTurns = nil -- the opponent is freed via the live mirror
  if selfHit then
    user.invulnerable = nil
    user.flinched = false
  end
end

-- performMove runs a move (possibly via Metronome/Mirror Move recursion).
-- Decomposed into a staged pipeline over the merged move_effects record:
-- announcement -> callsMove -> charge -> perform -> primary run -> the
-- damaging pipeline (EffectRegistry.runDamaging).

-- Gen 1 status/stat primary effects call PlayCurrentMoveAnimation only
-- after they land; these failure texts print with no animation. Every
-- MoveEffects.primary handler that can fail sets msgs.failed = true on its
-- returned table at the point of return (alongside Substitute's own two,
-- #644) -- replaces an msgs[1] English-substring sniffer that silently
-- stopped suppressing the animation under any translation catalog, same
-- bug class as the sleep/confusion SFX above. One of the old substrings,
-- "is unaffected", never had a live producer reaching this function to
-- begin with (SWITCH_AND_TELEPORT_EFFECT's copy of that text bypasses
-- msgs via battle:cancelMoveAnim() directly).
local function primaryEffectFailed(msgs)
  if not msgs or #msgs == 0 then return true end
  return msgs.failed and true or false
end

-- engine/battle/effects.asm:67, :159, :1158, :712, :1366
-- engine/battle/move_effects/paralyze.asm:40, leech_seed.asm:28
local function statusMissText(self, record, user, target)
  local kind = record and record.missText
  if kind == "didntAffect" then
    return self:romLine("_DidntAffectText", displayName(self, target))
  elseif kind == "butItFailed" then
    return self:romLine("_ButItFailedText")
  elseif kind == "attackMissed" then
    return self:romLine("_AttackMissedText", displayName(self, user))
  elseif kind == "evadedAttack" then
    return self:romLine("_EvadedAttackText", displayName(self, target))
  end
  return self:romLine("_AttackMissedText", displayName(self, user))
end

function BattleState:performMove(user, target, moveInst, isCalled)
  local move = self:moveDef(moveInst)
  if not move then
    Logger.warn("unknown move instance %s", tostring(moveInst.id))
    return
  end
  local record = self:effectRecord(move.effect)

  -- charge release?
  local releasing = user.charging == moveInst and user.chargeReady
  if releasing then
    user.charging, user.chargeReady, user.invulnerable = nil, nil, nil
  end

  -- PP: not for continuations, struggle, called moves, or (under
  -- gen1_faithful) wild/trainer enemies -- pokered DecrementPP only ever
  -- mutates wBattleMonPP / party PP (engine/battle/decrement_pp.asm).
  -- That rule doesn't apply in a link battle: "the enemy" there is a real
  -- human peer independently tracking their own PP the normal way, not an
  -- AI Gen 1 never bothered to decrement -- applying it made each side
  -- silently skip decrementing the OTHER side's PP for the move it just
  -- used, so both simulations' party state diverged by exactly 1 PP on
  -- the very first move either side made, failing the lockstep hash
  -- check turn 1 of literally every link battle.
  local isContinuation = releasing
      or (user.thrashTurns and user.thrashTurns > 0 and moveInst == user.thrashMove)
      or moveInst == user.rageMove
  local enemyUnlimited = not user.isPlayer and self.kind ~= "link"
      and self.ruleset and self.ruleset.enemyUnlimitedPP
  if not isContinuation and not moveInst.struggle and not isCalled
      and not enemyUnlimited then
    moveInst.pp = math.max(0, moveInst.pp - 1)
  end

  self.moveAnimRow = nil
  local moveAnnouncement
  local thrashing = user.thrashTurns and moveInst == user.thrashMove
    and user.thrashAnnounced or false
  if thrashing then
    -- .ThrashingAboutCheck (core.asm:3531-3552)
    self:sayNextAuto(self:romLine("_ThrashingAboutText",
                                  displayName(self, user)))
    user.thrashTurns = user.thrashTurns - 1
    if user.thrashTurns <= 0 then
      user.thrashTurns, user.thrashMove, user.thrashAnnounced = nil, nil, nil
      if not user.confusedTurns then user.confusedTurns = self.rng(2, 5) end
    end
  else
    -- engine/battle/used_move_text.asm:5-6
    self:sayNextAuto(romTexts(self:romLine("_ActorNameText", displayName(self, user)),
      self:romLine("_UsedMove1Text"), self:romLine("_MoveNameText", move.name)))
    moveAnnouncement = self.queue[self.nextInsert]
  end
  -- PlayCurrentMoveAnimation follows the announcement; Mimic (announceAnim
  -- = false) queues it from applyMimic after a successful copy
  if not (record and record.announceAnim == false) then
    self.nextInsert = (self.nextInsert or 0) + 1
    -- ld a, THRASH / ld [wPlayerMoveNum] (core.asm:3534-3535, :5909-5910) #1577
    self.moveAnimRow = { anim = thrashing and "THRASH" or move.id,
                         attackerIsPlayer = user.isPlayer }
    table.insert(self.queue, self.nextInsert, self.moveAnimRow)
  end
  Runtime.emit("battle.move_used", {
    battle = self, user = user, target = target, move = move,
    isCalled = isCalled or false,
  })

  local ctx = EffectRegistry.makeCtx(self, user, target, move, moveInst, isCalled)
  -- .ThrashingAboutCheck jumps past JumpMoveEffect into PlayerCalcMoveDamage
  -- (core.asm:3540), so SpecialEffectsCont never re-runs on a locked turn
  ctx.thrashing = thrashing

  -- Metronome / Mirror Move re-entry; a nil pick means the record
  -- already said its failure text
  if record and record.callsMove then
    local pick = record.callsMove(ctx)
    -- Mirror Move never plays its own anim (MetronomePickMove does;
    -- MirrorMoveCopyMove only reloads the copied move or prints fail)
    if move.id == "MIRROR_MOVE" or not pick then
      self:cancelMoveAnim()
    end
    if pick then
      self:performMove(user, target, { id = pick, pp = 1 }, true)
    end
    return
  end
  user.lastMove = move.id

  -- charge moves: first turn just charges; the text comes from the move
  -- record (chargeText) and the invulnerability from semiInvulnerable,
  -- falling back to the id tables (Fly AND Dig go semi-invulnerable:
  -- ChargeEffect sets INVULNERABLE for both)
  local chargeRequired = record and record.charge ~= nil and not releasing
  if chargeRequired and Runtime.wantsHook("battle.charge_required") then
    local required = Runtime.call("battle.charge_required", function(c)
      return c.charge
    end, {
      battle = self, user = user, target = target, move = move,
      charge = true, isCalled = isCalled or false,
    })
    chargeRequired = required ~= false
  end
  if chargeRequired then
    for i, item in ipairs(self.queue) do
      if item == moveAnnouncement then
        table.remove(self.queue, i)
        if self.nextInsert and i <= self.nextInsert then
          self.nextInsert = self.nextInsert - 1
        end
        break
      end
    end
    self:cancelMoveAnim()
    user.charging = moveInst
    user.chargeReady = true
    local invulnerable = move.semiInvulnerable
    if invulnerable == nil then
      invulnerable = record.charge.invulnerable or move.id == "DIG"
    end
    if invulnerable then
      user.invulnerable = true
    end
    local chargeAnim = record.charge.anim
    if move.id == "DIG" then
      chargeAnim = "SLIDE_DOWN_ANIM"
    elseif record.charge.enemyAnim and not user.isPlayer then
      chargeAnim = record.charge.enemyAnim
    end
    if chargeAnim then
      self:animNext(chargeAnim, user.isPlayer)
    end
    local chargeEvent = TurnEvent.of("charge", user, { moveId = move.id })
    if move.chargeText then
      self:sayNext(Strings(move.chargeText, displayName(self, user)),
        chargeEvent)
    else
      -- engine/battle/effects.asm:1032-1054
      self:sayNext(romTexts(self:romLine("_ChargeMoveEffectText", displayName(self, user)),
        self:romLine(CHARGE_TEXT[move.id] or "_DugAHoleText")), chargeEvent)
    end
    return
  end

  -- fully custom resolution (Bide, Roar/Teleport, Mimic)
  if record and record.perform then
    record.perform(ctx)
    return
  end

  -- pure status moves
  if move.power == 0 and record and record.kind == "primary" and record.run then
    if ENEMY_STAT_DOWN_MISS[move.effect] and not user.isPlayer
       and self.kind ~= "link" and self.rng(0, 255) < 64 then
      self:cancelMoveAnim()
      self:sayNext(statusMissText(self, record, user, target),
        TurnEvent.of("missed", user, { moveId = move.id }))
      return
    end
    -- accuracy-checked status effects run MoveHitTest, which has no
    -- 100%-accuracy early-out (even Thunder Wave misses on the 255
    -- roll) and misses outright against a mid-Fly/Dig target; the
    -- never-miss paths (X ACCURACY) live inside Damage.accuracyRoll
    -- engine/battle/effects.asm:44
    local alreadyAsleep = move.effect == "SLEEP_EFFECT" and target.mon.status == "SLP"
    if record.accuracyChecked and not alreadyAsleep
       and (target.invulnerable
            or not self:accuracyRoll(move, user, target)) then
      -- SleepEffect/PoisonEffect/... call PlayCurrentMoveAnimation only
      -- after the effect lands; a miss skips it
      self:cancelMoveAnim()
      self:sayNext(statusMissText(self, record, user, target),
        TurnEvent.of(record.missText == "didntAffect" and "immune" or "missed",
          record.missText == "didntAffect" and target or user,
          { moveId = move.id }))
      return
    end
    local msgs = record.run(ctx)
    -- Gen 1 status/stat effects animate only when they take effect
    -- (AlreadyAsleep / NothingHappened / ButItFailed print with no anim)
    if primaryEffectFailed(msgs) then
      self:cancelMoveAnim()
    elseif SLOW_SHAKE_EFFECTS[move.effect] and self.moveAnimRow then
      self.moveAnimRow.hit = { animType = user.isPlayer and 6 or 3 }
    end
    local first = 1
    -- engine/battle/move_effects/heal.asm:42
    if msgs.restLead and self.moveAnimRow then
      local row = self.moveAnimRow
      for i, item in ipairs(self.queue) do
        if item == row then
          table.remove(self.queue, i)
          if self.nextInsert and i <= self.nextInsert then
            self.nextInsert = self.nextInsert - 1
          end
          break
        end
      end
      self:sayNext(msgs[1], msgs.events and msgs.events[1] or nil)
      self.nextInsert = (self.nextInsert or 0) + 1
      table.insert(self.queue, self.nextInsert, row)
      first = 2
    end
    -- engine/battle/move_effects/heal.asm:99
    if msgs.hpBarFirst then self:drainNext() end
    for i = first, #msgs do
      self:sayNext(msgs[i], msgs.events and msgs.events[i] or nil)
    end
    if not msgs.hpBarFirst then self:drainNext() end
    return
  end
  if move.power == 0 and not (record and record.kind == "full") then
    MoveEffects.warnUnknown(move.effect)
    self:cancelMoveAnim()
    self:sayNext(self:romLine("_ButItFailedText"))
    return
  end

  -- damaging pipeline, driven by the record's stage callbacks
  EffectRegistry.runDamaging(self, ctx, record)
end

function BattleState:continueTrapping(user, target)
  -- engine/battle/core.asm:3642
  self:sayNextAuto(self:romLine("_AttackContinuesText", displayName(self, user)),
    nil, TurnEvent.of("trap", target, { moveId = user.trapMove }))
  -- .MultiturnMoveCheck (core.asm:3554-3566) prints AttackContinuesText
  -- then jumps to GetPlayerAnimationType, so the trapping move's full
  -- animation replays each locked turn (same damage, animation shown).
  -- Mirror performMove's anim row (BattleState.lua ~1307), with the
  -- applying-attack shake GetPlayerAnimationType picks (core.asm:3159 /
  -- :5555 -- a trapping move's effect is nonzero, so type 5 / 2) (#1653).
  if user.trapMove then
    self.nextInsert = (self.nextInsert or 0) + 1
    table.insert(self.queue, self.nextInsert,
                 { anim = user.trapMove, attackerIsPlayer = user.isPlayer,
                   hit = { animType = user.isPlayer and 5 or 2,
                           sfx = user.trapHitSfx } })
  end
  -- the counter can sit at 0 until the END of the turn: the trapping
  -- bit is only cleared by CheckNumAttacksLeft (core.asm:439/467)
  -- after BOTH battlers acted, so a slower victim is still held
  -- through the attacker's final hit (endOfTurn nils it)
  user.trappingTurns = user.trappingTurns - 1
  self:applyDamage(target, user.trapDamage or 1)
  self:handleBuildingRage(target)
  if target.mon.hp <= 0 then self:onFaint(target) end
end

function BattleState:continueBide(user, target)
  user.bideTurns = user.bideTurns - 1
  -- engine/battle/core.asm:3499
  if user.bideTurns > 0 then return end
  self:sayNext(self:romLine("_UnleashedEnergyText", displayName(self, user)))
  local dmg = (user.bideDamage or 0) * 2
  user.bideTurns, user.bideDamage = nil, nil
  -- engine/battle/core.asm:3521
  if dmg <= 0 then
    self:cancelMoveAnim()
    self:sayNext(self:romLine("_AttackMissedText", displayName(self, user)))
    return
  end
  -- .UnleashEnergy (core.asm:3501-3529) re-points wPlayerMoveNum at BIDE
  -- and rejoins HandleIfPlayerMoveMissed, so BIDE's own animation plays
  -- here, after UnleashedEnergyText and before the damage (#375)
  self:animNext("BIDE", user.isPlayer)
  self:applyDamage(target, dmg)
  self:handleBuildingRage(target)
  if target.mon.hp <= 0 then self:onFaint(target) end
end

function BattleState:selfDestruct(user)
  user.mon.hp = 0
  self:onFaint(user)
end

-- Applies damage honoring Substitute and Bide storage; returns the
-- amount that counts as dealt (for recoil/drain).
function BattleState:applyDamage(target, dmg)
  if target.substituteHP then
    target.substitutePending = nil
    target.substituteHP = target.substituteHP - dmg
    -- engine/battle/core.asm:4857
    self:sayNext(self:romLine("_SubstituteTookDamageText", displayName(self, target)),
      TurnEvent.of("substitute_hit", target))
    if target.substituteHP <= 0 then
      target.substituteHP = nil
      -- engine/battle/core.asm:4884
      self:sayNext(self:romLine("_SubstituteBrokeText", displayName(self, target)),
        TurnEvent.of("substitute_broke", target))
    end
    return dmg
  end
  local dealt = math.min(dmg, target.mon.hp)
  target.mon.hp = target.mon.hp - dealt
  if dealt > 0 then self:drainNext(target, target.mon.hp) end -- animate the bar down
  if target.bideTurns then
    target.bideDamage = (target.bideDamage or 0) + dealt
  end
  return dealt
end

-- engine/battle/move_effects/recoil.asm:28
function BattleState:applyRecoil(user, recoil)
  local mon = user.mon
  local before = mon.hp
  mon.hp = math.max(0, mon.hp - recoil)
  if mon.hp ~= before then self:drainNext(user, mon.hp) end
  self:sayNext(self:romLine("_HitWithRecoilText", displayName(self, user)))
end

-- engine/battle/core.asm:4913
function BattleState:handleBuildingRage(target)
  if not target.rageMove or target.mon.hp <= 0 then return end
  if (target.stages.attack or 0) >= 6 then return end
  self:sayNext(self:romLine("_BuildingRageText", displayName(self, target)),
    TurnEvent.of("rage", target, { stages = 1 }))
  local msgs = MoveEffects.changeStage(self, target, "attack", 1, false)
  for i, m in ipairs(msgs) do
    self:sayNext(m, msgs.events and msgs.events[i] or nil)
  end
end



function BattleState:openParty()
  self.phase = "messages"
  self.afterQueue = "menu"
  self:ui(function()
    return self:buildScreen("PartyMenu", {
      battle = self,
      party = self:playerPartyView(),
      keepOpen = true,
      onSwitch = function(mon, menu)
        -- PartyMenuOrRockOrRun's SWITCH .partyMonDeselected (core.asm:2396-2408)
        local refusal
        if mon == self.player.mon then
          refusal = self:romLine("_AlreadyOutText", self.player.name)
        elseif mon.hp <= 0 then
          refusal = self:romLine("_NoWillText")
        end
        if refusal then
          if menu then
            menu:refuse(refusal)
          else
            self:say(refusal)
            self:act(function() self:openParty() end)
          end
          return
        end
        if menu then menu:close() end
        self:resolveSwitch(mon)
      end,
    })
  end)
end

-- PlayBattleVictoryMusic (core.asm:959-967) + EndLowHealthAlarm
-- (core.asm:864-872): winning stops the low-health alarm and disables
-- it for the rest of the battle (wLowHealthAlarmDisabled), then starts
-- the victory theme once; gym leaders and the final rival share
-- MUSIC_DEFEATED_GYM_LEADER (core.asm:917-926).
function BattleState:playVictoryMusic()
  require("src.core.Sound").stopLoop("Low_Health_Alarm")
  self.lowHealthAlarmDisabled = true
  if self.victoryMusicPlayed then return end
  self.victoryMusicPlayed = true
  local kind = self.musicKind or "wild"
  -- engine/battle/core.asm:917
  if kind == "final" or self.isGymLeader then
    kind = "gym"
  elseif kind == "gym" then
    kind = "trainer"
  end
  require("src.core.Music").playVictory(self.data, kind)
end

function BattleState:finish()
  if self.payDay and self.result == "win" then
    self.game.save.money = self.game.save.money + self.payDay
    self:say(self:romLine("_PickUpPayDayMoneyText", self.game.save.player.name, self.payDay))
    self.payDay = nil
    self.afterQueue = "finish"
    self.phase = "messages"
    return
  end
  -- EndOfBattle runs EvolutionAfterBattle on the battle screen, before the
  -- GBPalWhiteOut back to the map (end_of_battle.asm:42-45) (#1656, #213)
  if not self.evolutionsChecked then
    self.evolutionsChecked = true
    require("src.pokemon.Evolution").checkParty(self.game,
      function() self:finish() end, self.leveledUp)
    return
  end
  -- engine/battle/end_of_battle.asm:49
  if not self.pikachuMoodChecked then
    self.pikachuMoodChecked = true
    if self.kind == "link" or (not self.demo and (self.result == "win"
       or (self.result == "run" and not self.playerRan))) then
      require("src.world.PikachuFollower").moodAfterBattle(self.game.save)
    end
  end
  -- Invariant: a battle can never hand the overworld a party with nothing
  -- healthy in it -- except the Oak's Lab starter rival, where pret skips
  -- the blackout and OaksLabRivalEndBattleScript HealParty's immediately.
  -- afterBattle only revives and warps to the heal point on a normal
  -- "lose", so any other result here strands the player at 0 HP with no
  -- way back -- an unrecoverable state, not merely a wrong one.
  -- playerMonFainted is the path that should have caught this; if we land
  -- here it did not, so say so rather than silently papering over it.
  -- The old-man / PROF.OAK demo also skips it: the party never fought
  -- (Yellow's Pallet intro runs before the player owns a mon at all).
  if self.kind ~= "link" and self.result ~= "lose" and not self.demo
     and not Party.firstHealthy(self:playerPartyView()) then
    Logger.warn("battle finished %s with no healthy party; forcing blackout",
                tostring(self.result))
    self.result = "lose"
  end
  self.lockedBall = nil
  -- pokered never writes Mimic's copy into the party struct; leaving
  -- battle discards the battle copy, so the original ids come back
  self:restoreMimicked(self.player)
  self:restoreMimicked(self.enemy)
  -- end_of_battle.asm clears wLowHealthAlarm at battle teardown
  require("src.core.Sound").stopLoop("Low_Health_Alarm")
  if self.result == "lose" and self.kind ~= "link" and not self.demo
     and not BattleState.isOaksLabStarterRival(self) then
    local game, onFinish, Music = self.game, self.onFinish, require("src.core.Music")
    -- engine/battle/end_of_battle.asm:72
    self.blackoutBlank = true
    -- home/overworld.asm:759
    game.stack:push(require("src.render.Transition").new(game, function()
      Music.restoreMap(self.data)
      game.stack:pop()
      Runtime.emit("battle.ended", { battle = self, result = "lose" })
      game.blackoutFaded = true
      if onFinish then onFinish("lose") end
      game.blackoutFaded = nil
    end, nil, false, { frames = require("src.core.Timing").FADE_OUT_TO_BLACK,
                       framesIn = 0, hold = 110 }))
    -- home/overworld.asm:760
    Music.fadeOut(8)
    return
  end
  -- the victory theme already started when the win was decided
  -- (FaintEnemyPokemon .wild_win / TrainerBattleVictory) and loops until
  -- the battle screen closes; leaving battle brings back the map theme,
  -- like the overworld reload's PlayDefaultMusicFadeOutCurrent
  -- (home/overworld.asm:2343-2348)
  -- engine/battle/core.asm:928
  if not (self.result == "win" and self.musicKind == "final") then
    require("src.core.Music").restoreMap(self.data)
  end
  self.game.stack:pop()
  Runtime.emit("battle.ended", { battle = self, result = self.result or "run" })
  -- Coming back from the battle screen is a fade, not a cut: EnterMap sees
  -- BIT_BATTLE_OVER_OR_BLACKOUT set and runs MapEntryAfterBattle
  -- (home/overworld.asm:22, :749-753) = GBFadeInFromWhite.  This is the one
  -- choke point every battle -- wild, trainer, walk-up, scripted, link --
  -- passes through on its way out, so the fade is guaranteed here rather
  -- than depending on each caller having wrapped onFinish correctly.
  local result = self.result or "run"
  local onFinish = self.onFinish
  if result == "lose" then
    -- .battleOccurred skips the faint check in OAKS_LAB and re-enters the map
    -- through MapEntryAfterBattle (home/overworld.asm:343-352) (#1721)
    if BattleState.isOaksLabStarterRival(self) then
      self.game.stack:push(require("src.render.Transition").battleReturn(
        self.game, function() if onFinish then onFinish(result) end end))
      return
    end
    -- the blackout path warps to the heal point with its own transition
    if onFinish then onFinish(result) end
    return
  end
  self.game.stack:push(require("src.render.Transition").battleReturn(self.game,
    function() if onFinish then onFinish(result) end end))
end


StateShared.displayName = displayName
StateShared.prefixEnemy = prefixEnemy
StateShared.StatBox = StatBox
StateShared.makeBattler = makeBattler
StateShared.markSeen = markSeen
StateShared.stampOT = stampOT
StateShared.markOwned = markOwned
StateShared.clearTrapping = clearTrapping
StateShared.sendOutMonCursors = sendOutMonCursors
require("src.battle.state.faint_exp").install(BattleState, StateShared)
require("src.battle.state.catching_safari").install(BattleState, StateShared)
require("src.battle.state.render").install(BattleState, StateShared)
local balls = StateShared.balls

return BattleState
