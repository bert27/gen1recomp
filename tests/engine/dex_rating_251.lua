-- Oak's Pokedex rating on the 251-species scale: bands of ten past the
-- original 151 ceiling, complete only at 250-251, and an English line
-- for every new band so a missing ROM label never errors.

package.path = "./?.lua;./?/init.lua;" .. package.path

local T = require("tests.harness")
local DexRating = require("src.core.DexRating")

T.eq(DexRating.TOTAL, 251, "the dex registers 251 species")
T.eq(DexRating.key(0), "_DexRatingText_Own0To9", "first band")
T.eq(DexRating.key(149), "_DexRatingText_Own140To149", "last ROM band")
T.eq(DexRating.key(150), "_DexRatingText_Own150To159",
  "150 is no longer complete")
T.eq(DexRating.key(151), "_DexRatingText_Own150To159",
  "151 is no longer complete either")
T.eq(DexRating.key(200), "_DexRatingText_Own200To209", "200 band")
T.eq(DexRating.key(249), "_DexRatingText_Own240To249", "last open band")
T.eq(DexRating.key(250), "_DexRatingText_Own250To251",
  "complete at 250, all but the mythical")
T.eq(DexRating.key(251), "_DexRatingText_Own250To251", "complete at 251")

-- Every band from 150 up resolves without ROM data (English fallback),
-- and a translation in data.text wins over that fallback.
local empty = { text = {} }
for owned = 150, 251, 10 do
  local line = DexRating.text(empty, owned)
  T.check(type(line) == "string" and #line > 0,
    "band line resolves at " .. owned)
end
local translated = { text = {
  _DexRatingText_Own250To251 = "completa",
} }
T.eq(DexRating.text(translated, 251), "completa",
  "data.text translation wins over the English fallback")

T.eq(DexRating.sfx(0), "Denied", "bottom jingle unchanged")
T.eq(DexRating.sfx(150), "Get_Key_Item",
  "150 no longer earns the top jingle")
T.eq(DexRating.sfx(249), "Get_Key_Item", "near-complete jingle")
T.eq(DexRating.sfx(250), "Get_Item2", "top jingle only when complete")

T.finish("dex_rating_251")
