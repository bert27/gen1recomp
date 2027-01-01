-- Prof. Oak's Pokedex rating scale for the 251-species dex.
--
-- The original game rated owned species in bands of ten up to 140-149 and
-- called 150-151 complete.  This game registers 251 species, so the bands
-- keep going every ten species and the dex is complete at 250-251, the
-- same "all but the mythical" rule the original used for Mew.
--
-- Single source for every consumer (Oak in the lab, Oak's PC, the Hall of
-- Fame): the band key, the rating line and the rating jingle all come
-- from here, so no screen can keep rating against the old 151 ceiling.
--
-- Bands up to 140-149 keep their original ROM labels, whose text the
-- importer extracts and translations override in data.text.  The new
-- bands have no ROM label, so their English line travels as the RomText
-- fallback and a translation supplies the same key in data.text; either
-- way the player never sees a missing-label error.

local RomText = require("src.core.RomText")

local DexRating = {}

-- Total species in the dex and the owned count Oak calls complete.
DexRating.TOTAL = 251
DexRating.COMPLETE_OWNED = 250

-- English lines for the bands the ROM never had.  Keys match the band
-- labels a translation fills in data.text.
local NEW_BAND_TEXT = {
  _DexRatingText_Own150To159 =
    "You've passed 150\nspecies! Many more\fstill remain to be\nregistered!",
  _DexRatingText_Own160To169 =
    "Impressive! Your\nPOKéDEX is growing\flike never before!",
  _DexRatingText_Own170To179 =
    "Excellent! Fewer\nand fewer species\fremain to be\ndiscovered!",
  _DexRatingText_Own180To189 =
    "Magnificent! You're\nan expert on the\fnew species in\nKanto!",
  _DexRatingText_Own190To199 =
    "Almost 200 species!\nKeep it up, you're\fon the right track!",
  _DexRatingText_Own200To209 =
    "200 species! Amazing!\nMy dream is close\fto coming true!",
  _DexRatingText_Own210To219 =
    "Extraordinary! Few\ntrainers have come\fthis far!",
  _DexRatingText_Own220To229 =
    "Astounding! The\nPOKéDEX is almost\fcomplete!",
  _DexRatingText_Own230To239 =
    "Very few remain!\nDon't give up now!",
  _DexRatingText_Own240To249 =
    "Almost complete!\nOnly a few species\fto go!",
  _DexRatingText_Own250To251 =
    "Your 251-species\nPOKéDEX is complete!\fCongratulations!",
}

-- Reward bands (the aides' HM05 Flash at 10, ITEMFINDER at 30 and
-- EXP.ALL at 50, anticipated at 40): once the player already has the
-- reward, Oak must not send them to fetch it again, so those bands get
-- an "already got it" line keyed off the inventory or the got-flag.
local REWARD_BANDS = {
  _DexRatingText_Own10To19 = {
    items = { "HM_FLASH" },
    flags = { "EVENT_GOT_HM05", "EVENT_GOT_HM_FLASH" },
    gotKey = "_DexRatingText_Own10To19Got",
    gotText = "You're on the\nright track! You\falready have the\nFLASH HM!",
  },
  _DexRatingText_Own30To39 = {
    items = { "ITEMFINDER" },
    flags = { "EVENT_GOT_ITEMFINDER" },
    gotKey = "_DexRatingText_Own30To39Got",
    gotText = "Good, you're\ntrying hard! You\falready have the\nITEMFINDER!",
  },
  _DexRatingText_Own40To49 = {
    items = { "EXP_ALL" },
    flags = { "EVENT_GOT_EXP_ALL" },
    gotKey = "_DexRatingText_Own40To49Got",
    gotText = "Looking good!\nKeep catching and\fmore species will\ncome!",
  },
  _DexRatingText_Own50To59 = {
    items = { "EXP_ALL" },
    flags = { "EVENT_GOT_EXP_ALL" },
    gotKey = "_DexRatingText_Own50To59Got",
    gotText = "You finally got at\nleast 50 species!\fAnd EXP.ALL from\nmy AIDE!",
  },
}

local function rewardAlreadyGot(save, band)
  if not save then return false end
  local inventory = save.inventory or {}
  for _, item in ipairs(band.items) do
    if (inventory[item] or 0) > 0 then return true end
  end
  local flags = save.flags or {}
  for _, flag in ipairs(band.flags) do
    if flags[flag] then return true end
  end
  return false
end

-- The band label for an owned count: bands of ten, complete at the top.
function DexRating.key(owned)
  owned = math.max(0, math.floor(tonumber(owned) or 0))
  if owned >= DexRating.COMPLETE_OWNED then
    return "_DexRatingText_Own250To251"
  end
  local lo = math.floor(owned / 10) * 10
  return ("_DexRatingText_Own%dTo%d"):format(lo, lo + 9)
end

-- The rating line itself, in the active language.  The save, when the
-- caller has it, lets reward bands switch to their already-got line.
function DexRating.text(data, owned, save)
  local key = DexRating.key(owned)
  local band = REWARD_BANDS[key]
  if band and rewardAlreadyGot(save, band) then
    return RomText(data, band.gotKey, band.gotText)
  end
  return RomText(data, key, NEW_BAND_TEXT[key])
end

-- Rating jingles (audio/pokedex_rating_sfx.asm), stretched over the
-- 251-species scale: the original thresholds up to 120 stand, the
-- key-item jingle covers the long new-species stretch and the top jingle is
-- reserved for a complete dex.
local SFX = {
  { 10, "Denied" },
  { 40, "Pokedex_Rating" },
  { 60, "Get_Item1" },
  { 90, "Caught_Mon" },
  { 120, "Level_Up" },
  { DexRating.COMPLETE_OWNED, "Get_Key_Item" },
  { math.huge, "Get_Item2" },
}

function DexRating.sfx(owned)
  for _, row in ipairs(SFX) do
    if owned < row[1] then return row[2] end
  end
end

return DexRating
