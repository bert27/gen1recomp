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
-- Every band keeps its label; a translation supplies the same key in
-- data.text and wins, while the English line for every band lives in
-- the table below so Oak speaks with one voice from 0 to 251 instead
-- of switching tone where the original scale ended.

local RomText = require("src.core.RomText")

local DexRating = {}

-- Total species in the dex and the owned count Oak calls complete.
DexRating.TOTAL = 251
DexRating.COMPLETE_OWNED = 250

-- English lines for every band.  Keys match the band labels a
-- translation fills in data.text.
local BAND_TEXT_EN = {
  _DexRatingText_Own0To9 =
    "You've only just\nstarted!\fThe tall grass is\nhiding treasures!",
  _DexRatingText_Own10To19 =
    "Good pace!\nMy AIDE has the\fFLASH HM waiting\nfor you!",
  _DexRatingText_Own20To29 =
    "Now we're talking!\nEvery new species\fis another page in\nmy notebook!",
  _DexRatingText_Own30To39 =
    "Good, you're\ntrying hard! My\fAIDE will give you\na VS SEEKER!",
  _DexRatingText_Own40To49 =
    "Smooth sailing!\nAt 50 species my\fAIDE will have\nsomething for you.",
  _DexRatingText_Own50To59 =
    "50 species!\nMy AIDE will give\fyou EXP.ALL!",
  _DexRatingText_Own60To69 =
    "60 species!\nMy lab coat is\fbursting with\npride!",
  _DexRatingText_Own70To79 =
    "70 species!\nNot even the sea\fPOKéMON can hide\nfrom you now!",
  _DexRatingText_Own80To89 =
    "80 species!\nWhat a fine\fcollector you're\nturning into!",
  _DexRatingText_Own90To99 =
    "90 species!\nThis is proper\fprofessional work\nalready!",
  _DexRatingText_Own100To109 =
    "100 species!\nThree figures!\fI'll celebrate\nwith a cup of tea!",
  _DexRatingText_Own110To119 =
    "110 species!\nEven evolutions\fcome out perfectly\nfor you!",
  _DexRatingText_Own120To129 =
    "120 species!\nTrade with friends\fand the list will\nkeep on growing!",
  _DexRatingText_Own130To139 =
    "130 species!\nImpressive!\fMy notebook needs\nmore pages!",
  _DexRatingText_Own140To149 =
    "140 species!\nThere's hardly\fanything left for\nme to teach you!",
  _DexRatingText_Own150To159 =
    "Over 150 species!\nAnd many more\fstill remain to be\nregistered!",
  _DexRatingText_Own160To169 =
    "160 species!\nYour POKéDEX grows\flike a Snorlax at\na buffet!",
  _DexRatingText_Own170To179 =
    "170 species!\nFewer and fewer\fgaps remain on\nthe list!",
  _DexRatingText_Own180To189 =
    "180 species!\nYou're an expert\fon the new species\nin Kanto!",
  _DexRatingText_Own190To199 =
    "Almost 200!\nKeep it up, my tea\fis going cold with\nexcitement!",
  _DexRatingText_Own200To209 =
    "200 species!\nMy dream is\fgetting closer and\ncloser!",
  _DexRatingText_Own210To219 =
    "210 species!\nFew trainers have\fever come\nthis far!",
  _DexRatingText_Own220To229 =
    "220 species!\nThe POKéDEX is\fstarting to smell\ncomplete!",
  _DexRatingText_Own230To239 =
    "230 species!\nVery few remain!\fDon't give up\nnow!",
  _DexRatingText_Own240To249 =
    "240 species!\nAlmost complete!\fOnly a few species\nto go!",
  _DexRatingText_Own250To251 =
    "251 species!\nYour POKéDEX is\fcomplete!\fCongratulations,\nchampion!",
}

-- Reward bands (the aides' HM05 Flash at 10, VS SEEKER at 30 (item id ITEMFINDER) and
-- EXP.ALL at 50, anticipated at 40): once the player already has the
-- reward, Oak must not send them to fetch it again, so those bands get
-- an "already got it" line keyed off the inventory or the got-flag.
local REWARD_BANDS = {
  _DexRatingText_Own10To19 = {
    items = { "HM_FLASH" },
    flags = { "EVENT_GOT_HM05", "EVENT_GOT_HM_FLASH" },
    gotKey = "_DexRatingText_Own10To19Got",
    gotText = "Good pace!\nThat FLASH HM will\flight up even the\ndarkest caves!",
  },
  _DexRatingText_Own30To39 = {
    items = { "ITEMFINDER" },
    flags = { "EVENT_GOT_ITEMFINDER" },
    gotKey = "_DexRatingText_Own30To39Got",
    gotText = "Very good! That\nVS SEEKER will be\fgreat for asking\nfor rematches!",
  },
  _DexRatingText_Own40To49 = {
    items = { "EXP_ALL" },
    flags = { "EVENT_GOT_EXP_ALL" },
    gotKey = "_DexRatingText_Own40To49Got",
    gotText = "Smooth sailing!\nAnd you already\fhave EXP.ALL in\nyour bag!",
  },
  _DexRatingText_Own50To59 = {
    items = { "EXP_ALL" },
    flags = { "EVENT_GOT_EXP_ALL" },
    gotKey = "_DexRatingText_Own50To59Got",
    gotText = "50 species!\nThat EXP.ALL will\fhelp your whole\nteam grow!",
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
  local got = band and rewardAlreadyGot(save, band)
  local label = got and band.gotKey or key
  local english = got and band.gotText or BAND_TEXT_EN[key]
  -- A translation override in data.text (Spanish, with its inverted
  -- marks) wins; the ROM's own English line gives way to the table
  -- above so every band speaks with the same voice.
  local translated = data and data.text and data.text[label]
  if translated and (translated:find("¡", 1, true)
      or translated:find("¿", 1, true)) then
    return RomText(data, label, english)
  end
  return RomText(nil, label, english)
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
