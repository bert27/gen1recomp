-- Módulo de renderizado de sprites, HUDs, animaciones y cuadro de texto para BattleState.
local Font = require("src.render.Font")
local LevelDisplay = require("src.ui.LevelDisplay")
local Pokemon = require("src.pokemon.Pokemon")
local Runtime = require("src.mods.Runtime")
local Timing = require("src.core.Timing")
local TypeChart = require("src.battle.TypeChart")
local WideBattle = require("src.battle.WideBattle")
-- Chrome2 se comparte desde BattleState mediante S.Chrome2

local M = {}

function M.install(BattleState, S)
  local WEAK_KEYS = S.WEAK_KEYS
  local imagePadBottom = S.imagePadBottom
  local imagePadLeft = S.imagePadLeft
  local imageBackCrop = S.imageBackCrop
  local BACK_PIC_CROP = S.BACK_PIC_CROP
  local imagePathOf = S.imagePathOf
  local shownHP = S.shownHP
  local Chrome2 = S.Chrome2

-- ---------------------------------------------------------------------
-- draw
-- ---------------------------------------------------------------------

-- In-battle HUD tiles + the tile HP bar live in src/render/HudTiles.lua
-- (shared with the status screen)
local HudTiles = require("src.render.HudTiles")
local hudTile = HudTiles.tile
local drawHPBar = HudTiles.drawHPBar

-- One reusable row-clip quad per battler for the faint / slide pic effects
-- (drawn every frame they run): re-aimed with setViewport instead of a new
-- Quad per frame.  A quad without setViewport (headless stubs) is simply
-- rebuilt, which is what every frame used to do.
function BattleState:picQuad(battler, x, y, w, h, sw, sh)
  local quads = self.picQuads
  if not quads then
    quads = setmetatable({}, WEAK_KEYS)
    self.picQuads = quads
  end
  local q = quads[battler]
  if q and q.setViewport then
    q:setViewport(x, y, w, h, sw, sh)
    return q
  end
  q = love.graphics.newQuad(x, y, w, h, sw, sh)
  quads[battler] = q
  return q
end

-- CenterMonName: 1-2 letter names print two tiles right, 3-4 one tile.
-- Counted in glyphs, not bytes: a nickname carrying "é" or "♂" is one
-- charmap sequence per glyph, and byte length would push it a tile left.
local function nameX(tx, name)
  local n = #Font.split(name)
  return tx * 8 + (n <= 2 and 16 or n <= 4 and 8 or 0)
end

-- Party pokeball row (SetupPokeballs tiles: ball / status ball /
-- fainted ball / empty), 6 slots stepping dx from (x,y).
local ballQuads
local function balls()
  if ballQuads == nil then
    local ok, img = pcall(love.graphics.newImage, "assets/generated/battle/balls.png")
    if ok then
      ballQuads = { img = img }
      for i = 0, 3 do
        ballQuads[i] = love.graphics.newQuad(i * 8, 0, 8, 8, img:getDimensions())
      end
    else
      ballQuads = false
    end
  end
  return ballQuads or nil
end

-- engine/battle/draw_hud_pokeball_gfx.asm:97-108
local function ballObpSheet()
  local PaletteFX = require("src.render.PaletteFX")
  if not PaletteFX.usesSpriteObp() then return nil end
  local colors, group = PaletteFX.ogObjLit()
  if not colors then return nil end
  local SpriteRenderer = require("src.render.SpriteRenderer")
  local ok, img = pcall(SpriteRenderer.obpImage,
                        "assets/generated/battle/balls.png", colors, group)
  return ok and img or nil
end

function BattleState:drawCaughtBall(x, y)
  local quads = balls()
  if not quads then return end
  love.graphics.setColor(1, 1, 1, 1)
  love.graphics.draw(quads.img, quads[0], x, y)
end

function BattleState:drawBallRow(party, x, y, dx)
  local quads = balls()
  if not quads then return end
  local obp = ballObpSheet()
  local img = obp or quads.img
  for i = 1, 6 do
    local mon = party[i]
    local tile = not mon and 3 or mon.hp <= 0 and 2 or mon.status and 1 or 0
    love.graphics.draw(img, quads[tile], x + (i - 1) * dx, y)
    if obp then
      require("src.render.PaletteFX")
        .markUiSpriteRedraw(img, quads[tile], x + (i - 1) * dx, y)
    end
  end
end

-- the grow-in scale for a battler's pic this frame: nil when not
-- growing, else 0 (ball beat) / 3/7 / 5/7 -- AnimateSendingOutMon's
-- stages (core.asm:6801-6838): 3 frames of the ball tile, 4 frames of
-- a 3x3 block of the 7x7 pic tiles, 5 frames of 5x5, then full size
function BattleState:growInScale(battler)
  local grow = self.growIn
  if not grow or grow.battler ~= battler then return nil end
  local f = grow.frame
  return f < 3 and 0 or f < 7 and 3 / 7 or 5 / 7
end

-- AnimateRetreatingPlayerMon's CopyDownscaledMonTiles stages
-- (core.asm:1769-1796)
function BattleState:shrinkOutScale(battler)
  local shrink = self.shrinkOut
  if not shrink or shrink.battler ~= battler then return nil end
  -- scale 0 past Delay3: the area stays cleared until the swap
  -- (core.asm:1790-1796) (#1563)
  return shrink.frame < 4 and 5 / 7 or shrink.frame < 7 and 3 / 7 or 0
end

-- battler hidden this frame? (damage blink)
--
-- AnimationBlinkMon hides the pic, waits DelayFrames 5, shows it, waits
-- engine/battle/animations.asm:1360
function BattleState:fxHidden(battler)
  local fx = self.fx
  if fx and fx.blink and fx.blink.target == battler and fx.blink.frames > 0 then
    return (Timing.BLINK_MON - fx.blink.frames) % 13 < 5
  end
  return false
end

-- is the faint slide currently playing for this battler?
function BattleState:fxFaintActive(battler)
  local fx = self.fx
  return fx and fx.faint and fx.faint.battler == battler
         and fx.faint.frames > 0 or false
end

-- vertical slide offset for a fainting battler.  The offset is in screen
-- pixels, so it scales with the pic's draw scale (the player's default 2x
-- sinks 2x as fast to sink at the same visual rate); a mod scale composes
-- the same way.  scale defaults to the vanilla side scale when unknown.
-- SlideDownFaintedMonPic drops the pic one 8px row per 2-frame step, so
-- the offset advances Timing.FAINT_SLIDE_STEP (4px) per frame at 1x --
-- the full 56px PIC_HEIGHT slide over the 14-frame budget (#671: the
-- old (30 - frames) math teleported the sprite 32px down on frame one).
function BattleState:fxFaintOffset(battler, scale)
  local fx = self.fx
  if self:fxFaintActive(battler) then
    scale = scale or (battler.isPlayer and 2 or 1)
    return (Timing.FAINT_SLIDE - fx.faint.frames) * Timing.FAINT_SLIDE_STEP * scale
  end
  return 0
end

-- Substitute doll (AnimationSubstitute, engine/battle/animations.asm):
-- while a battler's substitute is up, its pic is replaced by the mini
-- doll from gfx/sprites/monster.png -- the facing-DOWN frame for the
-- enemy, facing-UP for the player, a 16x16 sprite at pic tiles
-- (2..3,4..5) / (3..4,4..5) of the 7x7 frame: screen (112,32) enemy,
-- (32,72) player.
local substDoll
function BattleState:drawSubstituteDoll(battler, dx, dy)
  if substDoll == nil then
    local ok, img = pcall(love.graphics.newImage,
                          "assets/generated/sprites/monster.png")
    if ok then
      local w, h = img:getDimensions()
      substDoll = { img = img,
                    down = love.graphics.newQuad(0, 0, 16, 16, w, h),
                    up = love.graphics.newQuad(0, 16, 16, 16, w, h) }
    else
      substDoll = false
    end
  end
  if not substDoll then return end
  -- in colorized mode the doll (drawn from BG tiles on the GB) takes
  -- its screen zone's SGB palette like everything else in the region
  local shader
  if self:colorMode() then
    local PaletteFX = require("src.render.PaletteFX")
    shader = PaletteFX.shader()
    if shader then
      local colors = self:zoneColorsAt(battler.isPlayer and 32 or 112,
                                       battler.isPlayer and 72 or 32)
      if colors then
        love.graphics.setShader(shader)
        PaletteFX.sendColors(shader,
          require("src.render.PaletteFX").permute(colors, self:activeBgp()))
      else
        shader = nil
      end
    end
  end
  dx, dy = dx or 0, dy or 0
  if battler.isPlayer then
    love.graphics.draw(substDoll.img, substDoll.up, 32 + dx, 72 + dy)
  else
    love.graphics.draw(substDoll.img, substDoll.down, 112 + dx, 32 + dy)
  end
  if shader then love.graphics.setShader() end
end

-- MinimizedMonSprite (animations.asm:1745): the 8x5 blob that replaces
-- a minimized mon's pic, written at pic tile (3,4)+2px.  Rows are bit
-- patterns, drawn as shade-3 pixels.
local MINIMIZED_ROWS = {
  { 3, 4 },          -- ...XX...
  { 2, 5 },          -- ..XXXX..
  { 1, 6 },          -- .XXXXXX.
  { 2, 5 },          -- ..XXXX..
  { 2, 2, 5, 5 },    -- ..X..X..
}
-- ../pokered/engine/battle/animations.asm:2120
BattleState.PIC_SLOT_SIZE = 56
function BattleState.picSlotOrigin(isPlayer)
  if isPlayer then return 8, 40 end
  return 96, 0
end

-- ../pokered/engine/battle/animations.asm:1731
function BattleState.minimizedBlobOrigin(isPlayer)
  local ox, oy = BattleState.picSlotOrigin(isPlayer)
  return ox + 24, oy + 34
end

function BattleState:drawMinimizedBlob(battler, sx, sy)
  local r, g, b, a = love.graphics.getColor()
  local col = { 0, 0, 0, 1 }
  local pals = self:colorMode() and self:sgbBattlePals()
  if pals then
    local P = pals[battler.isPlayer and 2 or 3]
    local shade = P[4]
    col = { shade[1] / 255, shade[2] / 255, shade[3] / 255, 1 }
  end
  love.graphics.setColor(col)
  local bx, by = BattleState.minimizedBlobOrigin(battler.isPlayer)
  bx, by = bx + (sx or 0), by + (sy or 0)
  for row, runs in ipairs(MINIMIZED_ROWS) do
    for i = 1, #runs, 2 do
      love.graphics.rectangle("fill", bx + runs[i], by + row - 1,
                              runs[i + 1] - runs[i] + 1, 1)
    end
  end
  love.graphics.setColor(r, g, b, a)
end

-- ../pokered/engine/battle/core.asm:1181
function BattleState:faintPicKind(battler)
  local pf = self.picFx and self.picFx[battler]
  if pf and pf.minimized then return "blob" end
  if battler.substituteHP and not battler.substitutePending then return "doll" end
  return "pic"
end

-- Draw a battler pic, sinking it behind its own baseline while the
-- faint slide plays (pokered's AnimationSlideMonDown); a fainted
-- battler stays hidden once the slide ends.  A standing substitute
-- shows the mini doll instead of the mon's own pic.  The SE-driven
-- pic effects (slides/squish/blink/minimize; see applyAnimEffect)
-- offset, clip or replace the pic, and an active BGP fade swaps in a
-- shade-remapped recolor of it.
-- engine/battle/animations.asm:1564-1615
local function squishColumns(passes)
  local cols = { 1, 2, 3, 4, 5, 6, 7 }
  for p = 1, passes do
    if p % 2 == 1 then
      cols[4], cols[5], cols[6], cols[7] = cols[5], cols[6], cols[7], nil
    else
      cols[4], cols[3], cols[2], cols[1] = cols[3], cols[2], cols[1], nil
    end
  end
  return cols
end
BattleState._squishColumns = squishColumns

function BattleState:drawBattlerPic(battler, x, y, scale, shakeX, shakeY)
  local img = self:picImage(battler.sprite)
  -- engine/battle/scale_sprites.asm:1-3
  local crop = battler.isPlayer and imageBackCrop[battler.sprite] and BACK_PIC_CROP
  shakeX, shakeY = shakeX or 0, shakeY or 0
  if battler.substituteHP and not battler.substitutePending
     and not self:fxFaintActive(battler)
     and not battler.fainted then
    self:drawSubstituteDoll(battler, shakeX, shakeY)
    return
  end
  if self:fxFaintActive(battler) then
    local off = self:fxFaintOffset(battler, scale)
    local kind = self:faintPicKind(battler)
    if kind ~= "pic" then
      local ox, oy = BattleState.picSlotOrigin(battler.isPlayer)
      local sz = BattleState.PIC_SLOT_SIZE
      local clip = love.graphics.setScissor and love.graphics.intersectScissor
                     and not self.wideRegion
      local cs1, cs2, cs3, cs4
      if clip then
        cs1, cs2, cs3, cs4 = love.graphics.getScissor()
        love.graphics.intersectScissor(ox + shakeX, oy + shakeY, sz, sz)
      end
      if kind == "blob" then
        self:drawMinimizedBlob(battler, shakeX, shakeY + off)
      else
        self:drawSubstituteDoll(battler, shakeX, shakeY + off)
      end
      if clip then
        if cs1 then
          love.graphics.setScissor(cs1, cs2, cs3, cs4)
        else
          love.graphics.setScissor()
        end
      end
      return
    end
    local visible = (crop or img:getHeight()) - math.floor(off / scale)
    if visible > 0 then
      local quad = self:picQuad(battler, 0, 0, crop or img:getWidth(), visible,
                                img:getWidth(), img:getHeight())
      love.graphics.draw(img, quad, x, y + off, 0, scale, scale)
    end
    return
  end
  if battler.fainted then return end

  local function drawWhole(dx, dy, sx)
    if crop then
      local quad = self:picQuad(battler, 0, 0, crop, crop,
                                img:getWidth(), img:getHeight())
      love.graphics.draw(img, quad, dx, dy, 0, sx, scale)
    else
      love.graphics.draw(img, dx, dy, 0, sx, scale)
    end
  end

  -- MarowakAnim's rOBP1 fades (updateFx): alpha over the paper is what those
  -- palette shifts look like, and the test has to sit ahead of the plain
  -- fast path below (#492)
  local fadePf = self.picFx and self.picFx[battler]
  if fadePf and fadePf.fade then
    local cr, cg, cb, ca = love.graphics.getColor()
    love.graphics.setColor(cr, cg, cb, ca * fadePf.fade)
    drawWhole(x, y, scale)
    love.graphics.setColor(cr, cg, cb, ca)
    return
  end

  local pf = self.picFx and self.picFx[battler]
  if not pf or (not pf.kind and not pf.hidden and not pf.minimized
                and (pf.ox or 0) == 0 and (pf.oy or 0) == 0) then
    drawWhole(x, y, scale)
    return
  end
  if pf.hidden then return end
  if pf.minimized then
    self:drawMinimizedBlob(battler, shakeX, shakeY)
    return
  end

  local sw, sh = img:getWidth(), img:getHeight()
  local w, h = crop or sw, crop or sh
  local ox, oy = pf.ox or 0, pf.oy or 0
  local k, t = pf.kind, pf.t or 0
  local xscale = 1
  local squishCols
  -- while an SE effect displaces the pic, confine it to its side's
  -- tile window like the GB tilemap does (the pic can never overwrite
  -- the HUD columns or the text box rows)
  -- ...except under the widescreen layout, where the side's own region
  -- scissor is already that window on a battlefield the classic tile
  -- columns do not describe (an 88..160 clip would fall entirely outside
  -- the enemy's region and erase the pic).
  local clip = love.graphics.setScissor and love.graphics.intersectScissor
                 and not self.wideRegion
  local scx, scy, scw, sch
  if clip then
    scx, scy, scw, sch = love.graphics.getScissor()
    if battler.isPlayer then
      love.graphics.intersectScissor(0, 0, 80, 96)
    else
      love.graphics.intersectScissor(88, 0, 72, 56)
    end
  end
  if k == "slideOff" then
    -- one tile (8px) toward the mon's own screen edge per 3 frames
    local dir = battler.isPlayer and -1 or 1
    ox = ox + dir * 8 * math.min(8, math.floor(t / 3) + 1)
  elseif k == "slideHalf" then
    local dir = battler.isPlayer and -1 or 1
    ox = ox + dir * 8 * math.min(4, math.floor(t / 4) + 1)
  elseif k == "slideDown" then
    -- engine/battle/animations.asm:1183-1198
    oy = oy + 8 * math.min(6, math.floor(t / 3))
  elseif k == "slideDownHide" then
    oy = oy + 16 * (math.floor(t / 8) + 1)
  elseif k == "bounce" then
    -- engine/battle/animations.asm:2010-2020
    oy = oy + 8 * math.min(6, math.floor((t % 21) / 3))
  elseif k == "shakeBF" then
    ox = ox + ((math.floor(t / 3) % 2 == 0) and -8 or 8)
  elseif k == "squish" then
    squishCols = squishColumns(math.min(8, math.floor(t / 3) + 1))
    xscale = 0
    for d = 1, 7 do
      if squishCols[d] then xscale = 1 end
    end
  elseif k == "blink" then
    -- skip; falls through to the scissor-restore below instead of an
    -- early return that would leave the pic-window scissor stuck
  end

  local skipDraw = (k == "squish" and xscale <= 0)
                    or (k == "blink" and t % 13 < 5)

  if skipDraw then
    -- draw nothing this frame, but still restore the scissor rect
  elseif oy > 0 then
    -- sink below the baseline (AnimationSlideMonDown-style row clip)
    local visible = h - math.floor(oy / scale)
    if visible > 0 then
      local quad = self:picQuad(battler, 0, 0, w, visible, sw, sh)
      love.graphics.draw(img, quad, x + ox, y + oy, 0, scale, scale)
    end
  elseif k == "slideUp" then
    -- AnimationSlideMonUp (animations.asm): 7 row steps x 2f. After Dig's
    -- SLIDE_DOWN the tilemap is blank; each step fills the next bottom
    -- row so the mon emerges from underground. A cyclic wrap of a full
    -- pic looked like a bounce at Dig's end (#100).
    local step = math.min(7, math.floor((t - 1) / 2) + 1)
    local visible = math.floor(h * step / 7)
    if visible > 0 then
      local quad = self:picQuad(battler, 0, h - visible, w, visible, sw, sh)
      love.graphics.draw(img, quad, x + ox,
                         y + (h - visible) * scale, 0, scale, scale)
    end
  elseif squishCols then
    local boxX = BattleState.picSlotOrigin(battler.isPlayer) + shakeX
    for d = 1, 7 do
      local s = squishCols[d]
      if s then
        local a = (boxX + (s - 1) * 8 - x) / scale
        local qa, qb = math.max(0, a), math.min(w, a + 8 / scale)
        if qb > qa then
          love.graphics.draw(img, self:picQuad(battler, qa, 0, qb - qa, h, sw, sh),
            boxX + (d - 1) * 8 + (qa - a) * scale, y, 0, scale, scale)
        end
      end
    end
  else
    drawWhole(x + ox, y + oy, scale)
  end
  if clip then
    if scx then
      love.graphics.setScissor(scx, scy, scw, sch)
    else
      love.graphics.setScissor()
    end
  end
end

-- ------------------------------------------------------------------
-- SGB battle colorization.  SetPal_Battle (engine/gfx/palettes.asm:28)
-- assigns pal 0 = player HP-bar palette, pal 1 = enemy HP-bar palette,
-- pal 2 = player mon palette, pal 3 = enemy mon palette;
-- BlkPacket_Battle (data/sgb/sgb_packets.asm:65) maps them onto screen
-- regions.  The BG layer is drawn in DMG grays to a canvas and each
-- region is recolored through the PaletteFX shader; the OAM anim
-- sprites are colored per sprite afterwards (BGP fades never touch
-- them, matching the hardware).
-- ------------------------------------------------------------------

-- BlkPacket_Battle ATTR_BLK data: pal slot + inclusive tile rect.
-- The first entry is the %111 outside fill; the blocks are disjoint.
local BATTLE_ZONES = {
  { pal = 0, 0, 0, 19, 17 },  -- everything else
  { pal = 1, 1, 0, 10, 3 },   -- enemy HUD
  { pal = 0, 10, 7, 19, 10 }, -- player HUD
  { pal = 2, 0, 4, 8, 11 },   -- player mon
  { pal = 3, 11, 0, 19, 6 },  -- enemy mon
  { pal = 2, 0, 12, 19, 17 }, -- message box
}

-- the colorizer needs canvases + shaders + pixel access (headless
-- stubs and stripped-down builds fall back to the flat colored path)
function BattleState:colorMode()
  if self.colorFxReady == nil then
    local ready = false
    local g = love and love.graphics
    local PaletteFX = require("src.render.PaletteFX")
    if g and g.newCanvas and g.setScissor and g.setShader and g.getCanvas
       and love.image and PaletteFX.pack(self.data)
       and PaletteFX.shader() then
      -- 160x144 real pixels, not DPI units, or the colored battle background
      -- resamples against the UI canvas on mobile (#208; PixelCanvas.lua)
      local PixelCanvas = require("src.render.PixelCanvas")
      local ok1, bg = pcall(PixelCanvas.new, 160, 144)
      local ok2, wv = pcall(PixelCanvas.new, 160, 144)
      if ok1 and ok2 and bg and wv then
        self.bgCanvas, self.waveCanvas = bg, wv
        ready = true
      end
    end
    self.colorFxReady = ready
  end
  return self.colorFxReady
end

-- The four SGB palettes SetPal_Battle would currently send: bar
-- palettes track the drawn HP bars (GetHealthBarColor), the mon slots
-- hold MonsterPalettes[wBattleMonSpecies]/[wEnemyMonSpecies2] --
-- PAL_MEWMON (= MonsterPalettes[0]) while a side still shows its
-- trainer/back pic (the species bytes are 0 then).
function BattleState:sgbBattlePals()
  local PaletteFX = require("src.render.PaletteFX")
  local pack = PaletteFX.pack(self.data)
  local pals = pack and pack.palettes
  if not pals then return nil end
  -- HandlePlayerBlackOut (core.asm:1151) runs SET_PAL_BATTLE_BLACK
  -- (engine/gfx/palettes.asm:22-25); picImage re-bakes through it (#292).
  if self.blackedOut and pals.BLACK then
    local b = PaletteFX.usesYellowCgb() and pals.BLACK
              or PaletteFX.pal(self.data, "BLACK") or pals.BLACK
    return { [0] = b, [1] = b, [2] = b, [3] = b }
  end
  -- home/palettes.asm:38
  local function bar(b)
    if not b then
      return PaletteFX.pal(self.data, "GREENBAR") or pals.GREENBAR
    end
    local hp = b.shownHP or b.mon.hp
    return PaletteFX.pal(self.data,
                         PaletteFX.barPalName(hp, b.mon.stats.hp, b.shownPx))
           or pals.GREENBAR
  end
  local function mon(b, placeholder)
    if placeholder or not b then
      if PaletteFX.usesYellowCgb() then return pals.MEWMON or pals.GREENBAR end
      return PaletteFX.pal(self.data, "MEWMON") or pals.MEWMON or pals.GREENBAR
    end
    return PaletteFX.monPal(self.data, b.mon.species) or pals.MEWMON
  end
  local out = {
    [0] = bar(self.player),
    [1] = bar(self.enemy),
    [2] = mon(self.player, self.showPlayerBack or self.safari or self.demo),
    [3] = mon(self.enemy, self.showEnemyTrainer),
  }
  return out
end

-- the SGB palette covering a screen pixel (BlkPacket_Battle regions).
-- pals: an sgbBattlePals() result the caller already resolved this frame.
function BattleState:zoneColorsAt(x, y, pals)
  pals = pals or self:sgbBattlePals()
  if not pals then return nil end
  local tx = math.floor(x / 8)
  local ty = math.floor(y / 8)
  if ty >= 12 then return pals[2] end                      -- message box
  if tx >= 11 and ty <= 6 then return pals[3] end          -- enemy mon
  if tx <= 8 and ty >= 4 and ty <= 11 then return pals[2] end -- player mon
  if tx >= 1 and tx <= 10 and ty <= 3 then return pals[1] end -- enemy HUD
  return pals[0]
end

-- AnimationWavyScreen's per-scanline SCX offsets
-- (WavyScreenLineOffsets, animations.asm:1926)
local WAVY_OFFSETS = { 0, 0, 0, 0, 0, 1, 1, 1, 2, 2, 2, 2, 2, 1, 1, 1,
                       0, 0, 0, 0, 0, -1, -1, -1, -2, -2, -2, -2, -2,
                       -1, -1, -1 }

-- WavyScreen_SetSCX: animations.asm:1916-1927
function BattleState:applyWavy(src)
  local wavy = self.fx and self.fx.wavy
  if not wavy then return src end
  local g = love.graphics
  local prev = g.getCanvas()
  g.setCanvas(self.waveCanvas)
  g.setColor(1, 1, 1, 1)
  g.rectangle("fill", 0, 0, 160, 144)
  self.waveQuad = self.waveQuad or g.newQuad(0, 0, 160, 1, 160, 144)
  for line = 0, 143 do
    self.waveQuad:setViewport(0, line, 160, 1)
    g.draw(src, self.waveQuad,
           WAVY_OFFSETS[(line * 2 + wavy.phase) % 32 + 1], line)
  end
  g.setCanvas(prev)
  return self.waveCanvas
end

-- recolor the grayscale BG canvas per zone; an active BGP fade permutes
-- the zone palette (the SGB colors the remapped DMG shade).  A window
-- shake draws only the offset copy: the baked canvas holds the HUDs and
-- text box (window-layer content), so compositing an unshifted copy
-- underneath ghosted every name in the vacated strip (#295).  The strip
-- shows blank color 0 instead, like the hardware revealing empty BG.
function BattleState:drawZonePass(src, sx, sy)
  local PaletteFX = require("src.render.PaletteFX")
  local shader = PaletteFX.shader()
  local pals = self:sgbBattlePals()
  local bgp = self:activeBgp()
  -- #822: OG / OG INV / CLASSIC are forced-mono modes, so sgbPalettes() being
  -- nil here makes PaletteFX.ensureZones invent a whole-screen zone and the
  -- WHOLE finished frame is re-thresholded through the shade shader at blit
  -- time -- which is why picImage already hands those modes raw DMG grays.
  -- This pass has to leave DMG shades behind for the same reason: sendColors
  -- runs the mode substitution HERE too, and the frame-level pass then
  -- substitutes a second time.  OG INV inverts twice and comes out upright;
  -- CLASSIC's color 0 (155,188,15) has red 0.61, which falls in the shader's
  -- c1 bucket, so the paper darkens one shade.  Either way the battle stops
  -- matching the YES/NO box an overlay state draws over it, since that box
  -- only ever sees the frame-level pass.  OG is the identity, which is why
  -- only the other two showed it.  Keep this mode set in sync with picImage /
  -- PaletteFX.ensureZones / WideBattle.monoMode.
  local mono = PaletteFX.mode == "og" or PaletteFX.mode == "og_inv"
               or PaletteFX.mode == "classic" or PaletteFX.forcesRawGrays()
  love.graphics.setColor(1, 1, 1, 1)
  love.graphics.setShader(shader)
  local shaking = sx ~= 0 or sy ~= 0
  -- the six zones share four palettes (one gray ramp in mono): permute each
  -- once per pass instead of once per zone
  local permuted = self.zonePermuted
  if not permuted then
    permuted = {}
    self.zonePermuted = permuted
  end
  permuted[0], permuted[1], permuted[2], permuted[3], permuted.gray =
    nil, nil, nil, nil, nil
  for _, z in ipairs(BATTLE_ZONES) do
    if mono then
      -- the BGP fade still runs, just in gray: the frame-level pass colors
      -- whatever DMG shade this leaves behind
      local shades = permuted.gray
      if not shades then
        shades = PaletteFX.permute(PaletteFX.GRAYS, bgp)
        permuted.gray = shades
      end
      PaletteFX.sendShades(shader, shades)
    else
      local colors = permuted[z.pal]
      if not colors then
        colors = PaletteFX.permute(pals[z.pal], bgp)
        permuted[z.pal] = colors
      end
      PaletteFX.sendColors(shader, colors)
    end
    local zx, zy = z[1] * 8, z[2] * 8
    local zw, zh = (z[3] - z[1] + 1) * 8, (z[4] - z[2] + 1) * 8
    love.graphics.setScissor(zx, zy, zw, zh)
    if shaking then
      love.graphics.rectangle("fill", zx, zy, zw, zh)
      love.graphics.draw(src, sx, sy)
    else
      love.graphics.draw(src, 0, 0)
    end
  end
  love.graphics.setScissor()
  love.graphics.setShader()
end

-- SetAnimationPalette (engine/battle/animations.asm:551): wAnimPalette = $f0
-- on SGB, $e4 otherwise; rOBP1 = $6c either way
local OBJ_SHADES = {
  f0 = { 0, 3, 3 },   -- color 1 -> shade 0, colors 2/3 -> shade 3
  f0x = { 3, 0, 3 },  -- $f0 xor %00111100 = $cc (DoBallTossSpecialEffects,
                      -- engine/battle/animations.asm:685)
  e4 = { 1, 2, 3 },   -- identity
  e4x = { 2, 1, 3 },  -- $e4 xor %00111100 = $d8
  obp1 = { 3, 2, 1 }, -- $6c
}
local function shadeTriple(P, shade)
  local col = P[shade + 1]
  return { col[1] / 255, col[2] / 255, col[3] / 255 }
end

-- memo (optional): a per-frame table from drawAnimLayer.  It holds the
-- frame's sgbBattlePals() (memo.pals, false when there are none) so the
-- palette set is resolved once per frame instead of once per attribute
-- cell of every OAM tile, and the finished triples per (palette, obp key)
-- so tiles in the same zone share one table (AnimPlayer then sees equal
-- colors by identity).
function BattleState:animSpriteColors(s, px, py, memo)
  local PaletteFX = require("src.render.PaletteFX")
  local key = s.obp or "f0"
  local P
  -- engine/battle/animations.asm:551 (.notSGB)
  if PaletteFX.runsNotSGB() then
    if key == "f0" then key = "e4" elseif key == "f0x" then key = "e4x" end
  end
  if PaletteFX.usesSpriteObp() then
    -- engine/battle/init_battle_variables.asm:18
    P = PaletteFX.ogObjBase()
  elseif PaletteFX.usesYellowCgb() then
    -- pokeyellow engine/battle/animations.asm:18-19
    local pals = memo and memo.pals
    if pals == nil then
      pals = self:sgbBattlePals() or false
      if memo then memo.pals = pals end
    end
    P = pals and pals[(s.x or 0) < 88 and 2 or 3] or nil
  elseif memo then
    local pals = memo.pals
    if pals == nil then
      pals = self:sgbBattlePals() or false
      memo.pals = pals
    end
    P = pals and self:zoneColorsAt(px or (s.x - 8 + 4), py or (s.y - 16 + 4),
                                   pals) or nil
  else
    P = self:zoneColorsAt(px or (s.x - 8 + 4), py or (s.y - 16 + 4))
  end
  if not P then return nil end
  local byKey = memo and memo[P]
  local hit = byKey and byKey[key]
  if hit then return hit end
  local m = OBJ_SHADES[key] or OBJ_SHADES.f0
  local out = { shadeTriple(P, m[1]), shadeTriple(P, m[2]),
                shadeTriple(P, m[3]) }
  if memo then
    if not byKey then
      byKey = {}
      memo[P] = byKey
    end
    byKey[key] = out
  end
  return out
end

-- the OAM anim layer (subanimation sprites / the resting caught ball)
function BattleState:drawAnimLayer(colorized)
  -- engine/items/item_effects.asm:543
  if self.fieldCleared then return end
  local colorFn
  if colorized then
    -- fresh per-frame memo (palette set + color triples), one long-lived
    -- closure: colorFn runs up to four times per OAM tile
    self.animColorMemo = {}
    colorFn = self.animColorFn
    if not colorFn then
      colorFn = function(s, px, py)
        return self:animSpriteColors(s, px, py, self.animColorMemo)
      end
      self.animColorFn = colorFn
    end
  end
  if self.animPlaying and self.animPlayer then
    love.graphics.setColor(1, 1, 1, 1)
    pcall(self.animPlayer.draw, self.animPlayer, colorFn)
  elseif self.lockedBall and self.animPlayer then
    -- the resting closed ball stays on screen through the caught text
    -- (the $43 chain ends after SHAKE_ANIM and the GB never clears the
    -- ball's OAM entries until the battle screen is torn down)
    love.graphics.setColor(1, 1, 1, 1)
    pcall(self.animPlayer.drawSprites, self.animPlayer, self.lockedBall,
          colorFn)
  end
end

-- ------------------------------------------------------------------
-- Mod-facing battle sprite scaling.  The enemy front pic draws at 1x and
-- the player back pic at 2x on the GB; a mod can override either per
-- species (pokemon.battleScaleFront / battleScaleBack) or per image path
-- (the battle_sprite_scales registry, which is the only handle on the
-- non-species pics like the trainer back).  These resolvers and the
-- placement math are pure (no love.*) so the grounding contract -- feet
-- pinned at any scale -- is unit-tested directly.
-- ------------------------------------------------------------------

-- the vanilla scale for a side: enemy front 1x, player back 2x
BattleState.BATTLE_SCALE_DEFAULT = { front = 1, back = 2 }

-- image-level override for an asset path, or nil.  scales is the merged
-- data.battle_sprite_scales table (record id -> { path, scale }).
function BattleState.imageBattleScale(scales, path)
  if not scales or not path then return nil end
  for id, rec in pairs(scales) do
    if id ~= "_owners" and type(rec) == "table" and rec.path == path then
      return rec.scale
    end
  end
  return nil
end

-- effective battle scale for a pic: image-level override, else the
-- species-level override for the side, else the side default.  side is
-- "front" (enemy) or "back" (player); species may be nil (a non-species
-- pic like the trainer back, which only image-level scaling reaches).
function BattleState.resolveBattleScale(data, side, path, species)
  local img = data and BattleState.imageBattleScale(data.battle_sprite_scales, path)
  if img then return img end
  local def = species and data and data.pokemon and data.pokemon[species]
  local field = side == "back" and "battleScaleBack" or "battleScaleFront"
  local override = def and def[field]
  if override then return override end
  return BattleState.BATTLE_SCALE_DEFAULT[side] or 1
end

-- Player (back) placement: feet flush on the text-box top (y=96) at any
-- scale, with the left transparent columns pulled back so opaque pixels
-- land where hardware's white-on-white columns left them.  Returns the
-- top-left x, y and the scale (slide/shake offsets are added by the
-- caller).  Feet stay at 96 for every scale: y + (h - pad) * scale == 96.
function BattleState.backPlacement(w, h, pad, padL, scale)
  return 8 - padL * scale, 96 - (h - pad) * scale, scale
end

-- Enemy (front) placement: given the s=1 slot origin (ex, ey) from the
-- 7x7 tile layout, keep the bottom edge and horizontal centre pinned as
-- the pic scales -- the same compensation AnimateSendingOutMon's grow
-- uses.  Returns top-left x, y and the scale.  The bottom edge stays put
-- for every scale: y + h * scale == ey + h.
function BattleState.frontPlacement(ex, ey, w, h, scale)
  return ex + w * (1 - scale) / 2, ey + h * (1 - scale), scale
end

-- Front/trainer pics: LoadUncompressedSpriteData centers the sprite in
-- a 7x7 tile buffer, then CopyUncompressedPicToTilemap places that
-- buffer at hlcoord 12,0.  Horizontal pad is floor((8-w)/2) tiles;
-- vertical pad is (7-h) -- bottom-aligned inside the 7x7.
local function enemyPicXY(img, slide, sx, sy)
  local tw = math.floor(img:getWidth() / 8)
  local th = math.floor(img:getHeight() / 8)
  if tw < 1 then tw = 1 elseif tw > 7 then tw = 7 end
  if th < 1 then th = 1 elseif th > 7 then th = 7 end
  local hPad = math.floor((8 - tw) / 2)
  local vPad = 7 - th
  return 96 + 8 * hPad - slide + sx, 8 * vPad + sy
end

-- the two mon pics (or the trainer/back pics), offset by the window
-- shake -- on the GB the pics are BG tiles, so they move with it
-- onlySide ("player" / "enemy") draws one side's pic alone, and
-- skipMenuClip drops the move-menu row clip below: the widescreen layout
-- composites each side into its own region of a taller battlefield, where
-- neither the other side's pixels nor the classic menu rows apply.
function BattleState:drawPicsLayer(slide, sx, sy, onlySide, skipMenuClip)
  -- engine/menus/pokedex.asm:581-582
  if self.fieldCleared then return end
  -- The move-select boxes are BG tiles on the GB, so they REPLACE the
  -- player pic's rows: the TYPE/PP box at (0,8) (PrintMenuItem) wipes
  -- pic rows 8+, and Mimic's copy menu at (0,7) (MoveSelectionMenu
  -- .mimicmenu) wipes rows 7+.  The port draws pics above the menu
  -- layer in the colorized pipeline, so clip them to the visible rows.
  local g = love.graphics
  local clipY = not skipMenuClip and self:bottomUIVisible()
                and (self.phase == "mimicSelect" and 56
                     or self.phase == "moveSelect" and 64)
                or nil
  local clipped, cs1, cs2, cs3, cs4
  if clipY and g.getScissor and g.intersectScissor then
    cs1, cs2, cs3, cs4 = g.getScissor()
    g.intersectScissor(0, 0, 160, clipY)
    clipped = true
  end
  -- Enemy: front sprite in the 7x7 slot at hlcoord 12,0.
  if onlySide ~= "player" and self.showEnemyTrainer and self.trainerPic then
    -- the enemy trainer pic holds the mon slot until the send-out
    local img = self:picImage(self.trainerPic)
    love.graphics.setColor(1, 1, 1, 1)
    local ex, ey = enemyPicXY(img, slide, sx, sy)
    -- SlideTrainerPicOffScreen / _ScrollTrainerPicAfterBattle offset (#317)
    love.graphics.draw(img, ex + self:picOffset("foe"), ey)
  elseif onlySide ~= "player"
     and self.enemy and self.enemy.sprite and not self.enemyHidden
     and not self.enemySendingOut and not self:fxHidden(self.enemy) then
    local img = self:picImage(self.enemy.sprite)
    love.graphics.setColor(1, 1, 1, 1)
    local ex, ey = enemyPicXY(img, slide, sx, sy)
    local s = BattleState.resolveBattleScale(self.data, "front",
      imagePathOf(img), self.enemy.mon and self.enemy.mon.species)
    local gs = self:growInScale(self.enemy)
    if gs then
      -- AnimateSendingOutMon: the downscaled pic keeps its bottom edge
      -- and horizontal center pinned to the mon's slot while it grows --
      -- the mod scale composes multiplicatively with the grow stage
      local eff = s * gs
      if eff > 0 then
        local dx, dy = BattleState.frontPlacement(ex, ey,
          img:getWidth(), img:getHeight(), eff)
        love.graphics.draw(img, dx, dy, 0, eff, eff)
      end
    else
      local dx, dy = BattleState.frontPlacement(ex, ey,
        img:getWidth(), img:getHeight(), s)
      self:drawBattlerPic(self.enemy, dx, dy, s,
        sx - slide + ((self.fx and self.fx.hudShakeX) or 0), sy)
    end
  end

  -- Player: back sprite at hlcoord 1,5 (x=8), 2x like the GB, feet at y=96.
  -- Left transparent columns (matted white) are pulled back so opaque
  -- pixels land where hardware's white-on-white columns left them.
  local hidePlayer = self.safari or self.demo
  if onlySide ~= "enemy" and self.showPlayerBack and self.playerBackPic then
    -- Red's (or the old man's) back pic until "Go!"; it stays up for
    -- the whole safari / catch-demo battle like the original
    local img = self:picImage(self.playerBackPic)
    local pad = imagePadBottom[self.playerBackPic] or 0
    local padL = imagePadLeft[self.playerBackPic] or 0
    -- the trainer back is a bare pic, not species-keyed, so only an
    -- image-level battle_sprite_scales entry can rescale it
    local s = BattleState.resolveBattleScale(self.data, "back",
      imagePathOf(self.playerBackPic), nil)
    love.graphics.setColor(1, 1, 1, 1)
    local dx, dy = BattleState.backPlacement(img:getWidth(), img:getHeight(),
      pad, padL, s)
    -- picOffset: SlideTrainerPicOffScreen walking the back pic off the left
    if imageBackCrop[self.playerBackPic] then
      -- engine/battle/core.asm:6212
      love.graphics.draw(img, self:picQuad(self, 0, 0, BACK_PIC_CROP,
          BACK_PIC_CROP, img:getWidth(), img:getHeight()),
        dx + slide + sx + self:picOffset("back"), dy + sy, 0, s, s)
    else
      love.graphics.draw(img, dx + slide + sx + self:picOffset("back"),
                         dy + sy, 0, s, s)
    end
  elseif onlySide ~= "enemy"
     and self.player and self.player.sprite and not hidePlayer
     and not self.sendingOut and not self:fxHidden(self.player) then
    local img = self:picImage(self.player.sprite)
    love.graphics.setColor(1, 1, 1, 1)
    -- feet flush on the text box top (y=96), ignoring baked-in padding
    local pad = imagePadBottom[self.player.sprite] or 0
    local padL = imagePadLeft[self.player.sprite] or 0
    local s = BattleState.resolveBattleScale(self.data, "back",
      imagePathOf(self.player.sprite),
      self.player.mon and self.player.mon.species)
    local gs = self:growInScale(self.player) or self:shrinkOutScale(self.player)
    if gs then
      -- the player-side AnimateSendingOutMon grow (core.asm:1757-1762) and
      -- the AnimateRetreatingPlayerMon shrink (core.asm:1769-1796)
      local eff = s * gs
      if eff > 0 then
        -- the retreat stages sit one tile right of the grow-in's
        -- (hlcoord 3,7 / 4,9 vs 2,7 / 3,9, core.asm:1770-1788) (#1563)
        local shrinkX = self.shrinkOut
          and self.shrinkOut.battler == self.player and 8 or 0
        local gx = 8 + shrinkX - padL * s + img:getWidth() * s * (1 - gs) / 2 + sx
        local gy = 96 - (img:getHeight() - pad) * eff + sy
        if imageBackCrop[self.player.sprite] then
          -- engine/battle/scale_sprites.asm:1-3
          love.graphics.draw(img, self:picQuad(self.player, 0, 0,
            BACK_PIC_CROP, BACK_PIC_CROP, img:getWidth(), img:getHeight()),
            gx, gy, 0, eff, eff)
        else
          love.graphics.draw(img, gx, gy, 0, eff, eff)
        end
      end
    else
      local dx, dy = BattleState.backPlacement(img:getWidth(),
        img:getHeight(), pad, padL, s)
      -- picOffset: StarterPikachuBattleEntranceAnimation walking the pic in
      -- from the left -- engine/battle/pikachu_entrance_anim.asm:1
      self:drawBattlerPic(self.player, dx + sx + self:picOffset("playerMon"),
                          dy + sy, s, sx + self:picOffset("playerMon"), sy)
    end
  end
  if clipped then
    if cs1 then
      g.setScissor(cs1, cs2, cs3, cs4)
    else
      g.setScissor()
    end
  end
end

-- the BG-tile UI: HUDs, pokeball rows, safari ball count.  Grayscale;
-- the zone pass colors it in colorized mode.
function BattleState:drawHUDs(slide)
  -- engine/menus/pokedex.asm:581-582
  if self.fieldCleared then return end
  -- the HUD clears with the send-out text (ClearScreenArea,
  -- core.asm:1414-1417) and DrawEnemyHUDAndHPBar (1435) only redraws
  -- it after the grow-in + cry
  -- In colorized modes the zone pass (drawZonePass over BATTLE_ZONES pal 0/1)
  -- recolors the bar's DMG gray fill by region, so drawHPBar must skip its
  -- per-pixel tint (grayFill) -- otherwise GREENBAR's red-channel-0 fill
  -- double-applies and the zone shade shader maps the whole bar to black (#229).
  local grayFill = self:colorMode()
  local showStatus = self:statusHUDVisible()
  local barData = self.data
  local fx = self.fx
  local hudShake = (fx and fx.hudShakeX) or 0
  -- FaintEnemyPokemon clears the enemy HUD area; it stays blank through
  -- TrainerAboutToUseText until DrawEnemyHUDAndHPBar after the next send-out
  -- ...and it is not up yet during the intro text either: a wild battle's
  -- DrawEnemyHUDAndHPBar is called from _InitBattleCommon (core.asm:6763)
  -- AFTER PrintBeginningBattleText returns, so "Wild X appeared!" shows the
  -- player's ball row with no enemy HUD beside it (#317)
  if showStatus and self.enemy and not self.showEnemyTrainer
     and not self.enemySendingOut and not self.enemyHudPending
     and not self:growInScale(self.enemy) and slide == 0
     and not self.introBalls and not self.enemy.fainted then
    -- enemy HUD (DrawEnemyHUDAndHPBar): name row 0, <LV>+level (4,1),
    -- HP bar (2,2) with the vertical tick at (1,2), underline row 3;
    -- AnimationShakeEnemyHUD nudges just this block via SCX
    if hudShake ~= 0 then
      love.graphics.push()
      love.graphics.translate(hudShake, 0)
    end
    love.graphics.setColor(0, 0, 0, 1)
    local enemyNameX = nameX(1, self.enemy.name)
    local enemyNameWidth = Font.draw(self.enemy.name, enemyNameX, 0)
    if self:caughtMarkerVisible() then
      self:drawCaughtBall(enemyNameX + enemyNameWidth, 0)
      love.graphics.setColor(0, 0, 0, 1)
    end
    if self.enemy.shownStatus then
      Font.draw(self:statusLabel({ status = self.enemy.shownStatus }), 40, 8)
    elseif LevelDisplay.visible(self.enemy.mon, "battle.enemy", self.game) then
      -- home/pokemon.asm:335-345
      if self.enemy.mon.level < 100 then
        hudTile(0x6E, 32, 8) -- <LV>
        Font.draw(tostring(self.enemy.mon.level), 40, 8)
      else
        Font.draw(tostring(self.enemy.mon.level), 32, 8)
      end
    end
    hudTile(0x73, 8, 16)
    drawHPBar(barData, 2, 2,
              { hp = shownHP(self.enemy), stats = self.enemy.mon.stats },
              nil, grayFill, nil, self.enemy.shownPx)
    hudTile(0x74, 8, 24)
    for i = 2, 9 do hudTile(0x76, i * 8, 24) end
    hudTile(0x78, 80, 24)
    if hudShake ~= 0 then
      love.graphics.pop()
    end
  end

  -- ReplaceFaintedEnemyMon -> DrawEnemyPokeballs (core.asm:896,
  -- draw_hud_pokeball_gfx.asm:9-11 -> SetupEnemyPartyPokeballs :33-45):
  -- between a KO and the next send-out the foe's ball row sits in the enemy
  -- HUD block FaintEnemyPokemon cleared, over the chrome PlaceEnemyHUDTiles
  -- writes with it -- the same $73 (1,2) / $74 (1,3) / $76 run / $78 tiles
  -- the live HUD draws, minus the HP bar (#283).  Its own block rather than
  -- a third arm of showIntroBalls below: that window is DrawAllPokeballs's
  -- (#317) and clears for the rest of the battle, this one reopens on every
  -- enemy faint.  wBaseCoordX $48 / wBaseCoordY $20 stepping -8 is screen
  -- (64,16) leftward, the same row the intro draws.
  if self.showEnemyBalls and self.enemyParty and slide == 0 then
    hudTile(0x73, 8, 16)
    hudTile(0x74, 8, 24)
    for i = 2, 9 do hudTile(0x76, i * 8, 24) end
    hudTile(0x78, 80, 24)
    love.graphics.setColor(1, 1, 1, 1)
    self:drawBallRow(self.enemyParty, 64, 16, -8)
  end

  -- A safari / old-man battle has no player mon out, so no player HUD (see
  -- hidePlayer below).  Nothing takes its place: PrintSafariZoneSteps -- the
  -- "nnn/500 / BALLx nn" box -- is start-menu only and returns early off the
  -- nine interior maps (engine/overworld/player_state.asm:219-224), so no
  -- ball count belongs over the battlefield.  The count lives in the BALL
  -- menu item instead (drawTextArea, #540).
  -- Party pokeball rows and the HUD chrome under them, for exactly the
  -- window DrawAllPokeballs owns (common_text.asm:27, with the intro text).
  -- SetupOwnPartyPokeballs runs in EVERY battle, so the player's row belongs
  -- on the wild intro too -- keying it off the enemy trainer pic meant a
  -- wild battle never drew one (#317) -- and SetupEnemyPartyPokeballs is
  -- skipped when wIsInBattle == 1, so only a trainer/link battle gets the
  -- foe's row.  Gating on introBalls rather than on the pics also stops the
  -- rows coming back when the beaten trainer scrolls in (#282):
  -- _ScrollTrainerPicAfterBattle redraws tilemap columns and never touches
  -- OAM, which ClearSprites emptied when the intro text was dismissed.
  local showIntroBalls = self.introBalls == true and slide == 0
  if showIntroBalls then
    if self.enemyParty and (self.kind == "trainer" or self.kind == "link") then
      -- PlaceEnemyHUDTiles (hlcoord 1,2): $73, then $74 + 8x $76 + $78
      -- rightward along row 3 (draw_hud_pokeball_gfx.asm:133-165)
      hudTile(0x73, 8, 16)
      hudTile(0x74, 8, 24)
      for i = 2, 9 do hudTile(0x76, i * 8, 24) end
      hudTile(0x78, 80, 24)
      love.graphics.setColor(1, 1, 1, 1)
      self:drawBallRow(self.enemyParty, 64, 16, -8)
    end
    -- PlacePlayerHUDTiles (hlcoord 18,10): $73, then $77 + 8x $76 + $6F
    -- LEFTWARD along row 11 (draw_hud_pokeball_gfx.asm:119-131)
    hudTile(0x73, 144, 80)
    hudTile(0x77, 144, 88)
    for i = 10, 17 do hudTile(0x76, i * 8, 88) end
    hudTile(0x6F, 72, 88)
    love.graphics.setColor(1, 1, 1, 1)
    self:drawBallRow(self:playerPartyView(), 88, 80, 8)
  end
  local hidePlayer = self.safari or self.demo
  -- RemoveFaintedPlayerMon clears the player HUD (core.asm:1024-1026) and
  -- nothing redraws it until the next SendOutMon (#1721)
  if showStatus and self.player and not hidePlayer and not self.showPlayerBack
     and slide == 0 and not self.player.fainted then
    -- player HUD (DrawPlayerHUDAndHPBar): name (10,7), <LV>+level
    -- (14,8), HP bar (10,9), HP numbers row 10, underline row 11 with
    -- the tick at (18,10) and the triangle at (9,11)
    love.graphics.setColor(0, 0, 0, 1)
    Font.draw(self.player.name, nameX(10, self.player.name), 56)
    if self.player.shownStatus then
      Font.draw(self:statusLabel({ status = self.player.shownStatus }), 120, 64)
    elseif LevelDisplay.visible(self.player.mon, "battle.player", self.game) then
      -- home/pokemon.asm:335-345
      if self.player.mon.level < 100 then
        hudTile(0x6E, 112, 64) -- <LV>
        Font.draw(tostring(self.player.mon.level), 120, 64)
      else
        Font.draw(tostring(self.player.mon.level), 112, 64)
      end
    end
    drawHPBar(barData, 10, 9,
              { hp = shownHP(self.player), stats = self.player.mon.stats },
              1, grayFill, nil, self.player.shownPx) -- wHPBarType 1: the $6D cap
    Font.draw(("%3d/%3d"):format(shownHP(self.player), self.player.mon.stats.hp), 88, 80)
    hudTile(0x73, 144, 80)
    hudTile(0x77, 144, 88)
    for i = 10, 17 do hudTile(0x76, i * 8, 88) end
    hudTile(0x6F, 72, 88)
  end
end

function BattleState:drawTextArea()
  if not self:bottomUIVisible() then return end
  -- Gold only: routes the command box and its labels through GbcPalette,
  -- the same fix TextBox.lua got for dialogue. moveSelect/mimicSelect below
  -- aren't migrated yet since they need their own interior-patch handling
  -- (see #240).
  local gold = self.game and self.game.save
    and (self.game.save.generation == 2 or self.game.save.version == "gold")
  local Chrome = gold and Chrome2 or nil
  local function box(tx, ty, tw, th)
    if Chrome then
      Chrome.paletteBox(tx, ty, tw, th)
    else
      Font.drawBox(tx, ty, tw, th)
      love.graphics.setColor(0, 0, 0, 1)
    end
  end
  local drawGlyph, finishGlyph = Font.drawCode, nil
  if Chrome then
    local _, dg, fg = Chrome.paletteGlyphs(Chrome.DEFAULT_BOX_PALETTE)
    drawGlyph, finishGlyph = dg, fg
  end
  local function text(str, x, y)
    -- home/text.asm:62-72
    for line in (str .. "\n"):gmatch("(.-)\n") do
      local pen = x
      for _, code in ipairs(Font.encode(line)) do
        drawGlyph(code, pen, y)
        pen = pen + Font.advanceOf(code)
      end
      y = y + 16
    end
  end

  box(0, 12, 20, 6)
  if self.phase == "messages"
     and (self.current or self.animPlaying or self.msgHold) then
    -- during the move animation self.current is nil but shown still holds
    -- the "used X!" lines; keep drawing them like pokered, whose move
    -- animations only touch sprites and never the textbox tilemap (#296)
    -- rolling 2-line window: shown[1] at row y=112, shown[2] at y=128 (battle
    -- text uses every other tile row, hlcoord *,14 / *,16).  scrollPx animates
    -- the lines up one row (ScrollTextUpOneLine) so a 3rd line scrolls into
    -- view instead of drawing off-screen at y=144 (#216).
    local off = self.scrollPx or 0
    local ys = { 112, 128 }
    -- home/text.asm:264
    local arrowCell = (self.msgWaiting or self.msgPrompt) and off == 0
      and self:arrowOwnsCell()
    for li, line in ipairs(self.shown or {}) do
      local y = (ys[li] or 128) + off
      local pen = 8
      for i = 1, #line do
        if not (arrowCell and li == 2 and i == 18) then
          drawGlyph(line[i], pen, y)
        end
        pen = pen + Font.advanceOf(line[i])
      end
    end
    -- home/text.asm:440
    if (self.msgWaiting or self.msgPrompt) and self.frame % 60 < 30 then
      drawGlyph(0xEE, 18 * 8, 16 * 8)
    end
  elseif self.phase == "menu" and self.demo then
    -- engine/battle/core.asm:2038-2049
    box(8, 12, 12, 6)
    -- data/text_boxes.asm:68-70
    text(self:romLine("BattleMenuText"), 80, 112)
    drawGlyph(0xED, 72, (self.demoTimer or 0) <= self:demoDelays() and 112 or 128)
  elseif self.phase == "menu" then
    local col = (self.menuIndex - 1) % 2
    local row = math.floor((self.menuIndex - 1) / 2)
    if self.safari then
      -- SAFARI_BATTLE_MENU_TEMPLATE: full-width box, "BALLx  BAIT /
      -- THROW ROCK  RUN" from (2,14)
      box(0, 12, 20, 6)
      -- data/text_boxes.asm:72-74
      text(self:romLine("SafariZoneBattleMenuText"), 16, 112)
      -- DisplayBattleMenu .safariLeftColumn / .safariRightColumn print
      -- wNumSafariBalls at hlcoord 7,14 with `lb bc, 1, 2` -- one byte, two
      -- digits, space padded -- right after the "BALLx" label at columns
      -- 2..6 (engine/battle/core.asm:2074-2079, 2107-2112) (#540)
      text(("%2d"):format(self.safari.balls), 56, 112)
      drawGlyph(0xED, (col == 0 and 8 or 104), 112 + row * 16)
    else
      -- BATTLE_MENU_TEMPLATE: box (8,12)-(19,17), "FIGHT <PK><MN> /
      -- ITEM  RUN" from (10,14); cursor columns 9 / 15
      box(8, 12, 12, 6)
      -- data/text_boxes.asm:68-70
      text(self:romLine("BattleMenuText"), 80, 112)
      drawGlyph(0xED, (col == 0 and 72 or 120), 112 + row * 16)
    end
  elseif self.phase == "moveSelect" then
    -- pokered MoveSelectionMenu: move list in a box at (4,12) 16x6,
    -- names at column 6 from row 13, cursor at column 5.  PrintMenuItem:
    -- the TYPE/PP box at (0,8) 11x5, with "TYPE/" at (1,9), the type at
    -- (2,10) and "PP cur/max" at (5,11); its bottom border merges into
    -- the move box's top border ('─' at (4,12), '┘' at (10,12)).
    Font.drawBox(0, 8, 11, 5)
    Font.drawBox(4, 12, 16, 6)
    -- Those two cells are REPLACED on hardware: MoveSelectionMenu writes them
    -- straight into the tilemap over the border it just laid down
    -- (core.asm:2492-2501), and PrintMenuItem's own TextBoxBorder then redraws
    -- the whole row on top (core.asm:2838-2844).  Font.drawCode blits a
    -- black-on-transparent glyph instead, so the tile underneath survives: the
    -- move box's '┌' keeps its Poké Ball corner showing through the '─', and
    -- the '─' the move box drew at (10,12) pokes two dots out from under the
    -- '┘' (#240).  Wipe each cell back to box white first, the way a tilemap
    -- write does.
    love.graphics.setColor(1, 1, 1, 1)
    love.graphics.rectangle("fill", 32, 96, 8, 8)
    love.graphics.rectangle("fill", 80, 96, 8, 8)
    Font.drawCode(Font.BORDER.h, 32, 96)
    Font.drawCode(Font.BORDER.br, 80, 96)
    love.graphics.setColor(0, 0, 0, 1)
    -- engine/battle/misc.asm:37
    for i = 1, 4 do
      local mv = self.player.curMoves[i]
      if mv then
        -- unknown ids (mod-injected moves) print raw instead of crashing
        local def = self.data.moves[mv.id]
        Font.draw(def and def.name or tostring(mv.id), 48, 96 + i * 8)
      else
        Font.draw("-", 48, 96 + i * 8)
      end
    end
    -- Swap cursor: SelectMenuItem parks the hollow arrow on the marked row
    -- (core.asm:2600-2607), then HandleMenuInput's PlaceMenuCursor writes the
    -- filled arrow into the tilemap over it whenever the cursor sits there
    -- (home/window.asm:184-185), so the current row is always filled.  Only
    -- one glyph may land per cell -- drawCode blits black-on-transparent, so
    -- stacking 0xED over 0xEC would merge the two arrows (#814).
    Font.drawCode(0xED, 40, 96 + self.moveIndex * 8)
    if self.moveSwapIndex and self.moveSwapIndex ~= self.moveIndex then
      Font.drawCode(0xEC, 40, 96 + self.moveSwapIndex * 8)
    end
    local sel = self.player.curMoves[self.moveIndex]
    if sel then
      local def = self.data.moves[sel.id]
      if self.player.disabledSlot == self.moveIndex then
        -- engine/battle/core.asm:2909-2910
        Font.draw(self:romLine("DisabledText"), 8, 80)
      elseif def then
        -- engine/battle/core.asm:2886-2892
        Font.draw(self:romLine("TypeText"), 8, 72)
        Font.draw("/", 40, 72)
        -- the type record's display name (a mod type shows its name, and
        -- PSYCHIC_TYPE prints PSYCHIC like the original). self.data is
        -- game.data by reference (set above TypeChart.load(game.data)), so
        -- this is a no-op against TypeChart's own cache today -- kept for
        -- the same call convention as the pre-battle screens (SummaryMenu,
        -- HallOfFame) that genuinely need the explicit data.
        Font.draw(def.type and TypeChart.displayName(def.type, self.data) or "", 16, 80)
        local maxPP = Pokemon.maxPP(def.pp, sel.ppUps)
        Font.draw(("%2d/%2d"):format(sel.pp, maxPP), 40, 88)
      end
    end
  elseif self.phase == "mimicSelect" then
    -- Mimic's copy menu (MoveSelectionMenu .mimicmenu, core.asm:2506-2517):
    -- 16x6 box at (0,7), names from (2,8), cursor at column 1
    Font.drawBox(0, 7, 16, 6)
    love.graphics.setColor(0, 0, 0, 1)
    -- engine/battle/misc.asm:37
    for i = 1, 4 do
      local m = self.mimicMoves[i]
      local def = m and self.data.moves[m.id]
      Font.draw(m and (def and def.name or tostring(m.id)) or "-",
        16, (7 + i) * 8)
    end
    Font.drawCode(0xED, 8, (7 + self.mimicIndex) * 8)
    -- engine/battle/core.asm:2689-2690
    Font.draw(self:romLine("WhichTechniqueString"), 8, 112)
  end
  if finishGlyph then finishGlyph() end
end

function BattleState:draw()
  if self:wideLayout() then return WideBattle.draw(self) end
  return self:drawClassic()
end

function BattleState:drawClassic()
  -- AskName: ClearSprites + wild ClearScreenArea -- white field under the
  -- nickname TextBox / YES/NO (naming_screen.asm); overlays draw on top.
  if self.blankForAskName or self.blackoutBlank then
    love.graphics.setColor(1, 1, 1, 1)
    love.graphics.rectangle("fill", 0, 0, 160, 144)
    return
  end
  local fx = self.fx
  -- window shakes (SE_SHAKE_SCREEN / the enemy-hit vertical shake);
  -- the animations-off fallback keeps the old +-2 alternation
  local sx = (fx and fx.shakeX) or 0
  local sy = (fx and fx.shakeY) or 0
  if sx == 0 and sy == 0 and fx and fx.shake and fx.shake > 0 then
    sx = self.frame % 4 < 2 and 2 or -2
  end
  -- intro slide-in offset: 2 px per frame, so 144 px over 72 frames
  local slide = (self.introSlide or 0) * Timing.BATTLE_SLIDE_PX_PER_FRAME

  if self:colorMode() then
    -- SGB pipeline: gray BG canvas -> (wavy) -> zone recolor with the
    -- BGP fade -> mon pics -> OAM anim sprites (never BGP-faded)
    local g = love.graphics
    local prev = g.getCanvas()
    local wavy = fx and fx.wavy
    g.setCanvas(self.bgCanvas)
    g.setColor(1, 1, 1, 1)
    g.rectangle("fill", 0, 0, 160, 144)
    self:drawHUDs(slide)
    self:drawTextArea()
    if wavy then
      -- the mon pics are BG tiles on the GB, so SE_WAVY_SCREEN bends
      -- them too: bake them into the canvas as DMG grays and let the
      -- zone pass color them by region (exactly what the SGB did)
      self.grayPics = true
      g.setScissor(0, 0, 160, 96) -- BG pics live above the text box
      self:drawPicsLayer(slide, 0, 0)
      g.setScissor()
      self.grayPics = nil
    end
    g.setCanvas(prev)
    self:drawZonePass(self:applyWavy(self.bgCanvas), sx, sy)
    if not wavy then
      -- the pics are BG tiles in rows 0-11 on the GB: they can never
      -- cover the text box, whatever the SE offsets do (a vertical
      -- window shake moves the box down with everything else)
      g.setScissor(0, 0, 160, 96 + math.max(0, sy))
      self:drawPicsLayer(slide, sx, sy)
      g.setScissor()
    end
    self:drawAnimLayer(true)
  else
    -- flat fallback (headless / no shader support): pre-colorized pics
    -- on white, no palette fades
    love.graphics.setColor(1, 1, 1, 1)
    love.graphics.rectangle("fill", 0, 0, 160, 144)
    local shaking = sx ~= 0 or sy ~= 0
    if shaking then
      love.graphics.push()
      love.graphics.translate(sx, sy)
    end
    self:drawPicsLayer(slide, 0, 0)
    self:drawHUDs(slide)
    self:drawAnimLayer(false)
    self:drawTextArea()
    if shaking then
      love.graphics.pop()
    end
  end
  -- screen flash (flash-effect moves without the subanimation player):
  -- white flicker overlay
  if fx and fx.flash and fx.flash > 0 and self.frame % 4 < 2 then
    love.graphics.setColor(1, 1, 1, 0.85)
    love.graphics.rectangle("fill", 0, 0, 160, 144)
  end
  love.graphics.setColor(1, 1, 1, 1)
  -- battle.overlay: shiny sparkles, custom HUD chrome, etc.  Draw-only;
  -- the vanilla link is a no-op so an empty chain costs nothing.
  if Runtime.wantsHook("battle.overlay") then
    Runtime.call("battle.overlay", function() end, self)
  end
end

  -- Exportar helper de iconos de Poké Balls para el resto del estado
  S.balls = balls
end

return M
