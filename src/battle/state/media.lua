-- Módulo de medios, caché de imágenes, paletas y filtros para BattleState.
local Assets = require("src.render.Assets")

local M = {}

function M.install(BattleState, S)
local imageCache = {}
-- The three tables below are keyed by the Image OBJECT, not by a path, and a
-- running battle holds the pics it built at enter() (battler.sprite,
-- playerBackPic, trainerPic).  Weak keys let a dropped pic's row go with it,
-- so invalidate() can drop the path cache without orphaning what is on
-- screen right now (#316).
local WEAK_KEYS = { __mode = "k" }
-- fully transparent rows below a pic's content (the extracted 32x32 back
-- pics carry baked-in padding); used to sit the pic flush on the text box
local imagePadBottom = setmetatable({}, WEAK_KEYS)
-- fully transparent columns left of a pic's content; at 2x (back pics)
-- this is subtracted from hlcoord 1,5 so opaque pixels match hardware,
-- where those columns were white-on-white rather than shifted content
local imagePadLeft = setmetatable({}, WEAK_KEYS)
local imageBackCrop = setmetatable({}, WEAK_KEYS)
local BACK_PIC_SIZE, BACK_PIC_CROP = 32, 28
-- image -> { path, pal } so palette-fade variants (see fadeImage) can be
-- rebuilt for any battle pic, whatever code loaded it
local imageMeta = setmetatable({}, WEAK_KEYS)
-- image -> memoized fadeImage / blackImage variants (the per-frame picImage
-- lookups).  They cache what getImage returned, so invalidate() drops them
-- together with imageCache.
local function newDerivedMemo()
  return { fade = setmetatable({}, WEAK_KEYS),
           black = setmetatable({}, WEAK_KEYS) }
end
local derivedMemo = newDerivedMemo()
local function mattedPic(path)
  return path:sub(1, 17) == "assets/generated/"
      or path:sub(1, 17) == "save/mod-derived/"
end

-- pal = { name, colors } recolors the 4 GB shades like the Super Game Boy.
-- trueColor art (14 §the 4-shade contract) opts out of the quantize
-- entirely, so its palette variant collapses back onto the plain path.
local function getImage(path, pal, trueColor)
  if not path then return nil end
  if trueColor and require("src.render.PaletteFX").honorsTrueColor() then
    pal = nil
  else
    trueColor = nil
  end
  local key = pal and (path .. "#" .. pal.name) or path
  if not imageCache[key] then
    local img, pad, padL, backCrop = nil, 0, 0, false
    if love.image and love.image.newImageData then
      local id = Assets.imageData(path)
      if pal then
        local c = pal.colors
        id:mapPixel(function(_, _, r, g, b, a)
          if a == 0 then return r, g, b, a end
          local col = r > 0.83 and c[1] or r > 0.5 and c[2]
                      or r > 0.17 and c[3] or c[4]
          return col[1] / 255, col[2] / 255, col[3] / 255, a
        end)
      end
      local w, h = id:getDimensions()
      if mattedPic(Assets.resolve(path)) then
        local bottom = h - 1
        while bottom >= 0 do
          local opaque = false
          for x = 0, w - 1 do
            local _, _, _, a = id:getPixel(x, bottom)
            if a > 0 then opaque = true break end
          end
          if opaque then break end
          bottom = bottom - 1
        end
        local left = 0
        while left < w do
          local opaque = false
          for y = 0, h - 1 do
            local _, _, _, a = id:getPixel(left, y)
            if a > 0 then opaque = true break end
          end
          if opaque then break end
          left = left + 1
        end
        pad = h - 1 - bottom
        padL = left
        -- engine/battle/scale_sprites.asm:1-3
        -- engine/battle/core.asm:6202-6212
        if w == BACK_PIC_SIZE and h == BACK_PIC_SIZE
           and (path:find("/battle/back/", 1, true)
                or path:find("/battle/%a+b%.png$")) then
          pad, padL, backCrop = BACK_PIC_SIZE - BACK_PIC_CROP, 0, true
        end
      end
      img = love.graphics.newImage(id)
    else
      img = Assets.image(path) -- headless stub: no pixel access
    end
    imageCache[key] = img
    imagePadBottom[img] = pad
    imagePadLeft[img] = padL
    imageBackCrop[img] = backCrop or nil
    imageMeta[img] = { path = path, pal = pal, trueColor = trueColor or nil }
  end
  return imageCache[key]
end

-- Hot reload / COLORS change (PaletteFX.setMode calls this): the next
-- getImage re-resolves every pic through the asset search path and
-- re-measures its ground padding.  ONLY the path->image cache is dropped.
-- Wiping the three per-image tables as well orphaned the pics a running
-- battle already holds: imagePadBottom went nil, so backPlacement lost the
-- four transparent rows it grounds the back pic on and the pic jumped
-- pad * 2x = 8px UP the frame COLORS changed (#316), and imageMeta went nil,
-- so picImage's forced-mono grayImage (#207), fadeImage's BGP variants and
-- imagePathOf's battle_sprite_scales lookup all silently stopped resolving.
-- Those rows are weak-keyed, so entries for pics nothing references any more
-- are collected on their own rather than leaking.
function BattleState.invalidate()
  imageCache = {}
  derivedMemo = newDerivedMemo()
end

Assets.register(BattleState.invalidate)

-- the species' SGB palette (active COLORS pack), or nil
local function monPalette(data, species)
  local PaletteFX = require("src.render.PaletteFX")
  local colors = PaletteFX.monPal(data, species)
  if not colors then return nil end
  local name = PaletteFX.monPalName(data, species)
  -- prefix so GBC vs RED++ cache keys don't collide on shared names
  if PaletteFX.usesGbcPack() then name = "redpp:" .. name end
  return { name = name, colors = colors }
end

-- MarowakAnim OBJ pics under OAM_PAL1:
-- engine/battle/ghost_marowak_anim.asm:3-5,77
local function objPicPalette()
  local PaletteFX = require("src.render.PaletteFX")
  if not PaletteFX.usesSpriteObp() then return nil end
  local colors, group = PaletteFX.ogObjLit()
  if not colors then return nil end
  return { name = "obp1:" .. tostring(group), colors = colors }
end

local function objPic(path, trueColor)
  local pal = objPicPalette()
  if not pal then return nil end
  return getImage(path, pal, trueColor)
end

-- a named palette from the active COLORS pack as a getImage pal
local function namedPalette(data, name)
  local PaletteFX = require("src.render.PaletteFX")
  local colors = PaletteFX.pal(data, name)
    or (data and data.palettes and data.palettes.palettes
        and data.palettes.palettes[name])
  if not colors then return nil end
  local key = name
  if PaletteFX.usesGbcPack() then key = "redpp:" .. name end
  return { name = key, colors = colors }
end

-- Custom trainer portraits can opt into the same Advanced OBJ palette source
-- as their overworld walker. Vanilla trainers preserve the hardware-faithful
-- MEWMON fallback used during the battle introduction.
function BattleState.trainerPalette(data, trainer)
  if trainer and trainer.palette then
    local named = namedPalette(data, trainer.palette)
    if named then return named end
  end
  local source = trainer and trainer.paletteSource
  if source then
    local PaletteFX = require("src.render.PaletteFX")
    local colors, group = PaletteFX.spriteObp({ paletteSource = source }, trainer.id)
    if colors then
      return { name = "trainer:" .. source .. ":" .. tostring(group), colors = colors }
    end
  end
  return namedPalette(data, "MEWMON")
end

-- Yellow only: ROCKET with wTrainerNo >= $2a is Jessie & James, who share
-- the class and the name "ROCKET" but battle behind their own pic
-- (home/trainers2.asm IsFightingJessieJames).  picJessieJames exists only
-- in a Yellow cache extracted after #439, so an older cache keeps the
-- grunt pic until it is re-imported.
function BattleState.trainerPicPath(data, trainer, oppClass, partyIndex)
  if oppClass == "OPP_ROCKET" and (partyIndex or 1) >= 42
     and trainer and trainer.picJessieJames then
    return trainer.picJessieJames
  end
  if trainer and trainer.pic then return trainer.pic end
  local base = trainer and trainer.basePic and data.trainers[trainer.basePic]
  return base and base.pic or nil
end

-- trueColor on the trainer record, or on the basePic it reuses when the
-- subclass does not set the flag itself.  Explicit false stays false.
function BattleState.trainerTrueColor(data, trainer)
  if not trainer then return false end
  if trainer.trueColor ~= nil then
    return trainer.trueColor and true or false
  end
  local base = trainer.basePic and data and data.trainers
    and data.trainers[trainer.basePic]
  return (base and base.trueColor) and true or false
end

-- Load a trainer frontpic through getImage so a trueColor portrait skips
-- the 4-shade quantize the same way a species pic does.
function BattleState.trainerSprite(data, trainer, oppClass, partyIndex)
  return getImage(
    BattleState.trainerPicPath(data, trainer, oppClass, partyIndex),
    BattleState.trainerPalette(data, trainer),
    BattleState.trainerTrueColor(data, trainer))
end

-- The battle-BGP fade variant of a pic (AnimationFlashScreen and the
-- SetAnimationBGPalette effects remap the four BG shades; on the SGB
-- the colorizer then colors the REMAPPED shade, so a faded pic shows
-- palette[bgp[shade]]).  bgp = shade map {[0..3] -> 0..3} or nil.
local function fadeImage(img, bgp)
  if not bgp or not img then return img end
  local meta = imageMeta[img]
  if not meta then return img end
  -- a full-color pic has no DMG shades to remap
  if meta.trueColor then return img end
  -- picImage asks for this every drawn frame of a fade: memoize per
  -- (pic, shade map) instead of rebuilding the name string + palette table
  -- (meta is fixed per image; the map's four 0..3 shades are the rest of
  -- getImage's key, packed into one number)
  local mkey = bgp[0] * 64 + bgp[1] * 16 + bgp[2] * 4 + bgp[3]
  local row = derivedMemo.fade[img]
  local hit = row and row[mkey]
  if hit then return hit end
  local PaletteFX = require("src.render.PaletteFX")
  local base = meta.pal and meta.pal.colors or PaletteFX.GRAYS
  local name = (meta.pal and meta.pal.name or "GB")
               .. "&" .. bgp[0] .. bgp[1] .. bgp[2] .. bgp[3]
  local out = getImage(meta.path,
                       { name = name, colors = PaletteFX.permute(base, bgp) })
  if out then
    if not row then
      row = {}
      derivedMemo.fade[img] = row
    end
    row[mkey] = out
  end
  return out
end

-- the raw DMG-gray build of a colored pic (SE_WAVY_SCREEN bakes the
-- pics into the BG canvas so they wave with it; the zone pass then
-- colors them by region like the real SGB)
local function grayImage(img)
  local meta = imageMeta[img]
  if not meta or not meta.pal then return img end
  return getImage(meta.path) or img
end

-- SET_PAL_BATTLE_BLACK re-bake of a pic (engine/battle/core.asm:1151,
-- engine/gfx/palettes.asm:22-25); resolved like sgbBattlePals' blackout (#292).
local function blackImage(data, img)
  local meta = imageMeta[img]
  if not meta or meta.trueColor then return img end
  local PaletteFX = require("src.render.PaletteFX")
  local pack = PaletteFX.pack(data)
  local pals = pack and pack.palettes
  if not (pals and pals.BLACK) then return img end
  local colors = PaletteFX.usesYellowCgb() and pals.BLACK
                 or PaletteFX.pal(data, "BLACK") or pals.BLACK
  local name = PaletteFX.usesGbcPack() and "redpp:BLACK" or "BLACK"
  -- drawn every frame of the intro slide / blackout text: reuse the last
  -- bake while the resolved palette and cache name are unchanged
  local memo = derivedMemo.black[img]
  if memo and memo.colors == colors and memo.name == name then
    return memo.out
  end
  local out = getImage(meta.path, { name = name, colors = colors }) or img
  derivedMemo.black[img] = { colors = colors, name = name, out = out }
  return out
end

-- the asset path a loaded battle image came from (nil for the headless
-- stub images), so the battle_sprite_scales registry can be looked up by
-- the same path data references
local function imagePathOf(img)
  local m = imageMeta[img]
  return m and m.path
end

-- the image a battler pic actually draws with this frame
function BattleState:picImage(img)
  local PaletteFX = require("src.render.PaletteFX")
  -- #207: OG / OG INV / CLASSIC are forced-mono display modes.  A battle that
  -- exposes no SGB zones (sgbPalettes() == nil) has a whole-screen GRAYS zone
  -- invented by PaletteFX.ensureZones, so Renderer:endFrame re-thresholds the
  -- WHOLE finished frame through the shade shader a second time (keyed on the
  -- red channel).  A pic baked with the species' SGB color is then remapped
  -- again and loses its warm mid shades -- REDMON's reds 1.0/0.839 both land in
  -- the c0 bucket, collapsing CHARMANDER's body into the white paper and
  -- leaving only the outline.  Emit the raw DMG-gray build instead (exactly
  -- what the SE_WAVY_SCREEN grayPics path already does) so the downstream remap
  -- recolors 255->c0/170->c1/85->c2/0->c3 and all four shades survive; cool
  -- palettes (CYANMON reds 0.678/0.451) already rendered correctly.  This mode
  -- set mirrors PaletteFX.ensureZones / effectiveColors -- keep them in sync.
  local mono = PaletteFX.mode == "og" or PaletteFX.mode == "og_inv"
               or PaletteFX.mode == "classic" or PaletteFX.forcesRawGrays()
  if self.grayPics then return grayImage(img) end
  -- engine/battle/animations.asm:1097
  if mono then return fadeImage(grayImage(img), self:activeBgp()) end
  -- SET_PAL_BATTLE_BLACK covers every battle palette slot, so the pics go
  -- dark with the HP bars while the blackout text is up (#292).  The intro
  -- silhouette slide (SlidePlayerAndEnemySilhouettesOnScreen) darkens the
  -- same way: the original slides both pics in under the %11100100
  -- silhouette palette and only runs SET_PAL_BATTLE once they have landed,
  -- so a still-sliding pic reads as a black silhouette, exactly like the
  -- evolution movie's PAL_BLACK (#577).  Below the mono check on purpose:
  -- the forced-mono modes re-threshold the whole frame downstream, and the
  -- DMG had no SGB darkening to begin with.
  if self.blackedOut or (self.introSlide or 0) > 0 then
    return blackImage(self.data, img)
  end
  return fadeImage(img, self:activeBgp())
end

  -- Exportar utilidades compartidas al contexto común
  S.WEAK_KEYS = WEAK_KEYS
  S.imagePadBottom = imagePadBottom
  S.imagePadLeft = imagePadLeft
  S.imageBackCrop = imageBackCrop
  S.BACK_PIC_CROP = BACK_PIC_CROP
  S.getImage = getImage
  S.monPalette = monPalette
  S.objPicPalette = objPicPalette
  S.objPic = objPic
  S.namedPalette = namedPalette
  S.imagePathOf = imagePathOf
end

return M
