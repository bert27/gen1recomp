-- Prof. Oak's Pokedex rating scale for the 251-species dex (Kanto + Johto).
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
    "You've passed 150\nspecies! Johto\fawaits with many\nmore!",
  _DexRatingText_Own160To169 =
    "Impressive! Your\nPOKéDEX is growing\flike never before!",
  _DexRatingText_Own170To179 =
    "Excellent! Fewer\nand fewer species\fremain to be\ndiscovered!",
  _DexRatingText_Own180To189 =
    "Magnificent! You're\nan expert on both\fKanto and Johto!",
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

-- The band label for an owned count: bands of ten, complete at the top.
function DexRating.key(owned)
  owned = math.max(0, math.floor(tonumber(owned) or 0))
  if owned >= DexRating.COMPLETE_OWNED then
    return "_DexRatingText_Own250To251"
  end
  local lo = math.floor(owned / 10) * 10
  return ("_DexRatingText_Own%dTo%d"):format(lo, lo + 9)
end

-- The rating line itself, in the active language.
function DexRating.text(data, owned)
  local key = DexRating.key(owned)
  return RomText(data, key, NEW_BAND_TEXT[key])
end

-- Rating jingles (audio/pokedex_rating_sfx.asm), stretched over the
-- 251-species scale: the original thresholds up to 120 stand, the
-- key-item jingle covers the long Johto stretch and the top jingle is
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
