-- Oak's Pokedex rating on the 251-species scale: bands of ten past the
-- original 151 ceiling, complete only at 250-251, and one English
-- voice for every band from 0 to 251.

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

-- Every band from 0 to 251 resolves in English without ROM data, no
-- band promises Johto, and a Spanish translation in data.text (with
-- its inverted marks) wins over the English table.
local empty = { text = {} }
for owned = 0, 251, 10 do
  local line = DexRating.text(empty, owned)
  T.check(type(line) == "string" and #line > 0,
    "band line resolves at " .. owned)
  T.check(not line:find("Johto"), "no Johto promised at " .. owned)
end
local translated = { text = {
  _DexRatingText_Own250To251 = "¡completa!",
} }
T.eq(DexRating.text(translated, 251), "¡completa!",
  "Spanish data.text wins over the English table")
local romEnglish = { text = {
  _DexRatingText_Own0To9 = "old ROM line",
} }
T.check(DexRating.text(romEnglish, 5):find("tall grass"),
  "English table replaces the old ROM line")

-- Reward bands: without the reward Oak sends the player to his aide;
-- with it already in the inventory or flagged as got, the already-got
-- line wins instead, in English and in Spanish.
T.check(DexRating.text(empty, 35, { inventory = {}, flags = {} })
    :find("VS SEEKER"),
  "no VS SEEKER yet: Oak sends the player to the aide")
T.check(DexRating.text(empty, 35, { inventory = { ITEMFINDER = 1 } })
    :find("for rematches"),
  "VS SEEKER in inventory: rematch line, no second fetch")
T.check(DexRating.text(empty, 35,
    { flags = { EVENT_GOT_ITEMFINDER = true } }):find("for rematches"),
  "VS SEEKER got-flag: rematch line, no second fetch")
local aideEs = { text = {
  _DexRatingText_Own30To39Got = "¡Muy bien! ¡Ese BUSCAPELEA!",
} }
T.eq(DexRating.text(aideEs, 35, { inventory = { ITEMFINDER = 1 } }),
  "¡Muy bien! ¡Ese BUSCAPELEA!",
  "Spanish already-got line wins")
for owned, item in pairs({ [15] = "HM_FLASH", [45] = "EXP_ALL",
                           [55] = "EXP_ALL" }) do
  local line = DexRating.text(empty, owned,
    { inventory = { [item] = 1 }, flags = {} })
  T.check(type(line) == "string" and #line > 0,
    "already-got line resolves at " .. owned)
  local fetch = DexRating.text(empty, owned,
    { inventory = {}, flags = {} })
  T.check(type(fetch) == "string" and #fetch > 0 and fetch ~= line,
    "fetch line differs from already-got at " .. owned)
end

T.eq(DexRating.sfx(0), "Denied", "bottom jingle unchanged")
T.eq(DexRating.sfx(150), "Get_Key_Item",
  "150 no longer earns the top jingle")
T.eq(DexRating.sfx(249), "Get_Key_Item", "near-complete jingle")
T.eq(DexRating.sfx(250), "Get_Item2", "top jingle only when complete")

T.finish("dex_rating_251")
