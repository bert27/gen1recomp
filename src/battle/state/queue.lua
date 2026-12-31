-- Módulo de cola de mensajes, acciones y drenaje de barras PS para BattleState.
local Font = require("src.render.Font")
local Logger = require("src.core.Logger")
local Screens = require("src.ui.Screens")
local Timing = require("src.core.Timing")

local M = {}

function M.install(BattleState, S)
  local BALL_ANIMS = S.BALL_ANIMS

-- ---------------------------------------------------------------------
-- message/action queue
-- ---------------------------------------------------------------------

-- `event` is the structured turn-event code (src.battle.TurnEvent) the
-- producer stamps at enqueue time; presentation reads kind+side from it
-- instead of matching the localized text.
function BattleState:say(text, event)
  table.insert(self.queue, { text = text, event = event })
end

-- A message whose ROM tail is `text_end` / `done` rather than `prompt`:
-- NextTextCommand returns straight out of PrintText on TX_END
-- (home/text.asm:328-334) and only TX_PROMPT_BUTTON blinks the arrow and
-- runs ManualTextScroll (home/text.asm:434-446), so these pages never wait
-- on the player.  autoDelay is the frame hold before the queue moves on
-- (0 = the next row starts immediately, as PrintText returning does) (#765).
function BattleState:sayAuto(text, delay, event)
  table.insert(self.queue,
    { text = text, auto = true, autoDelay = delay or 0, event = event })
end

-- Message that opens YES/NO once typed out, keeping the text visible
-- underneath (pokered `done` + TWO_OPTION_MENU / TextBox opts.choice).
function BattleState:sayChoice(text, onChoose, opts)
  table.insert(self.queue, { text = text, choice = onChoose, choiceOpts = opts })
end

function BattleState:act(fn)
  table.insert(self.queue, { fn = fn })
end

-- push a UI state above the battle; the queue pauses until it pops
function BattleState:ui(factory)
  table.insert(self.queue, { ui = factory })
end

-- insert an animation row right after the current queue item (the
-- POOF/ball-toss animations past the move table); `shakes` marks the
-- ball-shake row with its wNumShakes repeat count, `ball` marks a toss
-- row with the thrown ball item (wCurItem -- a Master/Ultra toss
-- flickers the OBJ palette, DoBallTossSpecialEffects)
function BattleState:animNext(name, isPlayer, shakes, ball, event)
  self.nextInsert = (self.nextInsert or 0) + 1
  local row = { anim = name, attackerIsPlayer = isPlayer, shakes = shakes,
                ball = ball, event = event }
  table.insert(self.queue, self.nextInsert, row)
  return row
end

-- an animation row ahead of the move's own, with PlayBattleAnimation2's
-- applying-animation shake (engine/battle/effects.asm:1461-1471)
function BattleState:animBeforeMove(name, isPlayer)
  local at
  for i, item in ipairs(self.queue) do
    if item == self.moveAnimRow then at = i break end
  end
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, at or self.nextInsert,
               { anim = name, attackerIsPlayer = isPlayer, animDelayed = true,
                 hit = { animType = isPlayer and 6 or 3 } })
end

-- ../pokered/engine/battle/move_effects/substitute.asm:2-3
function BattleState:waitBeforeMoveAnim(frames)
  if not frames or frames <= 0 then return end
  local at
  for i, item in ipairs(self.queue) do
    if item == self.moveAnimRow then at = i break end
  end
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, at or self.nextInsert, { wait = frames })
end

-- insert an act right after the current queue item
function BattleState:actNext(fn)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert, { fn = fn })
end

-- insert message right after the currently-executing queue item (the
-- counter is reset by updateQueue before each fn item runs)
function BattleState:sayNext(text, event)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert, { text = text, event = event })
end

function BattleState:sayNextWaitSfx(text, sfx)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert, { text = text, waitForLearningSfx = sfx })
end

-- WaitForSoundToFinish for a sound an act() has already started: PlayCry
-- ends in `jp WaitForSoundToFinish` (home/pokemon.asm), so every cry in
-- Gen 1 holds whatever the ROM does next.  `src` is the audio source, or a
-- getter the row calls at execution time when the source is only known then.
function BattleState:waitSfxNext(src)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert,
               { waitSound = type(src) == "function" and src
                             or function() return src end })
end

-- sayNext for a page that ends in `text_end` (see sayAuto) (#765)
function BattleState:sayNextAuto(text, delay, event)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert,
               { text = text, auto = true, autoDelay = delay or 0,
                 event = event })
end

-- sound_level_up then text_end, no prompt -- home/text.asm:506-531 (the sfx
-- wait) then home/text.asm:328-334 (TX_END returns out of PrintText)
function BattleState:sayNextAutoWaitSfx(text, sfx)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert,
               { text = text, auto = true, autoDelay = 0,
                 waitForLearningSfx = sfx })
end

-- insert a UI push right after the current queue item (dex page, the
-- level-up stat box -- anything that must keep queue order)
function BattleState:uiNext(factory)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert, { ui = factory })
end

-- ui rows compose screens unpushed (updateQueue pushes them), so
-- Screens.push's mod-screen degrade can't cover them; mirror it here,
-- stamping the id the same way
function BattleState:buildScreen(id, ...)
  local game = self.game
  local factory = Screens.get(game, id)
  local inst
  if factory.__modOwned then
    -- a broken mod screen degrades to the builtin, never a dead end
    local ok, result = pcall(factory.new, game, ...)
    if ok and result then
      inst = result
    else
      Logger.error("mod screen '%s' failed: %s -- using builtin",
                   id, tostring(result))
      Screens.invalidate()
      inst = require("src.ui." .. id).new(game, ...)
    end
  else
    inst = factory.new(game, ...)
  end
  inst.screenId = inst.screenId or id
  return inst
end

-- insert a wait for the HP bars to finish draining (UpdateHPBar):
-- the queue holds until every battler's displayed HP catches up.
-- `stopAt` pins how far that battler's bar may drain on this row.  A
-- multi-hit move takes every strike off the model while the turn is still
-- being queued, so an unpinned row would drain straight to the
-- post-last-hit HP and the later strikes would animate nothing (#394);
-- ApplyDamageToEnemyPokemon runs UpdateHPBar2 once per strike inside the
-- wNumAttacksLeft loop (engine/battle/core.asm:4727).
function BattleState:drainNext(battler, stopAt)
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert,
               { drain = true, battler = battler, stopAt = stopAt })
end

-- Queue a pure frame hold at the current insert point, the way the original
-- spends DelayFrames between the beats of a turn.  Mirrors sayNext/drainNext
-- so a caller can interleave holds with messages in source order.
function BattleState:waitNext(frames)
  if not frames or frames <= 0 then return end
  self.nextInsert = (self.nextInsert or 0) + 1
  table.insert(self.queue, self.nextInsert, { wait = frames })
end

-- engine/gfx/hp_bar.asm:121-135
function BattleState:hpDrainClose(b, goal)
  local cycles = b.drainCycles or 0
  local roundUp = b.drainRoundUp
  b.drainCycles = nil
  b.drainRoundUp = nil
  if goal ~= 0 then cycles = cycles + Timing.HP_BAR_STEP_CYCLES end
  -- engine/gfx/hp_bar.asm:133-134
  b.shownPx = Timing.hpBarPixels(goal, math.max(1, b.mon.stats.hp))
  return Timing.hpDrainClosingFrames(b == self.player, cycles, roundUp)
end

-- engine/gfx/hp_bar.asm:81-120
function BattleState:stepHPDrain()
  local busy = false
  local only = self.drainOnly
  for _, b in ipairs({ self.player, self.enemy }) do
    if b and b.shownHP and (not only or b == only) then
      -- drainFloor is the stop the running row carries (see drainNext)
      local goal = b.mon.hp
      if b.drainFloor and b.drainFloor > goal
         and b.shownHP >= b.drainFloor then
        goal = b.drainFloor
      end
      local maxHP = math.max(1, b.mon.stats.hp)
      local playerSide = (b == self.player)
      local barPx = b.draining and Timing.hpBarLength or Timing.hpBarPixels
      local targetPx = barPx(b.shownHP, maxHP)
      if not b.shownPx then b.shownPx = targetPx end
      if (b.drainHold or 0) > 0 then
        b.drainHold = b.drainHold - 1
        -- Once the count runs out with nothing left pending (bar and
        -- number already on the final total), the drain is over, not just
        -- between steps: leave the field at 0 and BattleSafety.inspect
        -- reads it as still mid-animation for the rest of the battle,
        -- since drainHold ~= nil is its settled-presentation gate.
        if b.drainHold <= 0 and b.shownPx == targetPx and b.shownHP == goal
            and not b.draining then
          b.drainHold = nil
        end
        busy = true
      elseif b.shownPx ~= targetPx then
        -- .barAnimationLoop redraws the bar one pixel at a time, `ld c, 2 /
        -- call DelayFrames` apiece (:141-148), so a single HP point that
        -- spans several pixels still slides instead of jumping
        b.shownPx = b.shownPx + ((b.shownPx > targetPx) and -1 or 1)
        b.drainHold = Timing.HP_BAR_PIXEL_STEP - 1
        busy = true
      elseif b.shownHP ~= goal then
        local spent = 0
        -- consume whole HP steps until this frame's budget is spent; on the
        -- enemy HUD several free steps can land in the same frame
        repeat
          b.shownHP = b.shownHP + ((b.shownHP > goal) and -1 or 1)
          if playerSide then
            spent = spent + Timing.HP_BAR_HP_STEP
          else
            -- engine/gfx/hp_bar.asm:96
            b.drainCycles = (b.drainCycles or 0) + Timing.HP_BAR_STEP_CYCLES
          end
          targetPx = Timing.hpBarLength(b.shownHP, maxHP)
        until b.shownHP == goal or targetPx ~= b.shownPx or spent >= 1
        b.draining = true
        if spent > 0 then
          b.drainHold = spent - 1
        elseif targetPx ~= b.shownPx then
          -- engine/gfx/hp_bar.asm:140-148
          b.shownPx = b.shownPx + ((b.shownPx > targetPx) and -1 or 1)
          local lag, tie = Timing.hpBarCpuLag(b.drainCycles, b.drainRoundUp)
          if tie then b.drainRoundUp = (b.drainRoundUp == false) end
          b.drainHold = Timing.HP_BAR_PIXEL_STEP - 1 + lag
          b.drainCycles = 0
        else
          b.draining = nil
          b.drainHold = self:hpDrainClose(b, goal) - 1
        end
        busy = true
      elseif b.draining then
        -- engine/gfx/hp_bar.asm:121-135
        b.draining = nil
        b.drainHold = self:hpDrainClose(b, goal) - 1
        busy = true
      end
    end
  end
  return busy
end

-- the integer HP the HUD shows for a battler (whole HP ticks, like
-- UpdateHPBar's 1-HP steps)
local function shownHP(b)
  local shown = b.shownHP or b.mon.hp
  if shown > b.mon.hp then return math.ceil(shown) end
  return math.floor(shown)
end

-- Parse a battle message into its rendered lines.  The extractor marks
-- \n = next line and \v = CONT (home/text.asm ContText: draw the blinking
-- ▼, WaitForTextScrollButtonPress, then ScrollTextUpOneLine); the boosted /
-- EXP.ALL exp lines end in the CONT code in the ROM (data/generated/text.lua
-- _BoostedText/_WithExpAllText = "...\011").  Each entry is { codes, cont },
-- cont true when the line was preceded by \v.  Splitting before Font.encode
-- keeps the control chars out of the glyph stream.  The box then types into
-- a rolling 2-line window (self.shown) that scrolls when a 3rd line arrives
-- instead of drawing it off-screen at y=144 (#216).
function BattleState:startMessage(item)
  self.current = item
  self.lines = {}
  self.total = 0
  -- constants/charmap.asm:19-20
  local text = require("src.render.TextBox").strip(item.text or "")
  local pos, cont = 1, false
  while true do
    local npos = text:find("[\n\v]", pos)
    local chunk = npos and text:sub(pos, npos - 1) or text:sub(pos)
    local codes = Font.encode(chunk)
    self.lines[#self.lines + 1] = { codes = codes, cont = cont, text = chunk }
    self.total = self.total + #codes
    if not npos then break end
    cont = text:sub(npos, npos) == "\v"
    pos = npos + 1
  end
  self.shown = {}        -- up to two visible lines of revealed glyph codes
  self.lineIndex = 0
  -- self.charIndex counts glyphs typed across the WHOLE message (drivers read
  -- it against self.total); the current line's revealed count is #shown[last]
  self.charIndex = 0
  self.msgWaiting = nil
  self.msgPrompt = nil
  self.msgAutoWait = nil
  self.msgHold = nil
  self.scrollPx = nil
  self:beginMsgLine()
end

-- Start typing the next line into the rolling window.  When the box already
-- shows two lines, drop the top one and set the pixel scroll-up
-- (ScrollTextUpOneLine), mirroring TextBox:beginLine.
function BattleState:beginMsgLine()
  self.lineIndex = self.lineIndex + 1
  local ln = self.lines[self.lineIndex]
  self.codes = ln and ln.codes or {}
  if #self.shown >= 2 then
    table.remove(self.shown, 1)
    self.scrollPx = 8
  end
  self.shown[#self.shown + 1] = {}
end

-- home/text.asm:264
function BattleState:arrowOwnsCell()
  local save = self.game and self.game.save
  if save and (save.generation == 2 or save.version == "gold") then return false end
  return not self:wideLayout()
end

-- home/text.asm:270
function BattleState:blankArrowCell()
  local line = self.shown and self.shown[2]
  if line and line[18] and self:arrowOwnsCell() then line[18] = 0x7F end
end

function BattleState:visibleText()
  if self.phase ~= "messages" or not (self.current or self.animPlaying) then
    return nil
  end
  local out, count = {}, #(self.shown or {})
  for i = math.max(1, self.lineIndex - count + 1), self.lineIndex do
    local line = self.lines and self.lines[i]
    if line then out[#out + 1] = line.text or "" end
  end
  return #out > 0 and out or nil
end

function BattleState:updateQueue()
  if self.waitingUI then
    if self.game.stack:top() ~= self then return true end
    self.waitingUI = nil
  end
  -- a queued hold (faint slide, hit blink) counts down before the next row
  if self.waitFrames and self.waitFrames > 0 then
    self.waitFrames = self.waitFrames - 1
    return true
  end
  -- WaitForSoundToFinish (home/delay.asm:15-20) blocks until the sfx has
  -- actually stopped sounding, which is how the original gives a sound its
  -- own clear window instead of letting the next beat play over it
  if self.waitingSound then
    local src = self.waitingSound
    if not self.waitSoundLeft then
      local Sound = require("src.core.Sound")
      self.waitSoundLeft = Sound.waitFrames and Sound.waitFrames(src) or 180
    end
    local game = self.game
    local speed = game and game.logicSpeed and game:logicSpeed() or 1
    if type(speed) ~= "number" or speed ~= speed or speed < 1 then speed = 1 end
    self.waitSoundLeft = self.waitSoundLeft - 1 / speed
    local playing = src and src.isPlaying and src:isPlaying()
    if playing and self.waitSoundLeft > 0 then return true end
    if playing then pcall(src.stop, src) end
    self.waitingSound, self.waitSoundLeft = nil, nil
  end
  -- an HP-bar drain holds the queue until the bar catches up
  if self.draining then
    if self:stepHPDrain() then return true end
    self.draining, self.drainOnly = nil, nil
    if self.player then self.player.drainFloor = nil end
    if self.enemy then self.enemy.drainFloor = nil end
  end
  -- a move animation holds the queue until it finishes; its screen
  -- effects (SE_*) and per-row sounds route into the fx layer as they
  -- fire (applyAnimEffect implements each AnimationXXX routine)
  if self.animPlaying then
    self.animPlayer:update()
    if self.animPlayer.pollEffects and self.applyAnimEffect then
      for _, ev in ipairs(self.animPlayer:pollEffects()) do
        self:applyAnimEffect(ev)
      end
    end
    if self.animPlayer:isDone() then
      -- engine/battle/animations.asm:2639 PlayApplyingAttackSound
      if self:holdForMoveSfx() then return true end
      self.animPlaying = false
      -- the target's hit blink + damage sound follow the animation
      -- (pokered plays them after PlayMoveAnimation returns)
      if self.pendingHit then
        self:applyHitFx(self.pendingHit)
        self.pendingHit = nil
      end
    end
    return true
  end
  if not self.current then
    local item = table.remove(self.queue, 1)
    if not item then return false end
    if item.fn then
      self.nextInsert = 0 -- sayNext inserts right after this item
      item.fn()
      self.current = nil
      return true
    end
    if item.ui then
      self.waitingUI = true
      self.game.stack:push(item.ui())
      return true
    end
    if item.drain then
      self.draining, self.drainOnly = true, item.battler
      if item.battler then item.battler.drainFloor = item.stopAt end
      return true
    end
    if item.wait then
      self.waitFrames = item.wait
      return true
    end
    if item.waitSound then
      -- the source is fetched now, not when the row was queued, so the
      -- act() that started the sound has already run
      self.waitingSound = item.waitSound()
      return true
    end
    if item.mimicSelect then
      -- pause the queue on Mimic's copy menu (MoveSelectionMenu with
      -- wMoveMenuType = 1 lists the enemy's moves; cursor starts on 1)
      local ctx = item.mimicSelect
      local rows = {}
      for i, m in ipairs(ctx.target.curMoves) do
        if m.id and m.pp ~= nil then rows[#rows + 1] = { slot = i, id = m.id } end
      end
      self.mimicMoves = rows
      self.mimicIndex = 1
      self.mimicCtx = ctx
      self.phase = "mimicSelect"
      return true
    end
    -- animation queue rows: play the move sound and start the
    -- subanimation (or just the coarse fx when animations are off).
    -- item.hit carries the target's blink + damage sound, applied when
    -- the animation ends (hitRow rows carry a hit with no animation --
    -- Mimic, whose animation waits on a successful copy).
    if item.anim or item.hitRow then
      -- PlayMoveAnimation writes wAnimationID, calls Delay3, and only then
      -- jumps to MoveAnimation (core.asm:6635-6640), so three frames pass
      -- between the move's announcement and the first frame of its
      -- animation.  Put the row back and pay that first.
      if item.anim and not item.animDelayed then
        item.animDelayed = true
        table.insert(self.queue, 1, item)
        self.waitFrames = Timing.MOVE_ANIM_PRE
        return true
      end
      -- animations.asm:431-437
      if item.anim and not item.animOffDelayed
         and not self:animationsOn() and not BALL_ANIMS[item.anim] then
        item.animOffDelayed = true
        table.insert(self.queue, 1, item)
        self.waitFrames = Timing.MOVE_ANIM_OFF
        return true
      end
      local mdef = item.anim and self.data.moves[item.anim]
      local anim = mdef and mdef.anim
      if item.anim == "POOF_ANIM" then
        -- the send-out poof plays SFX_BALL_POOF
        require("src.core.Sound").play(self.data, "Ball_Poof")
      elseif item.anim == "HIDEPIC_ANIM" then
        self.enemyHidden = true    -- SE_HIDE_ENEMY_MON_PIC
      elseif item.anim == "SHOWPIC_ANIM" then
        self.enemyHidden = false   -- SE_SHOW_ENEMY_MON_PIC
      end
      -- ball/send-out anims ignore the OPTIONS toggle: PlayMoveAnimation
      -- short-circuits to TossBallAnimation before its wOptions check
      -- (engine/battle/animations.asm:415)
      if item.anim and (self:animationsOn() or BALL_ANIMS[item.anim]) then
        if self.animPlayer then
          local ok, err = pcall(self.animPlayer.start, self.animPlayer,
                           item.anim, item.attackerIsPlayer,
                           (item.shakes or item.ball)
                             and { shakes = item.shakes, ball = item.ball,
                                   ballFlicker = item.ball
                                     and self:ballFlicker(item.ball) or nil }
                             or nil)
          if not ok then
            self.animStartWarned = self.animStartWarned or {}
            if not self.animStartWarned[item.anim] then
              self.animStartWarned[item.anim] = true
              Logger.warn("battle animation %s failed to start: %s",
                tostring(item.anim), tostring(err))
            end
          end
          self.animPlaying = ok
        end
        self.fx = self.fx or {}
        if anim and anim.shake and not self.animPlaying then self.fx.shake = 24 end
        if anim and anim.flash and not self.animPlaying then self.fx.flash = 16 end
      end
      if self.animPlaying then
        -- the animation rows carry their own sounds (PlayAnimation
        -- plays each row's MoveSoundTable entry with its pitch/tempo
        -- modifiers); which side the pic effects target follows the
        -- attacker (hWhoseTurn)
        self.animName = item.anim
        self.animAttackerIsPlayer = item.attackerIsPlayer
        self:resetPicFx()
        for _, ev in ipairs(self.animPlayer:pollEffects()) do
          self:applyAnimEffect(ev) -- frame-0 rows (first sound/effect)
        end
        self.pendingHit = item.hit
      else
        -- no subanimation player: keep the single-sound fallback (with
        -- the move's pitch/tempo modifiers; GROWL/ROAR play the
        -- attacker's cry -- GetMoveSound/IsCryMove)
        if self:animationsOn() and (item.anim == "GROWL" or item.anim == "ROAR") then
          local attacker = item.attackerIsPlayer and self.player or self.enemy
          if attacker then
            require("src.core.Sound").playMoveCry(self.data, attacker.mon.species,
                                                   anim and anim.tempo)
          end
        elseif self:animationsOn() and anim and anim.sound then
          local Sound = require("src.core.Sound")
          if Sound.playMove then
            Sound.playMove(self.data, anim)
          else
            Sound.play(self.data, anim.sound)
          end
        end
        if item.hit then
          self:applyHitFx(item.hit)
        end
      end
      self.current = nil
      return true
    end
    self:startMessage(item)
  end
  local input = self.game.input
  -- a \v CONT wait holds the box until A/B, then scrolls the next line in
  -- (home/text.asm ContText); this keeps a 3rd line on-screen (#216)
  if self.msgWaiting then
    -- _ContText prints the â–¼ and runs ProtectedDelay3 BEFORE ManualTextScroll
    -- starts watching the joypad (home/text.asm:263-267), so three frames
    -- pass with the arrow up and the button ignored
    if (self.msgPreWait or 0) > 0 then
      self.msgPreWait = self.msgPreWait - 1
      return true
    end
    if input:wasPressed("a") or input:wasPressed("b") then
      self.msgWaiting = nil
      self:blankArrowCell()
      self:beginMsgLine()
      -- then the two ScrollTextUpOneLine calls block for 5 frames each
      -- (home/text.asm:280-305) before the next line starts typing
      self.waitFrames = Timing.TEXT_SCROLL_PAIR
    end
    return true
  end
  local cur = self.shown[#self.shown]
  if #cur < #self.codes then
    -- Battle text prints through the same PrintText path as everything
    -- else, so it pays PrintLetterDelay per character (home/print_text.asm:
    -- 4-45): hFrameCounter is loaded from wOptions & $f -- the OPTION text
    -- speed, 1/3/5, default 3 -- and the loop spins until it drains, unless
    -- A or B is held, which collapses the wait to a single DelayFrame.
    -- This used to run two glyphs per frame flat, six times hardware speed
    -- at the default setting, and ignored the text-speed option entirely.
    local delay = (self.game.save.options and self.game.save.options.textSpeed)
                  or 3
    if delay ~= 1 and delay ~= 3 and delay ~= 5 then delay = 3 end
    if input:isDown("a") or input:isDown("b") then delay = 1 end
    self.charTimer = (self.charTimer or 0) + 1
    while self.charTimer >= delay and #cur < #self.codes do
      self.charTimer = self.charTimer - delay
      cur[#cur + 1] = self.codes[#cur + 1]
      self.charIndex = self.charIndex + 1
    end
  elseif self.lineIndex < #self.lines then
    -- current line finished, more lines remain: \v waits for A/B + ▼ before
    -- scrolling, \n advances now (beginMsgLine scrolls if the box is full)
    if self.lines[self.lineIndex + 1].cont then
      self.msgWaiting = true
      self.msgPreWait = Timing.TEXT_PRE_ADVANCE
    else
      self:beginMsgLine()
    end
  else
    local item = self.current
    -- TextCommand_SOUND precedes the page's tail command -- home/text.asm:
    if item and item.waitForLearningSfx and not item.soundStarted then
      item.soundStarted = true
      self.waitingSound = item.waitForLearningSfx()
      return true
    end
    -- TrainerAboutToUseText ends in `done` then DisplayTextBoxID: YES/NO
    -- overlays the still-visible "Will … change POKéMON?" page.
    if item and item.choice and not item.choiceOpen then
      item.choiceOpen = true
      self.waitingUI = true
      local ChoiceBox = require("src.ui.ChoiceBox")
      local battle = self
      self.game.stack:push(ChoiceBox.new(self.game, function(yes)
        local fn = item.choice
        battle.current = nil
        fn(yes)
      end, item.choiceOpts))
      return true
    end
    if item and item.auto then
      -- No prompt: this page's ROM tail is `text_end`, so PrintText is
      -- already back with the box still on screen -- pokered's used-move
      -- line (engine/battle/used_move_text.asm EndUsedMove1Text..
      -- EndUsedMove5Text) and the item-use line (ItemUseText00,
      -- engine/items/item_effects.asm) are both of that kind.  Only
      -- TX_PROMPT_BUTTON waits on A/B (home/text.asm:434-446) (#765).
      self.msgAutoWait = self.msgAutoWait or item.autoDelay or 0
      if self.msgAutoWait > 0 then
        self.msgAutoWait = self.msgAutoWait - 1
      else
        self.msgAutoWait = nil
        -- the typed page stays drawn behind whatever runs next (the move
        -- animation, the ball toss): PrintText leaves the textbox tilemap
        -- alone and animations only touch sprites (#296)
        self.msgHold = true
        self.current = nil
      end
    elseif not (item and item.choice) then
      -- The page is typed out and waiting on the player: PromptText
      -- (home/text.asm:209-217) writes '▼' at (18,16) and ManualTextScroll
      -- blinks it until A/B, so the arrow belongs on a finished page and not
      -- only on a \v CONT hold (#317).  A flag of its own, not msgWaiting:
      -- that branch above scrolls the NEXT line in, which this page has not
      -- got, so reusing it would call beginMsgLine on a drained message.
      if not self.msgPrompt then
        self.msgPrompt = true
        -- PromptText runs ProtectedDelay3 between writing the arrow and
        -- ManualTextScroll (home/text.asm:213-217), so the page holds for
        -- three frames with the button ignored before it can be dismissed.
        -- Without it a queued A press could clear a page the same frame its
        -- last glyph landed, which is most of "it doesn't hold sometimes".
        self.msgPromptWait = Timing.TEXT_PRE_ADVANCE
      end
      if (self.msgPromptWait or 0) > 0 then
        self.msgPromptWait = self.msgPromptWait - 1
      elseif input:wasPressed("a") or input:wasPressed("b") then
        -- home/text.asm:218
        self.msgPrompt = nil
        self:blankArrowCell()
        self.msgHold = true
        self.current = nil
      end
    end
  end
  return true
end

-- ---------------------------------------------------------------------

  -- Exportar helper compartido de PS mostrados
  S.shownHP = shownHP
end

return M
