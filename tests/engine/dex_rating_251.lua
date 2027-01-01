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

-- Reward bands: without the reward Oak sends the player to his aide
-- (the original ROM line, here via data.text); with it already in the
-- inventory or flagged as got, the already-got line wins instead.
local aide = { text = {
  _DexRatingText_Own30To39 = "fetch",
  _DexRatingText_Own30To39Got = "got",
} }
T.eq(DexRating.text(aide, 35, { inventory = {}, flags = {} }), "fetch",
  "no ITEMFINDER yet: Oak sends the player to the aide")
T.eq(DexRating.text(aide, 35, { inventory = { ITEMFINDER = 1 } }), "got",
  "ITEMFINDER in inventory: no second fetch")
T.eq(DexRating.text(aide, 35, { flags = { EVENT_GOT_ITEMFINDER = true } }),
  "got", "ITEMFINDER got-flag: no second fetch")
for owned, item in pairs({ [15] = "HM_FLASH", [45] = "EXP_ALL",
                           [55] = "EXP_ALL" }) do
  local line = DexRating.text(empty, owned,
    { inventory = { [item] = 1 }, flags = {} })
  T.check(type(line) == "string" and #line > 0,
    "already-got line resolves at " .. owned)
end
T.check(not DexRating.text(empty, 151):find("Johto"),
  "150 band does not promise Johto")
T.check(not DexRating.text(empty, 185):find("Johto"),
  "180 band does not promise Johto")

T.eq(DexRating.sfx(0), "Denied", "bottom jingle unchanged")
T.eq(DexRating.sfx(150), "Get_Key_Item",
  "150 no longer earns the top jingle")
T.eq(DexRating.sfx(249), "Get_Key_Item", "near-complete jingle")
T.eq(DexRating.sfx(250), "Get_Item2", "top jingle only when complete")

T.finish("dex_rating_251")
