-- Módulo de animaciones, efectos de golpe, paletas y movimiento de sprites para BattleState.
local Runtime = require("src.mods.Runtime")
local Timing = require("src.core.Timing")

local M = {}

function M.install(BattleState, S)
  local objPicPalette = S.objPicPalette
  local objPic = S.objPic
  local shownHP = S.shownHP

-- the OPTIONS animation toggle (sounds always play)
function BattleState:animationsOn()
  local o = self.game.save.options
  return not o or o.animations ~= false
end

-- Drop the announcement-time move-anim row.  Gen 1 queues PlayMoveAnimation
-- only after MoveHitTest / the effect lands (HandleIfPlayerMoveMissed skips
-- it on a miss unless EXPLODE_EFFECT); we insert early for blink attachment
-- and peel it back on miss/fail paths.
-- Dig/Fly charge leaves the user pic hidden (SLIDE_DOWN / TELEPORT); the
-- second-turn DIG/FLY anim restores it via SE_SLIDE_MON_UP / SE_SHOW_MON_PIC.
-- Cancelling that row on miss/immune would otherwise leave the digger
-- invisible until another anim's resetPicFx (#100).
function BattleState:cancelMoveAnim()
  local row = self.moveAnimRow
  if not row then return end
  self.moveAnimRow = nil
  if row.anim == "DIG" or row.anim == "FLY" then
    local user = row.attackerIsPlayer and self.player or self.enemy
    local pf = user and self.picFx and self.picFx[user]
    if pf then pf.hidden = nil end
  end
  for i, item in ipairs(self.queue) do
    if item == row then
      table.remove(self.queue, i)
      if self.nextInsert and i <= self.nextInsert then
        self.nextInsert = self.nextInsert - 1
      end
      return
    end
  end
end

-- ------------------------------------------------------------------
-- special-effect (SE_*) implementations.  Palette effects are BGP
-- shade maps ({[i] = shade color index i displays as}); on the SGB the
-- colorizer colors the REMAPPED shade, so the zone palettes are
-- permuted through the active map (engine/battle/animations.asm
-- SetAnimationBGPalette / AnimationFlashScreen / ...ScreenLong).
-- ------------------------------------------------------------------

local BGP_IDENTITY = { [0] = 0, 1, 2, 3 }              -- $e4
local BGP_INVERT   = { [0] = 3, 2, 1, 0 }              -- $1b (flash phase 1)
local BGP_WHITE    = { [0] = 0, 0, 0, 0 }              -- $00 (flash phase 2)
local BGP_DARK     = { [0] = 3, 3, 2, 1 }              -- $6f DarkScreenPalette
local BGP_LIGHT    = { [0] = 0, 0, 1, 2 }              -- $90 LightScreenPalette
local BGP_DARKEN_SGB  = { [0] = 0, 1, 3, 3 }           -- $f4
local BGP_DARKEN_MONO = { [0] = 1, 2, 3, 3 }           -- $f9

-- engine/battle/animations.asm:1090
-- pokeyellow/engine/gfx/palettes.asm:543
local function onSgb()
  return not require("src.render.PaletteFX").runsNotSGB()
end

-- FlashScreenLongSGB (animations.asm:1010): 12 BGP values per cycle,
-- 3 cycles; the first cycle holds each for 2 frames, the rest for 1
-- (FlashScreenLongDelay)
local FLASH_LONG_SGB = {
  { [0] = 0, 2, 3, 3 }, { [0] = 0, 3, 3, 3 }, { [0] = 3, 3, 3, 3 },
  { [0] = 0, 3, 3, 3 }, { [0] = 0, 2, 3, 3 }, { [0] = 0, 1, 2, 3 },
  { [0] = 0, 0, 1, 2 }, { [0] = 0, 0, 0, 1 }, { [0] = 0, 0, 0, 0 },
  { [0] = 0, 0, 0, 1 }, { [0] = 0, 0, 1, 2 }, { [0] = 0, 1, 2, 3 },
}

-- engine/battle/animations.asm:994
local FLASH_LONG_MONO = {
  { [0] = 1, 2, 3, 3 }, { [0] = 2, 3, 3, 3 }, { [0] = 3, 3, 3, 3 },
  { [0] = 2, 3, 3, 3 }, { [0] = 1, 2, 3, 3 }, { [0] = 0, 1, 2, 3 },
  { [0] = 0, 0, 1, 2 }, { [0] = 0, 0, 0, 1 }, { [0] = 0, 0, 0, 0 },
  { [0] = 0, 0, 0, 1 }, { [0] = 0, 0, 1, 2 }, { [0] = 0, 1, 2, 3 },
}

-- the shade map in force this frame (a running flash wins over the
-- persistent palette)
function BattleState:activeBgp()
  local fx = self.fx
  if not fx then return nil end
  local seq = fx.bgpSeq
  if seq then
    local st = seq.steps[seq.idx]
    if st then return st.map end
  end
  return fx.bgp
end

-- per-battler pic effect state (offsets/hides driven by the SE rows)
function BattleState:picFxFor(battler)
  if not battler then return nil end
  self.picFx = self.picFx or {}
  local pf = self.picFx[battler]
  if not pf then
    pf = { ox = 0, oy = 0 }
    self.picFx[battler] = pf
  end
  return pf
end

-- transient pic effects reset when a new animation row starts (each
-- PlayAnimation redraws from a clean slate); `minimized` survives --
-- the minimize sprite replaces the pic DATA until reload. Dig/Fly's
-- charge hide is a cleared tilemap that must survive until SE_SHOW_* /
-- SE_SLIDE_MON_UP (or cancelMoveAnim on a missed Dig/Fly release):
-- clearing it here made Dig pop in before emerge and wrap/bounce (#100).
function BattleState:resetPicFx()
  if not self.picFx then return end
  local digFly = self.animName == "DIG" or self.animName == "FLY"
  local digFlyUser = digFly and (self.animAttackerIsPlayer
                                 and self.player or self.enemy) or nil
  for battler, pf in pairs(self.picFx) do
    pf.kind, pf.t = nil, nil
    pf.ox, pf.oy = 0, 0
    local keepHide = battler.invulnerable or battler == digFlyUser
      or pf.persistHide
    if not keepHide then
      pf.hidden = nil
    end
  end
end

-- the battler an SE row's routine acts on: "the mon" is the attacker's
-- side; the SE_*_ENEMY_* variants run through CallWithTurnFlipped
function BattleState:animFxBattler(flipped)
  local isPlayer = self.animAttackerIsPlayer
  if flipped then isPlayer = not isPlayer end
  return isPlayer and self.player or self.enemy
end

-- a row's sound byte is a move id: GetMoveSound plays its
-- MoveSoundTable sfx with the pitch/tempo modifier bytes; for the
-- GROWL/ROAR animations (IsCryMove) it plays the attacker's cry, with
-- the move's own pitch/tempo bytes (from its own row, soundMove ==
-- self.animName for these) layered on as the extra shift
function BattleState:playAnimSound(soundMove)
  local Sound = require("src.core.Sound")
  local mdef = self.data.moves[soundMove]
  if self.animName == "GROWL" or self.animName == "ROAR" then
    local attacker = self:animFxBattler(false)
    if attacker then
      Sound.playMoveCry(self.data, attacker.mon.species,
                         mdef and mdef.anim and mdef.anim.tempo)
    end
    return
  end
  if mdef and mdef.anim then
    if Sound.playMove then
      Sound.playMove(self.data, mdef.anim)
    else
      Sound.play(self.data, mdef.anim.sound)
    end
  end
end

local function startPicKind(pf, kind)
  if not pf then return end
  pf.kind, pf.t = kind, 0
  pf.hidden, pf.persistHide = nil, nil
end

-- engine/gfx/screen_effects.asm:40
local function fastShakeProg(b)
  local prog = { { dx = b, frames = 5 }, { dx = 0, frames = 4 } }
  for i = b - 1, 1, -1 do
    prog[#prog + 1] = { dx = 0, frames = 5 }
    prog[#prog + 1] = { dx = i, frames = 4 }
  end
  return prog
end

-- AnimationShakeScreenHorizontallySlow (engine/battle/animations.asm:526):
-- rWX creeps 1px right every 2 frames b times, then back down to 0, c times
-- over.  Silent -- this is the non-damaging move's feedback.
local function slowShakeProg(b, c)
  local prog = {}
  for _ = 1, c do
    for i = 1, b do prog[#prog + 1] = { dx = i, frames = 2 } end
    for i = b - 1, 0, -1 do prog[#prog + 1] = { dx = i, frames = 2 } end
  end
  return prog
end

-- Route one AnimPlayer event into the fx layer.  Frame counts and
-- amplitudes are the routines' own (engine/battle/animations.asm;
-- shakes: engine/gfx/screen_effects.asm).
function BattleState:applyAnimEffect(ev)
  self.fx = self.fx or {}
  local fx = self.fx
  if ev.sound then
    self:playAnimSound(ev.sound)
  end
  local e = ev.effect
  if not e then return end

  if e == "SFX_BALL_TOSS" then
    -- pokered/engine/battle/animations.asm:694
    require("src.core.Sound").play(self.data, "Ball_Toss")
  elseif e == "SFX_TINK" then
    -- each ball shake opens with a tink (DoBallShakeSpecialEffects)
    require("src.core.Sound").play(self.data, "Tink")

  -- ---------------------------------------------- palette effects
  elseif e == "SE_DARK_SCREEN_PALETTE" then
    fx.bgp = BGP_DARK
  elseif e == "SE_LIGHT_SCREEN_PALETTE" then
    fx.bgp = BGP_LIGHT
  elseif e == "SE_DARKEN_MON_PALETTE" then
    fx.bgp = onSgb() and BGP_DARKEN_SGB or BGP_DARKEN_MONO
  elseif e == "SE_RESET_SCREEN_PALETTE" then
    fx.bgp = nil
  elseif e == "SE_DARK_SCREEN_FLASH" then
    -- AnimationFlashScreen: 2 frames inverted, 2 frames white, restore
    fx.bgpSeq = { steps = { { map = BGP_INVERT, frames = 2 },
                            { map = BGP_WHITE, frames = 2 } },
                  idx = 1, left = 2 }
  elseif e == "SE_FLASH_SCREEN_LONG" then
    local steps = {}
    local maps = onSgb() and FLASH_LONG_SGB or FLASH_LONG_MONO
    for cycle = 1, 3 do
      for _, m in ipairs(maps) do
        steps[#steps + 1] = { map = m, frames = (cycle == 1) and 2 or 1 }
      end
    end
    fx.bgpSeq = { steps = steps, idx = 1, left = steps[1].frames }

  -- ---------------------------------------------- screen shakes
  elseif e == "SE_SHAKE_SCREEN" then
    fx.shakeProg = fastShakeProg(8)
  elseif e == "SE_ROCK_SLIDE_SHAKE" then
    -- DoRockSlideSpecialEffects: 1px horizontal then vertical rumble
    fx.shakeProg = { { dx = 1, frames = 5 }, { dx = 0, frames = 4 },
                     { dy = 1, frames = 3 }, { dy = 0, frames = 3 } }
  elseif e == "SE_SHAKE_ENEMY_HUD" then
    -- engine/battle/animations.asm:2472
    local prog = { { dx = 0, frames = 19 } }
    for _ = 1, 8 do
      prog[#prog + 1] = { dx = 2, frames = 2 }
      prog[#prog + 1] = { dx = -2, frames = 2 }
    end
    fx.hudShakeProg = prog
  elseif e == "SE_WAVY_SCREEN" then
    -- AnimationWavyScreen: 255 outer passes, two per displayed frame
    -- (animations.asm:1884-1903), walking WavyScreenLineOffsets
    fx.wavy = { left = 128, phase = 0 }

  -- ---------------------------------------------- mon pic effects
  elseif e == "SE_SLIDE_MON_OFF" then
    startPicKind(self:picFxFor(self:animFxBattler(false)), "slideOff")
  elseif e == "SE_SLIDE_ENEMY_MON_OFF" then
    startPicKind(self:picFxFor(self:animFxBattler(true)), "slideOff")
  elseif e == "SE_SLIDE_MON_HALF_OFF" then
    startPicKind(self:picFxFor(self:animFxBattler(false)), "slideHalf")
  elseif e == "SE_SLIDE_MON_UP" then
    startPicKind(self:picFxFor(self:animFxBattler(false)), "slideUp")
  elseif e == "SE_SLIDE_MON_DOWN" then
    startPicKind(self:picFxFor(self:animFxBattler(false)), "slideDown")
  elseif e == "SE_SLIDE_MON_DOWN_AND_HIDE" then
    local pf = self:picFxFor(self:animFxBattler(false))
    startPicKind(pf, "slideDownHide")
    -- engine/battle/animations.asm:1757-1777
    if pf then pf.persistHide = true end
  elseif e == "SE_SHAKE_BACK_AND_FORTH" then
    startPicKind(self:picFxFor(self:animFxBattler(false)), "shakeBF")
  elseif e == "SE_BOUNCE_UP_AND_DOWN" then
    startPicKind(self:picFxFor(self:animFxBattler(false)), "bounce")
  elseif e == "SE_SQUISH_MON_PIC" then
    startPicKind(self:picFxFor(self:animFxBattler(false)), "squish")
  elseif e == "SE_BLINK_MON" then
    startPicKind(self:picFxFor(self:animFxBattler(false)), "blink")
  elseif e == "SE_BLINK_ENEMY_MON" then
    startPicKind(self:picFxFor(self:animFxBattler(true)), "blink")
  elseif e == "SE_MOVE_MON_HORIZONTALLY" then
    -- redraw one tile inward: player pic at hlcoord 2,5 (from 1,5),
    -- enemy pic at 11,0 (from 12,0)
    local b = self:animFxBattler(false)
    local pf = self:picFxFor(b)
    if pf then
      pf.kind, pf.hidden, pf.persistHide = nil, nil, nil
      pf.ox = b.isPlayer and 8 or -8
      pf.oy = 0
    end
  elseif e == "SE_RESET_MON_POSITION" then
    local pf = self:picFxFor(self:animFxBattler(false))
    if pf then
      pf.kind, pf.hidden, pf.ox, pf.oy = nil, nil, 0, 0
    end
  elseif e == "SE_SHOW_MON_PIC" then
    local pf = self:picFxFor(self:animFxBattler(false))
    if pf then pf.kind, pf.hidden, pf.persistHide, pf.ox, pf.oy = nil, nil, nil, 0, 0 end
  elseif e == "SE_SHOW_ENEMY_MON_PIC" then
    local pf = self:picFxFor(self:animFxBattler(true))
    if pf then pf.kind, pf.hidden, pf.persistHide, pf.ox, pf.oy = nil, nil, nil, 0, 0 end
  elseif e == "SE_HIDE_MON_PIC" or e == "SE_HIDE_ATTACKER_PIC" then
    local pf = self:picFxFor(self:animFxBattler(false))
    if pf then pf.kind, pf.hidden = nil, true end
  elseif e == "SE_HIDE_ENEMY_MON_PIC" then
    local pf = self:picFxFor(self:animFxBattler(true))
    if pf then pf.kind, pf.hidden = nil, true end
  elseif e == "SE_MINIMIZE_MON" then
    -- the pic data is replaced by the tiny MinimizedMonSprite blob
    local pf = self:picFxFor(self:animFxBattler(false))
    if pf then
      pf.kind, pf.hidden = nil, nil
      pf.minimized = true
    end
  elseif e == "SE_FLASH_MON_PIC" or e == "SE_FLASH_ENEMY_MON_PIC" then
    -- ChangeMonPic reloads the mon's own pic (clears a minimize)
    local pf = self:picFxFor(self:animFxBattler(e == "SE_FLASH_ENEMY_MON_PIC"))
    if pf then pf.kind, pf.hidden, pf.minimized, pf.persistHide = nil, nil, nil, nil end
  elseif e == "SE_TRANSFORM_MON" then
    -- AnimationTransformMon redraws the user as the opposing species
    local user = self:animFxBattler(false)
    local target = self:animFxBattler(true)
    if user and target and self.speciesSprite then
      user.sprite = self:speciesSprite(target.mon.species, user.isPlayer)
                    or user.sprite
      local pf = self:picFxFor(user)
      if pf then pf.minimized = nil end
    end
  elseif e == "SE_SUBSTITUTE_MON" then
    -- ../pokered/engine/battle/animations.asm:1936-1973
    local b = self:animFxBattler(false)
    if b then
      b.substitutePending = nil
      local pf = self:picFxFor(b)
      if pf then pf.kind, pf.hidden, pf.ox, pf.oy = nil, nil, 0, 0 end
    end
  end
end

-- engine/battle/animations.asm:2639 PlayApplyingAttackSound
-- -> home/delay.asm:15 WaitForSoundToFinish
function BattleState:holdForMoveSfx()
  local hit = self.pendingHit
  local t = hit and hit.animType
  if hit and not t and hit.blink then t = hit.blink.isPlayer and 1 or 4 end
  -- engine/battle/animations.asm:492-499
  if not (t == 1 or t == 2 or t == 4 or t == 5)
     or self:lowHealthAlarmActive() then
    self.hitSfxWait = nil
    return false
  end
  local Sound = require("src.core.Sound")
  if not (Sound.moveSfxBusy and Sound.moveSfxBusy()) then
    self.hitSfxWait = nil
    return false
  end
  if not self.hitSfxWait then
    local budget = Sound.moveSfxWaitFrames and Sound.moveSfxWaitFrames() or 0
    local cap = 180 * (Sound.rate and Sound.rate() or 1)
    self.hitSfxWait = math.max(0, math.min(budget, cap))
  end
  if self.hitSfxWait <= 0 then
    self.hitSfxWait = nil
    return false
  end
  self.hitSfxWait = self.hitSfxWait - 1
  return true
end

-- The post-animation applying-attack feedback (PlayApplyingAttackAnimation
-- -> AnimationTypePointerTable, engine/battle/animations.asm:475-524).
-- hit.animType is wAnimationType, 1..6:
--   1 enemy damaging, no added effect   ShakeScreenVertically (b=8)
--   2 enemy damaging, added effect      fast horizontal shake, b=8
--   3 enemy non-damaging                slow horizontal shake, b=6, c=2
--   4 player damaging, no added effect  BlinkEnemyMonSprite
--   5 player damaging, added effect     fast horizontal shake, b=2
--   6 player non-damaging               slow horizontal shake, b=3, c=2
-- Types 3 and 6 are silent; the rest open with PlayApplyingAttackSound,
-- which is the damage sound hit.sfx already carries.  Only 1 and 4 were
-- implemented, so every move with an added effect blinked (or shook
-- vertically) instead of shaking sideways and every status move showed
-- nothing at all -- Bubblebeam, Confusion, Hypnosis (#354).  A hold keeps
-- the queue still until the effect finishes.
function BattleState:applyHitFx(hit)
  self.fx = self.fx or {}
  -- rows queued before animType existed carry only the blink target
  local t = hit.animType
  if not t and hit.blink then t = hit.blink.isPlayer and 1 or 4 end
  if hit.sfx then
    local Sound = require("src.core.Sound")
    -- EffectRegistry hands the row the PlayApplyingAttackSound sound WITH its
    -- wFrequencyModifier byte, so it goes through the same pitch/tempo path
    -- move sounds use (#826).  A bare string -- an older row, or a mod that
    -- built its own hit fx -- still plays unmodified.
    if type(hit.sfx) == "table" then
      Sound.playMove(self.data, hit.sfx)
    else
      Sound.play(self.data, hit.sfx)
    end
  end
  if not t then return end
  if t == 1 then
    -- PredefShakeScreenVertically b=8: the window drops by b for 3 frames
    -- then home for 3, b counting down
    local prog = {}
    for b = 8, 1, -1 do
      prog[#prog + 1] = { dy = b, frames = 3 }
      prog[#prog + 1] = { dy = 0, frames = 3 }
    end
    self.fx.shakeProg = prog
    self.waitFrames = Timing.SHAKE_VERTICAL -- the predef blocks until it settles
  elseif t == 2 then
    self.fx.shakeProg = fastShakeProg(8)
    self.waitFrames = Timing.SHAKE_HORIZ_HEAVY
  elseif t == 3 then
    self.fx.shakeProg = slowShakeProg(6, 2)
    self.waitFrames = Timing.SHAKE_HORIZ_SLOW
  elseif t == 4 then
    if hit.blink then
      -- AnimationBlinkMon: 6 iterations of hide/5 frames/show/5 frames.
      -- This is the animation for every plain damaging move the player
      -- uses, and it ran at a third of its length.
      self.fx.blink = { target = hit.blink, frames = Timing.BLINK_MON }
      self.waitFrames = Timing.BLINK_MON
    end
  elseif t == 5 then
    self.fx.shakeProg = fastShakeProg(2)
    self.waitFrames = Timing.SHAKE_HORIZ_LIGHT
  elseif t == 6 then
    self.fx.shakeProg = slowShakeProg(3, 2)
    self.waitFrames = Timing.SHAKE_HORIZ_SLOW2
  end
end

-- Primary status effects whose pokered handler ends in
-- PlayCurrentMoveAnimation2 (engine/battle/effects.asm:1448), which sets
-- wAnimationType 6 on the player's turn and 3 on the enemy's: sleep,
-- poison, confuse, disable and the primary stat-down effects.  Every other
-- primary effect goes through PlayCurrentMoveAnimation and leaves the type
-- at 0 (no applying animation): paralysis (FreezeBurnParalyzeEffect),
-- leech seed, the stat-UP effects, Splash.  Side-effect stat drops are
-- skipped too -- UpdateLoweredStatDone bails out for them because the
-- damaging move's own type 2/5 shake already played.
local SLOW_SHAKE_EFFECTS = {
  SLEEP_EFFECT = true, POISON_EFFECT = true, CONFUSION_EFFECT = true,
  DISABLE_EFFECT = true,
  ATTACK_DOWN1_EFFECT = true, DEFENSE_DOWN1_EFFECT = true,
  DEFENSE_DOWN2_EFFECT = true, SPEED_DOWN1_EFFECT = true,
  ACCURACY_DOWN1_EFFECT = true,
}

-- AnimateSendingOutMon (core.asm:6801-6838): the mon grows out of the
-- ball -- a 3-frame ball beat, 4 frames of the pic at 3/7 scale (a 3x3
-- block of its 7x7 tiles), 5 frames at 5/7 (5x5), then full size.
-- Queues a hold so the text stays up while it grows.  Runs inside a
-- queued fn (updateQueue resets nextInsert before each one).
function BattleState:startGrowIn(battler)
  self.growIn = { battler = battler, frame = 0 }
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert, { wait = 12 })
end

-- EnemySendOutFirstMon (core.asm:1432-1435)
-- WaitForSoundToFinish (home/pokemon.asm:145-149)
function BattleState:queueEnemySendOutCry(append)
  self.enemyHudPending = true
  local fn = function()
    self:waitSfxNext(self:playEntranceCry(self.enemy))
    self:actNext(function() self.enemyHudPending = nil end)
  end
  if append then self:act(fn) else self:actNext(fn) end
end

-- SendOutMon branches on IsThisPartyMonStarterPikachu before the animation:
-- the starter gets no ball and no grow-in -- pokeyellow core.asm:1798-1819
function BattleState:starterPikachuSendOut()
  if not require("src.core.GameVersion").isYellow() then return false end
  local mon = self.player and self.player.mon
  return require("src.world.PikachuFollower")
           .isStarterPikachu(self.game.save, mon)
end

-- StarterPikachuBattleEntranceAnimation: the back pic walks in from hlcoord
-- 0,5, one column every 2 frames -- engine/battle/pikachu_entrance_anim.asm:1
function BattleState:startPikachuEntrance()
  self:slidePic("playerMon", -56, 0, 8, 2)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert, { wait = 16 })
  self:actNext(function()
    self:slidePic("playerMon")
    self:waitSfxNext(self:playEntranceCry(self.player))
  end)
end

-- Player send-out tail: POOF_ANIM + AnimateSendingOutMon (core.asm:1757-1762),
-- or the starter Pikachu entrance instead (pokeyellow core.asm:1798-1819)
function BattleState:queueSendOutAnim(append)
  local pikachu = self:starterPikachuSendOut()
  if not pikachu then
    if append then
      table.insert(self.queue, { wait = Timing.SEND_OUT_PIC_LOAD })
      table.insert(self.queue, { anim = "POOF_ANIM", attackerIsPlayer = false })
    else
      self:waitNext(Timing.SEND_OUT_PIC_LOAD)
      self:animNext("POOF_ANIM", false)
    end
  end
  local fn = function()
    self.sendingOut = false
    if pikachu then
      self:startPikachuEntrance()
    else
      self:startGrowIn(self.player)
      self:waitSfxNext(self:playEntranceCry(self.player))
    end
  end
  if append then self:act(fn) else self:actNext(fn) end
end

-- AnimateRetreatingPlayerMon (core.asm:1769-1796); the Yellow starter Pikachu
-- slides off instead (pokeyellow core.asm:1862-1866, animations.asm:1259)
function BattleState:queueRetreatAnim()
  if self:starterPikachuSendOut() then
    self:actNext(function() self:slidePic("playerMon", 0, -64, 8, 3) end)
    self:waitNext(24)
    self:actNext(function()
      -- .clearScreenArea keeps the 7x7 area blank until the swap
      -- (pokeyellow core.asm:1867-1871) (#1545)
      self.sendingOut = true
      self:slidePic("playerMon")
    end)
  else
    self:actNext(function()
      self.shrinkOut = { battler = self.player, frame = 0 }
    end)
    self:waitNext(7)
  end
end

-- Should the low-health alarm sound this frame?  pokered keys it off
-- the drawn bar color: DrawPlayerHUDAndHPBar (core.asm:1846-1875) sets
-- wLowHealthAlarm bit 7 when GetHealthBarColor says the player bar is
-- red (< 10 of 48 pixels -- the same threshold HudTiles.drawHPBar
-- tints with) and clears it when the bar isn't red or the mon fainted
-- (RemoveFaintedPlayerMon).  Winning disables it for the rest of the
-- battle (EndLowHealthAlarm sets wLowHealthAlarmDisabled, mirrored by
-- playVictoryMusic) and every other outcome tears it down in
-- end_of_battle.asm -- self.result covers those.  The damage drain
-- gates the START (the HUD redraw runs after UpdateHPBar finishes) but
-- never the stop, and healing out of the red silences it at once
-- (item_effects.asm:991-994 clears the alarm before the bar animates).
-- No alarm before the player HUD first draws (send-out), nor in the
-- safari/old-man battles, which have no player mon HUD.
function BattleState:lowHealthAlarmActive()
  local p = self.player
  if not p or self.safari or self.demo or self.result
     or self.lowHealthAlarmDisabled then return false end
  if self.showPlayerBack or (self.introSlide or 0) > 0 then return false end
  if p.fainted then return false end
  -- A siren that is ALREADY sounding follows the drawn bar, not the
  -- model: wLowHealthAlarm is a latch DrawPlayerHUDAndHPBar only revisits
  -- once UpdateHPBar2 has finished animating (core.asm:4727-4729 /
  -- core.asm:4845-4847 both drain first, then jp DrawHUDsAndHPBars), and
  -- a KO clears it in RemoveFaintedPlayerMon (core.asm:1011-1016), i.e.
  -- after the bar has drained empty.  applyDamage takes the HP off the
  -- model while the turn is still being queued, so keying a running alarm
  -- off mon.hp cut it dead for the whole "used X!" line + move animation
  -- + drain window (#293).  max() keeps a heal out of the red silencing
  -- it on the spot, the way item_effects.asm does.
  local hp = p.mon.hp
  if self.lowHealthAlarmOn then
    hp = math.max(hp, shownHP(p))
  elseif p.shownHP and p.shownHP > hp then
    return false -- drain running: the HUD redraw has not happened yet
  end
  if hp <= 0 then return false end
  local px = math.max(1, math.floor(hp * 48 / math.max(1, p.mon.stats.hp)))
  return px < 10
end

-- advance a {dx/dy, frames} step program; returns the current step
local function stepProgram(prog)
  local head = prog[1]
  while head and head.frames <= 0 do
    table.remove(prog, 1)
    head = prog[1]
  end
  if head then head.frames = head.frames - 1 end
  return head
end

-- Trainer-pic slides.  SlideTrainerPicOffScreen (core.asm:1235) walks a
-- trainer pic off its own screen edge one tile every 2 frames (9 tiles left
-- for the player back pic, 8 tiles right for the foe), and
-- _ScrollTrainerPicAfterBattle (engine/battle/scroll_draw_trainer_pic.asm)
-- brings the beaten foe back in from the right one column every 4 frames.
-- picOff holds the live programs by slot -- "foe" = the enemy trainer pic,
-- "back" = the player's back pic, "playerMon" = the player's mon back pic --
-- as a screen-pixel x offset stepped toward `to`; updateFx advances them,
-- drawPicsLayer adds them, and the queue rows that start them park a
-- { wait } of the matching length.  Call with no target to clear
-- a slot (#317, #282).
function BattleState:slidePic(slot, from, to, step, hold)
  self.picOff = self.picOff or {}
  if to == nil then
    self.picOff[slot] = nil
    return
  end
  self.picOff[slot] = { x = from or 0, to = to, step = step or 4, hold = hold }
end

-- the live x offset for a pic slot, 0 when nothing is sliding
function BattleState:picOffset(slot)
  local p = self.picOff and self.picOff[slot]
  return p and p.x or 0
end

function BattleState:updateFx()
  if self.introSlide and self.introSlide > 0 then
    self.introSlide = self.introSlide - 1
  end
  -- step each live trainer-pic slide toward its target; a landed program
  -- holds its offset (the after-battle scroll-in rests two tiles right of
  -- the battle slot) until its owner clears the slot
  if self.picOff then
    for _, p in pairs(self.picOff) do
      local move = true
      if p.hold then
        p.held = (p.held or 0) + 1
        move = p.held >= p.hold
        if move then p.held = 0 end
      end
      if move then
        if p.x < p.to then
          p.x = math.min(p.to, p.x + p.step)
        elseif p.x > p.to then
          p.x = math.max(p.to, p.x - p.step)
        end
      end
    end
  end
  local fx = self.fx
  if fx then
    if fx.shake and fx.shake > 0 then fx.shake = fx.shake - 1 end
    if fx.flash and fx.flash > 0 then fx.flash = fx.flash - 1 end
    if fx.blink and fx.blink.frames > 0 then
      fx.blink.frames = fx.blink.frames - 1
    end
    if fx.faint and fx.faint.frames > 0 then
      fx.faint.frames = fx.faint.frames - 1
    end
    -- SE-driven screen offsets (window/SCX shakes)
    fx.shakeX, fx.shakeY = 0, 0
    if fx.shakeProg then
      local st = stepProgram(fx.shakeProg)
      if st then
        fx.shakeX, fx.shakeY = st.dx or 0, st.dy or 0
      else
        fx.shakeProg = nil
      end
    end
    fx.hudShakeX = 0
    if fx.hudShakeProg then
      local st = stepProgram(fx.hudShakeProg)
      if st then
        fx.hudShakeX = st.dx or 0
      else
        fx.hudShakeProg = nil
      end
    end
    -- BGP flash sequences
    local seq = fx.bgpSeq
    if seq then
      seq.left = seq.left - 1
      if seq.left <= 0 then
        seq.idx = seq.idx + 1
        local st = seq.steps[seq.idx]
        if st then
          seq.left = st.frames
        else
          fx.bgpSeq = nil -- restore: activeBgp falls back to fx.bgp
        end
      end
    end
    if fx.wavy then
      fx.wavy.left = fx.wavy.left - 1
      fx.wavy.phase = fx.wavy.phase + 2
      if fx.wavy.left <= 0 then fx.wavy = nil end
    end
  end
  -- SE-driven pic effects: advance the per-battler programs and apply
  -- their end states (timings in the SE_* handlers' comments)
  if self.picFx then
    for b, pf in pairs(self.picFx) do
      if pf.kind then
        pf.t = (pf.t or 0) + 1
        local k, t = pf.kind, pf.t
        if k == "slideOff" and t >= 24 then
          pf.kind, pf.hidden = nil, true
        elseif k == "slideHalf" and t >= 19 then
          pf.kind = nil
          pf.ox = b.isPlayer and -32 or 32 -- the pic stays half off
        elseif k == "slideUp" and t >= 14 then
          pf.kind = nil -- a full cyclic wrap lands back on the pic
        elseif k == "slideDown" and t >= 21 then
          pf.kind, pf.hidden = nil, true
        elseif k == "slideDownHide" and t >= 19 then
          pf.kind, pf.hidden = nil, true
        elseif k == "shakeBF" and t >= 96 then
          pf.kind, pf.hidden = nil, true -- the loop ends on a cleared pic
        elseif k == "bounce" and t >= 105 then
          pf.kind = nil -- AnimationShowMonPic after the last bounce
        elseif k == "squish" and t >= 24 then
          pf.kind, pf.hidden = nil, true
        elseif k == "blink" and t >= 78 then
          pf.kind = nil -- ends shown
        end
      end
    end
  end
  -- The Silph Scope unveil (MarowakAnim; queueScopeReveal parks a wait row
  -- of GHOST_REVEAL_FRAMES over it): the ghost flashes, fades out, the pic
  -- and the nick swap back the way LoadEnemyMonData restores them, and the
  -- real mon fades in (#492).
  local gr = self.ghostReveal
  if gr and self.enemy then
    gr.t = gr.t + 1
    local pf = self:picFxFor(self.enemy)
    local flashEnd = BattleState.GHOST_FLASH_FRAMES
    local outEnd = flashEnd + BattleState.GHOST_FADE_OUT_FRAMES
    if gr.t <= flashEnd then
      pf.fade = (math.floor((gr.t - 1) / 10) % 2 == 1) and 0.5 or 1
    elseif gr.t <= outEnd then
      pf.fade = 1 - math.ceil((gr.t - flashEnd) / 10) / 3
    else
      if not gr.swapped then
        gr.swapped = true
        local real = self.ghostReal
        if real then
          self.enemy.name = real.name or self.enemy.name
          gr.bgSprite = real.sprite or self.enemy.sprite
          local objReal
          if objPicPalette() then
            local Sprites = require("src.pokemon.Sprites")
            local path, tc = Sprites.path(self.data, self.enemy.mon.species,
              "front", { mon = self.enemy.mon, kind = "battle" })
            objReal = path and objPic(path, tc)
          end
          self.enemy.sprite = objReal or gr.bgSprite
        end
      end
      pf.fade = math.min(1, math.ceil((gr.t - outEnd) / 10) / 4)
    end
    if gr.t >= BattleState.GHOST_REVEAL_FRAMES then
      -- home/clear_sprites.asm:1
      if gr.bgSprite then self.enemy.sprite = gr.bgSprite end
      self.ghostReveal, self.scopeReveal, pf.fade = nil, nil, nil
    end
  end
  -- the send-out grow-in (AnimateSendingOutMon): 3+4+5 frames, then
  -- the pic draws at full size again
  if self.growIn then
    self.growIn.frame = self.growIn.frame + 1
    if self.growIn.frame >= 12 then self.growIn = nil end
  end
  -- the retreat shrink (AnimateRetreatingPlayerMon): 4+3 frames, then the
  -- 7x7 area holds cleared (scale 0) until the swap replaces the battler
  if self.shrinkOut then
    self.shrinkOut.frame = self.shrinkOut.frame + 1
    if self.shrinkOut.battler ~= self.player then self.shrinkOut = nil end
  end
  -- low-HP alarm (audio/low_health_alarm.asm): the two-tone siren
  -- loops while the player's bar is red; see lowHealthAlarmActive
  local Sound = require("src.core.Sound")
  -- self.lowHealthAlarmOn mirrors wLowHealthAlarm's bit 7: a latch read
  -- back inside lowHealthAlarmActive (the RHS sees last frame's value)
  -- so a sounding siren rides out the next hit's HP drain instead of
  -- dropping out mid-announcement (#293)
  self.lowHealthAlarmOn = self:lowHealthAlarmActive()
  -- battle.low_health_alarm: on/off toggle for the siren loop, ctx.on
  -- mirrors self.lowHealthAlarmOn. Vanilla just starts/stops the loop
  -- each frame; a mod can wrap this to reshape the toggle (e.g. force
  -- ctx.on false after some budget) before letting vanilla act on it.
  if Runtime.wantsHook("battle.low_health_alarm") then
    Runtime.call("battle.low_health_alarm", function(ctx)
      if ctx.on then
        Sound.startLoop(ctx.battle.data, "Low_Health_Alarm")
      else
        Sound.stopLoop("Low_Health_Alarm")
      end
    end, { on = self.lowHealthAlarmOn, battle = self })
  else
    if self.lowHealthAlarmOn then
      Sound.startLoop(self.data, "Low_Health_Alarm")
    else
      Sound.stopLoop("Low_Health_Alarm")
    end
  end
end

-- ---------------------------------------------------------------------

  -- Exportar helpers compartidos con catching_safari y core
  S.startPicKind = startPicKind
  S.SLOW_SHAKE_EFFECTS = SLOW_SHAKE_EFFECTS
end

return M
