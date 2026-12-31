-- Game Corner slot machine minigame.
--
-- Wheels are the real symbol sequences (data/events/slot_machine_wheels.asm
-- via field.slotWheels: 15 symbols per wheel plus 3 wraparound entries,
-- read exactly like SlotMachine_GetWheelTiles).  Wheel positions are kept
-- in pokered's half-symbol offsets (wSlotMachineWheelXOffset, 0..29): a
-- wheel may only stop when its offset is odd (a symbol is centred), and
-- every animation step advances the offset by one (SlotMachine_AnimWheel),
-- so slips scroll on screen tile-by-tile like the original.
--
-- Per-wheel stop rules (engine/slots/slot_machine.asm):
--  * wheel 1 (SlotMachine_StopWheel1Early): at each centred position it
--    spends one of 4 slip charges (wSlotMachineWheel1SlipCounter); it stops
--    unless the centred middle symbol is a cherry, which it slips past.  In
--    seven-and-bar mode the early-stop test is pokered's bug (`cp
--    HIGH(SLOTS7)` / `jr c`, never true), so it always slips all 4.
--  * wheel 2 (SlotMachine_StopWheel2Early): stops as soon as wheels 1 and 2
--    line up any potential match (SlotMachine_FindWheel1Wheel2Matches); in
--    seven-and-bar mode it instead stops when the matched (or, with no
--    match, bottom) wheel-2 symbol is a 7 or BAR.  Up to 4 slips.
--  * wheel 3 (SlotMachine_StopOrAnimWheel3): stops at the next centred
--    position; SlotMachine_CheckForMatches then rerolls it one symbol at a
--    time -- past any match the luck flags forbid (without consuming the
--    counter), or toward a match while wSlotMachineRerollCounter (4) lasts.
--
-- Paylines follow SlotMachine_CheckForMatches: bet 1 plays the middle
-- row, bet 2 adds top and bottom, bet 3 adds both diagonals, checked in
-- pokered's order.  Unlike pokered, EVERY active line pays and the lines
-- add up; 7-7-7 pays 300, BAR 100, CHERRY 8, anything else 15.  A cherry
-- pair on reels 1-2 of an active line (third reel anything but cherry)
-- pays 4 per line; a single cherry pays nothing.  The pair is a
-- consolation the hidden luck never forbids: wheel 3 cannot remove it, so
-- forbidding it could only hang the reroll or deny a visible pair.  When
-- the flags allow a win, a pair-only spin still spends the usual reroll
-- charges rolling wheel 3 toward a triple, exactly as the original
-- no-match spin did, and collects the pair if the charges run out.
--
-- Hidden luck (SlotMachine_SetFlags + game_corner_slots.asm): one machine
-- per Game Corner visit is "lucky" (seven-and-bar mode chance 5/256 vs
-- 2/256).  Each spin: 1/256 arms a 60-charge allow-matches counter,
-- r > chance arms seven-and-bar mode (sticky until a BAR win clears it, or
-- a 300 win does so half the time), r in 211..chance allows a match, the
-- rest can't win.
--
-- Presentation is a modern casino cabinet drawn in code (marquee bulbs,
-- credit/payout panels, big reels with per-reel stop lights, paytable and
-- a readable bottom box; true-color zone, no new assets).  The flow is
-- pokered's: bet prompt (cursor defaults to x3), win flash, payout drip
-- one coin per 8 frames (4 for a 7/BAR) with a jingle, then "One more
-- go?".  Left/right on the bet or one-more prompt toggles a combinations
-- help panel; holding A or START during the payout collects 5 coins per
-- frame instead of dripping.  Wheels, stops and hidden luck are Gen 1's,
-- unchanged.

local Font = require("src.render.Font")
local Sound = require("src.core.Sound")
local Strings = require("src.core.Strings")
local romText = require("src.core.RomText")

local SlotMachine = {}
SlotMachine.__index = SlotMachine
SlotMachine.isOpaque = true

-- Presentación moderna en color real: la zona trueColor deja pasar el
-- dibujo sin el remapeo de sombras SGB (los modos mono forzados siguen
-- mandando en el render).  El destello de premio lo hacen las bombillas
-- del marco, no la permutación de paleta del original.
function SlotMachine:sgbPalettes(game)
  local P = require("src.render.PaletteFX")
  return { P.trueColorZone(0, 0, 19, 17) }
end

local PAYOUT = { ["7"] = 300, BAR = 100, CHERRY = 8,
                 MOUSE = 15, FISH = 15, BIRD = 15 }
-- Pareja de cerezas en los rodillos 1-2 de una línea activa: la mitad del
-- trío de cerezas (8), para que la tercera cereza valga otro tanto.  Con
-- apuesta x3 una sola pareja ya devuelve 4 (ganancia neta de 1, no una
-- pérdida disfrazada) y tres líneas de pareja suman 12, por debajo de
-- cualquier trío de 15.  Una cereza suelta no paga: por línea contaría
-- varias veces la misma casilla (la central está en 3 líneas) y pagaría
-- en casi todas las tiradas.
local CHERRY_PAIR_PAYOUT = 4
-- Cobro rápido manteniendo A o START: monedas por fotograma.
local FAST_COLLECT_BATCH = 5
-- Válvula anti-cuelgue del reroll prohibido: tras una vuelta completa del
-- rodillo 3 (15 símbolos) sin posición aceptable se paga solo la parte
-- permitida.  Con las ruedas reales no debería alcanzarse nunca; existe
-- para que ninguna combinación de líneas pueda colgar la máquina.
local MAX_FORBIDDEN_ROLLS = 15
SlotMachine.PAYOUT = PAYOUT
SlotMachine.CHERRY_PAIR_PAYOUT = CHERRY_PAIR_PAYOUT
SlotMachine.FAST_COLLECT_BATCH = FAST_COLLECT_BATCH
-- Tabla de combinaciones para la ayuda (izquierda/derecha) y para el hook
-- de presentación del mod: una sola fuente, sin duplicar pagos.
SlotMachine.PAYTABLE = {
  { symbol = "7",      count = 3, payout = PAYOUT["7"] },
  { symbol = "BAR",    count = 3, payout = PAYOUT.BAR },
  { symbol = "MOUSE",  count = 3, payout = PAYOUT.MOUSE },
  { symbol = "FISH",   count = 3, payout = PAYOUT.FISH },
  { symbol = "BIRD",   count = 3, payout = PAYOUT.BIRD },
  { symbol = "CHERRY", count = 3, payout = PAYOUT.CHERRY },
  { symbol = "CHERRY", count = 2, payout = CHERRY_PAIR_PAYOUT },
}
function SlotMachine.helpLines()
  local rows = {}
  for i, row in ipairs(SlotMachine.PAYTABLE) do
    rows[i] = { symbol = row.symbol, count = row.count, payout = row.payout }
  end
  return rows
end
local SHORT = { ["7"] = " 7 ", BAR = "BAR", CHERRY = "CHR",
                MOUSE = "MSE", FISH = "FSH", BIRD = "BRD" }

-- MainSlotMachineLoop timing: one animation step every other frame
-- (DelayFrame in SlotMachine_HandleInputWhileWheelsSpin plus DelayFrames(1)
-- on SGB, which this port colorizes as).  The initial free spin is 20
-- steps at the same cadence (SlotMachine_SpinWheels .loop1).
local STEP_FRAMES = 2
local SPINUP_STEPS = 20

local function at(wheel, pos, off)
  return wheel[((pos + off - 1) % #wheel) + 1]
end

-- The three visible symbols at a centred position: wheel[pos] (bottom),
-- wheel[pos+1] (middle), wheel[pos+2] (top) -- SlotMachine_GetWheelTiles.
local function rows(wheel, pos)
  return at(wheel, pos, 0), at(wheel, pos, 1), at(wheel, pos, 2)
end

-- Paylines in pokered's check order (SlotMachine_CheckForMatches): a
-- 3-coin bet tries both diagonals first, then falls into the 2-coin
-- checks (top row, bottom row), then the 1-coin middle row.  Entries are
-- row offsets from the bottom.  The order only breaks ties for the
-- headline symbol/line; every active line pays.
local LINES = {
  { 0, 1, 2, bet = 3 }, -- wheel1 bottom / wheel2 middle / wheel3 top
  { 2, 1, 0, bet = 3 }, -- wheel1 top / wheel2 middle / wheel3 bottom
  { 2, 2, 2, bet = 2 }, -- top row
  { 0, 0, 0, bet = 2 }, -- bottom row
  { 1, 1, 1, bet = 1 }, -- middle row
}

-- Resume una lista de líneas premiadas en el objeto `win` que consumen
-- flash, sonido, mensaje y cobro: total sumado, líneas para resaltar y
-- símbolo titular (el de mayor pago; empate = orden de pokered).
local function summarize(entries)
  if #entries == 0 then return nil end
  local win = { payout = 0, lines = entries, triples = 0, cherryPairs = 0,
                hasSeven = false, hasBar = false }
  for _, entry in ipairs(entries) do
    win.payout = win.payout + entry.payout
    if entry.kind == "triple" then
      win.triples = win.triples + 1
      if entry.symbol == "7" then win.hasSeven = true end
      if entry.symbol == "BAR" then win.hasBar = true end
    else
      win.cherryPairs = win.cherryPairs + 1
    end
    if not win.best or entry.payout > win.best.payout then
      win.best = entry
    end
  end
  win.symbol = win.best.symbol
  win.line = win.best.line -- compatibilidad: línea titular
  return win
end

-- stops = {pos1, pos2, pos3} (1-based bottom-row positions); returns the
-- summed win over every active line, or nil.  Each entry is
-- { kind = "triple"|"cherryPair", symbol, payout, line = {r1,r2,r3},
--   cells = 3|2 } where cells says how many reels to highlight (a pair
-- only lights reels 1-2).  A cherry triple pays its 8 once, never 8+4.
function SlotMachine.evaluate(wheels, stops, bet)
  local entries = {}
  for _, line in ipairs(LINES) do
    if bet >= line.bet then
      local a = at(wheels[1], stops[1], line[1])
      local b = at(wheels[2], stops[2], line[2])
      local c = at(wheels[3], stops[3], line[3])
      if a == b and b == c then
        entries[#entries + 1] = { kind = "triple", symbol = a,
          payout = PAYOUT[a] or 15, cells = 3,
          line = { line[1], line[2], line[3] } }
      elseif a == "CHERRY" and b == "CHERRY" then
        entries[#entries + 1] = { kind = "cherryPair", symbol = "CHERRY",
          payout = CHERRY_PAIR_PAYOUT, cells = 2,
          line = { line[1], line[2], line[3] } }
      end
    end
  end
  return summarize(entries)
end

-- SlotMachine_StopWheel1Early: true = stop at this centred position.
-- Normally wheel 1 stops unless the centred middle symbol is a cherry.
-- In seven-and-bar mode pokered compares each visible tile with
-- `cp HIGH(SLOTS7)` / `jr c` -- never true, so it never stops early
-- (the wheel always slips through all four charges).
function SlotMachine.stopWheel1Early(wheels, pos1, sevenBar)
  if sevenBar then return false end
  local _, middle = rows(wheels[1], pos1)
  return middle ~= "CHERRY"
end

-- SlotMachine_FindWheel1Wheel2Matches: can wheels 1 and 2, as placed,
-- still line up a payline given a good wheel 3?  Pairs are checked in
-- pokered's order: bottom/bottom, bottom/middle, middle/middle,
-- top/middle, top/top (wheel 1 row first).  Returns matched plus the
-- wheel-2 tile DE points at afterwards (the matched tile, or wheel 2's
-- bottom tile when nothing matched).
function SlotMachine.findWheel1Wheel2Matches(wheels, pos1, pos2)
  local b1, m1, t1 = rows(wheels[1], pos1)
  local b2, m2, t2 = rows(wheels[2], pos2)
  if b2 == b1 then return true, b2 end
  if m2 == b1 then return true, m2 end
  if m2 == m1 then return true, m2 end
  if m2 == t1 then return true, m2 end
  if t2 == t1 then return true, t2 end
  return false, b2
end

-- SlotMachine_StopWheel2Early: true = stop at this centred position.
-- Normally wheel 2 stops as soon as any wheel-1/2 match is lined up; in
-- seven-and-bar mode it stops when the matched (or bottom, when nothing
-- matched) wheel-2 symbol is a 7 or BAR.
function SlotMachine.stopWheel2Early(wheels, pos1, pos2, sevenBar)
  local matched, tile = SlotMachine.findWheel1Wheel2Matches(wheels, pos1, pos2)
  if sevenBar then
    return tile == "7" or tile == "BAR"
  end
  return matched
end

-- One SlotMachine_CheckForMatches decision at the current stops:
--  "accept"  -- pay out `win` (the summed total over all active lines)
--  "roll"    -- a triple the flags forbid is on screen: roll wheel 3 down
--             one symbol and try again (does NOT consume the reroll
--             counter), even if other lines already pay, so a forbidden
--             triple is never left visible and unpaid
--  "upgrade" -- only cherry pair(s) pay and the flags allow a win: the
--             caller consumes wSlotMachineRerollCounter to keep rolling
--             wheel 3 toward a triple, collecting the pair(s) if the
--             charges run out (the pair cannot be lost by rolling)
--  "nomatch" -- nothing lined up (the caller consumes the reroll counter
--             to keep rolling toward a match when the flags allow a win)
-- `win` also carries allowedPayout/forbiddenPayout and the allowed line
-- entries, so the anti-hang valve can pay only the allowed part.  Cherry
-- pairs are always allowed; other triples need canWin or sevenBar; a
-- 7/BAR triple needs sevenBar, exactly as Gen 1's flags dictate.
function SlotMachine.checkForMatch(wheels, stops, bet, canWin, sevenBar)
  local win = SlotMachine.evaluate(wheels, stops, bet)
  if not win then return "nomatch" end
  local allowed, forbiddenPayout = {}, 0
  for _, entry in ipairs(win.lines) do
    local ok
    if entry.kind == "cherryPair" then
      ok = true
    elseif entry.symbol == "7" or entry.symbol == "BAR" then
      ok = sevenBar and true or false
    else
      ok = (canWin or sevenBar) and true or false
    end
    entry.allowed = ok
    if ok then
      allowed[#allowed + 1] = entry
    else
      forbiddenPayout = forbiddenPayout + entry.payout
    end
  end
  win.allowedLines = allowed
  win.allowedPayout = win.payout - forbiddenPayout
  win.forbiddenPayout = forbiddenPayout
  if forbiddenPayout > 0 then return "roll", win end
  if win.triples == 0 and (canWin or sevenBar) then
    return "upgrade", win
  end
  return "accept", win
end

function SlotMachine.new(game, lucky)
  local self = setmetatable({}, SlotMachine)
  self.game = game
  self.wheels = game.data.field.slotWheels
  -- bet | spinup | spin | reroll | flash | message | payout | onemore
  -- PromptUserToPlaySlots: engine/slots/slot_machine.asm:9-23
  self.stage = "bet"
  self.yesno = 1        -- YES/NO cursor (1 = YES); wCurrentMenuItem
  -- CoinMultiplierSlotMachineText lists ×3/×2/×1 with the cursor defaulting to
  -- the top (wCurrentMenuItem 0), i.e. bet = 3 - menuItem.
  self.betIndex = 0
  self.bet = 3
  self.payoutDisplay = 0 -- wPayoutCoins (shown in the top payout box)
  self.flash = false
  self.helpOpen = false -- panel de combinaciones (izquierda/derecha)
  self.winLines = nil   -- líneas premiadas de la última tirada
  self.forbiddenRolls = 0 -- rerolls seguidos por trío prohibido
  -- wSlotMachineWheelXOffset: 29 matches pokered after LoadSlotMachineTiles
  -- draws offset $1c (wheel[15] centred on the bottom row).
  self.offset = { 29, 29, 29 }
  self.stopping = 0    -- wStoppingWhichSlotMachineWheel
  self.slip = { 4, 4 } -- wSlotMachineWheel{1,2}SlipCounter
  self.reroll = 4      -- wSlotMachineRerollCounter
  self.frame = 0
  self.message = nil
  -- the per-visit lucky machine gets better seven-and-bar odds
  -- (wSlotMachineSevenAndBarModeChance 250 vs 253)
  self.sevenBarChance = lucky and 250 or 253
  self.allowMatchesCounter = 0 -- wSlotMachineAllowMatchesCounter
  -- wSlotMachineFlags bits (BIT_SLOTS_CAN_WIN / _WITH_7_OR_BAR)
  self.canWin, self.sevenBar = false, false
  return self
end

local function coins(self) return self.game.save.coins or 0 end

-- SlotMachine_SetFlags, rolled as each spin starts.  Seven-and-bar mode,
-- once armed, is sticky (the asm returns early while the bit is set).
function SlotMachine:setFlags()
  if self.sevenBar then return end
  if self.allowMatchesCounter > 0 then
    self.canWin = true
    return
  end
  local r = love.math.random(0, 255)
  if r == 0 then
    -- 1/256: arm 60 guaranteed-winnable spins.  This spin's flags are
    -- left untouched (the asm returns before writing them).
    self.allowMatchesCounter = 60
    return
  end
  if r > self.sevenBarChance then
    self.sevenBar = true
    return
  end
  if r > 210 then
    self.canWin = true
    return
  end
  self.canWin = false
end

-- SlotMachine_AnimWheel: one half-symbol step; the offset wraps at 30.
function SlotMachine:animWheel(w)
  self.offset[w] = (self.offset[w] + 1) % 30
end

local function posOf(offset) return (offset + 1) / 2 end

function SlotMachine:stops()
  return { posOf(self.offset[1]), posOf(self.offset[2]), posOf(self.offset[3]) }
end

-- SlotMachine_StopOrAnimWheel1/2: a stopping wheel may halt only at odd
-- offsets; each centred position spends one slip charge on the wheel's
-- early-stop check, freezing the wheel when the check passes or (at the
-- next centred position) when the charges run out.
function SlotMachine:stopOrAnimWheel(w)
  if self.stopping < w then
    self:animWheel(w)
    return
  end
  local o = self.offset[w]
  if o % 2 == 0 then
    self:animWheel(w)
    return
  end
  if self.slip[w] == 0 then return end -- stopped
  self.slip[w] = self.slip[w] - 1
  local stop
  if w == 1 then
    stop = SlotMachine.stopWheel1Early(self.wheels, posOf(o), self.sevenBar)
  else
    stop = SlotMachine.stopWheel2Early(self.wheels, posOf(self.offset[1]),
                                       posOf(o), self.sevenBar)
  end
  if stop then
    self.slip[w] = 0
    return
  end
  self:animWheel(w)
end

-- SlotMachine_StopOrAnimWheel3: no slip charges; stops at the next
-- centred position.  Returns true when the spin is over.
function SlotMachine:stopOrAnimWheel3()
  if self.stopping < 3 then
    self:animWheel(3)
    return false
  end
  if self.offset[3] % 2 == 1 then return true end
  self:animWheel(3)
  return false
end

-- SlotMachine_CheckForMatches at the current stops; either resolves the
-- spin or starts a one-symbol wheel-3 roll (stage "reroll").
function SlotMachine:checkForMatches()
  local action, win = SlotMachine.checkForMatch(self.wheels, self:stops(),
                                                self.bet, self.canWin,
                                                self.sevenBar)
  if action == "accept" then
    self.forbiddenRolls = 0
    self:resolveWin(win)
    return
  end
  if action == "roll" then
    -- Trío prohibido en pantalla: rodar sin gastar cargas, como Gen 1.
    self.forbiddenRolls = (self.forbiddenRolls or 0) + 1
    if self.forbiddenRolls > MAX_FORBIDDEN_ROLLS then
      -- Vuelta completa sin posición aceptable: pagar solo lo permitido
      -- (parejas y tríos permitidos) antes que colgar la máquina.
      self.forbiddenRolls = 0
      local allowedWin = summarize(win.allowedLines or {})
      if allowedWin then self:resolveWin(allowedWin)
      else self:resolveLose() end
      return
    end
  elseif action == "upgrade" then
    -- Solo parejas y la suerte permite ganar: gastar cargas buscando el
    -- trío como hacía el no-match original; al agotarse se cobra la pareja.
    self.forbiddenRolls = 0
    self.reroll = self.reroll - 1
    if self.reroll == 0 then
      self:resolveWin(win)
      return
    end
  elseif action == "nomatch" then
    self.forbiddenRolls = 0
    if not (self.canWin or self.sevenBar) then
      self:resolveLose()
      return
    end
    self.reroll = self.reroll - 1
    if self.reroll == 0 then
      self:resolveLose()
      return
    end
  end
  -- .rollWheel3DownByOneSymbol: two half-steps, one per frame
  self.stage = "reroll"
  self.rerollSteps = 2
end

function SlotMachine:resolveWin(win)
  -- Compatibilidad con wins antiguos {symbol, payout, line} sin líneas.
  if not win.lines then
    win = summarize({ { kind = "triple", symbol = win.symbol,
                        payout = win.payout, cells = 3, line = win.line } })
  end
  local sym, pay = win.symbol, win.payout
  -- SlotReward{300,100,8,15}Func side effects run first (before the flash),
  -- and set b = the number of screen flashes.  Sound/flash follow the
  -- headline (best) line; the luck side effects follow mere presence, so
  -- a BAR line summed with a 7 line still clears the flags for good, and
  -- a small multi-line win burns ONE allow-matches charge, not one per
  -- line, keeping the hidden luck exactly Gen 1's.
  local flashes
  if sym == "7" then
    Sound.play(self.game.data, "Get_Item2")
    flashes = 20 -- b = $14
  elseif sym == "BAR" then
    Sound.play(self.game.data, "Get_Key_Item")
    flashes = 8 -- b = $8
  else
    flashes = (sym == "CHERRY") and 2 or 4 -- b = $2 (cherry) / $4 (15)
  end
  if win.hasSeven then
    -- SlotReward300Func: "Yeah!", the jackpot always ends an
    -- allow-matches streak, and half the time resets the luck flags
    if love.math.random(0, 255) >= 128 then
      self.canWin, self.sevenBar = false, false
    end
    self.allowMatchesCounter = 0
  end
  if win.hasBar then
    -- SlotReward100Func always clears the luck flags
    self.canWin, self.sevenBar = false, false
  end
  if not (win.hasSeven or win.hasBar) then
    -- SlotReward8Func/SlotReward15Func burn one allow-matches charge
    if self.allowMatchesCounter > 0 then
      self.allowMatchesCounter = self.allowMatchesCounter - 1
    end
  end
  self.win = win
  self.winLine = win.line
  self.winLines = win.lines
  self.payoutRemaining = pay
  self.payoutDisplay = pay
  -- SlotReward300Func prints "Yeah!" (text_pause) before the flash; the port
  -- shows it in the box while the screen flashes.  LinedUpText follows.
  self.yeah = win.hasSeven and true or false
  -- engine/slots/slot_machine.asm:479-489
  self.winSymbol = sym
  self.message = require("src.render.TextBox").strip(
    romText(self.game.data, "_LinedUpText", nil, pay))
  -- .flashScreenLoop: flip rBGP, wait 5 frames, b times.  The coins are not
  -- credited until the player dismisses the "lined up" text (see startPayout).
  self.stage = "flash"
  self.flashLeft = flashes
  self.flashTimer = 0
  self.flash = false
end

function SlotMachine:resolveLose()
  -- NotThisTimeText, then MainSlotMachineLoop asks "One more go?"
  self.winSymbol = nil
  self.winLine = nil
  self.winLines = nil
  -- engine/slots/slot_machine.asm:411
  self.message = require("src.render.TextBox").strip(
    romText(self.game.data, "_NotThisTimeText", nil))
  self.stage = "message"
  self.afterMessage = "onemore"
end

-- MainSlotMachineLoop restart: reset the ×3/×2/×1 menu (wCurrentMenuItem 0
-- defaults the cursor to ×3) and clear the payout box.
function SlotMachine:enterBet()
  self.stage = "bet"
  self.betIndex = 0
  self.bet = 3
  self.message = nil
  self.winSymbol = nil
  self.winLine = nil
  self.winLines = nil
  self.betPrompt = nil
  self.payoutDisplay = 0
end

-- OneMoreGoSlotMachineText + its YES/NO menu.
function SlotMachine:enterOneMore()
  self.stage = "onemore"
  self.yesno = 1
  self.message = nil
  self.payoutDisplay = 0
end

-- After a spin resolves: running out of coins ends the session (a 60-frame
-- delay then CloseTextDisplay), otherwise ask "One more go?".
function SlotMachine:afterSpin()
  if coins(self) == 0 then
    self.winSymbol = nil
    self.winLines = nil
    -- engine/slots/slot_machine.asm:130
    self.message = require("src.render.TextBox").strip(
      romText(self.game.data, "_OutOfCoinsSlotMachineText", nil))
    self.stage = "message"
    self.afterMessage = nil
    self.exitTimer = 60
  else
    self:enterOneMore()
  end
end

-- SlotMachine_PayCoinsToPlayer: credit one coin every 8 frames (4 for a
-- 7/BAR), a jingle per coin, and flip the object palette every 5 coins.
-- Monedas por fotograma de cobro: 1 en el goteo normal, un lote fijo
-- manteniendo A o START.  Función pura para poder testearla.
function SlotMachine.collectBatch(held)
  return held and FAST_COLLECT_BATCH or 1
end

function SlotMachine:startPayout()
  self.stage = "payout"
  local win = self.win
  local big = win and (win.hasSeven or win.hasBar
                       or win.symbol == "7" or win.symbol == "BAR")
  self.dripFrames = big and 4 or 8
  self.dripTimer = 0
  self.dripFlash = 5 -- wAnimCounter
  self.flash = false
end

-- the "One more go?" YES/NO prompt.
function SlotMachine:updateYesNo(onYes)
  local input = self.game.input
  if input:wasPressed("up") or input:wasPressed("down") then
    self.yesno = self.yesno == 1 and 2 or 1
  elseif input:wasPressed("a") then
    Sound.play(self.game.data, "Press_AB")
    if self.yesno == 1 then onYes() else self.game.stack:pop() end
  elseif input:wasPressed("b") then
    Sound.play(self.game.data, "Press_AB")
    self.game.stack:pop()
  end
end

function SlotMachine:update(dt)
  self.uiTick = (self.uiTick or 0) + 1
  local input = self.game.input
  local save = self.game.save

  -- Ayuda de combinaciones: izquierda/derecha la abre en la apuesta o en
  -- el "¿otra vez?"; abierta, cualquier botón de cierre la cierra y se
  -- traga la pulsación (no apuesta, no sale, no confirma).
  if self.helpOpen then
    if input:wasPressed("left") or input:wasPressed("right")
       or input:wasPressed("a") or input:wasPressed("b")
       or input:wasPressed("start") then
      self.helpOpen = false
      Sound.play(self.game.data, "Press_AB")
    end
    return
  end
  if (self.stage == "bet" or self.stage == "onemore")
     and (input:wasPressed("left") or input:wasPressed("right")) then
    self.helpOpen = true
    Sound.play(self.game.data, "Press_AB")
    return
  end

  if self.stage == "message" then
    if self.exitTimer then
      -- OutOfCoinsSlotMachineText: DelayFrames 60, then leave
      self.exitTimer = self.exitTimer - 1
      if self.exitTimer <= 0 then self.game.stack:pop() end
      return
    end
    if self.arrowTimer then self.arrowTimer = self.arrowTimer + 1 end
    if input:wasPressed("a") or input:wasPressed("b") then
      Sound.play(self.game.data, "Press_AB")
      local after = self.afterMessage
      self.afterMessage = nil
      if after == "payout" then
        self:startPayout()          -- WaitForTextScrollButtonPress -> pay
      elseif after == "onemore" then
        self:afterSpin()
      else
        -- engine/slots/slot_machine.asm:106-108
        local prompt = self.message
        self:enterBet()             -- NotEnoughCoinsSlotMachineText -> menu
        self.betPrompt = prompt
      end
    end
    return
  end

  if self.stage == "onemore" then
    self:updateYesNo(function() self:enterBet() end)
    return
  end

  if self.stage == "flash" then
    -- .flashScreenLoop: toggle the palette every 5 frames, b times
    self.flashTimer = self.flashTimer + 1
    if self.flashTimer >= 5 then
      self.flashTimer = 0
      self.flash = self.flash and false or "all"
      self.flashLeft = self.flashLeft - 1
      if self.flashLeft <= 0 then
        self.flash = false
        self.stage = "message"
        self.afterMessage = "payout"
        self.arrowTimer = 0 -- engine/slots/slot_machine.asm:631-632
      end
    end
    return
  end

  if self.stage == "payout" then
    if (self.payoutRemaining or 0) <= 0 then
      self.flash = false
      self.payoutDisplay = 0
      self:afterSpin()
      return
    end
    -- Cobro rápido: manteniendo A o START se cobra un lote por
    -- fotograma, sin esperar al goteo.  El tope de 9999 se aplica igual
    -- que moneda a moneda (lo que sobra del tope se pierde, como antes).
    local held = input.isDown
      and (input:isDown("a") or input:isDown("start"))
    if held then
      local batch = math.min(SlotMachine.collectBatch(true),
                             self.payoutRemaining)
      save.coins = math.min(9999, coins(self) + batch)
      self.payoutRemaining = self.payoutRemaining - batch
      self.payoutDisplay = self.payoutRemaining
      Sound.play(self.game.data, "Slots_Reward")
      self.dripFlash = self.dripFlash - batch
      while self.dripFlash <= 0 do
        self.dripFlash = self.dripFlash + 5
        self.flash = self.flash and false or "reels"
      end
      return
    end
    self.dripTimer = self.dripTimer + 1
    if self.dripTimer >= self.dripFrames then
      self.dripTimer = 0
      save.coins = math.min(9999, coins(self) + 1)
      self.payoutRemaining = self.payoutRemaining - 1
      self.payoutDisplay = self.payoutRemaining
      Sound.play(self.game.data, "Slots_Reward")
      self.dripFlash = self.dripFlash - 1
      if self.dripFlash <= 0 then
        self.dripFlash = 5
        self.flash = self.flash and false or "reels" -- rOBP0 xor $40 flicker
      end
    end
    return
  end

  if self.stage == "bet" then
    if input:wasPressed("b") then
      self.game.stack:pop()
      return
    end
    -- vertical ×3/×2/×1 menu: UP toward ×3 (betIndex 0), DOWN toward ×1
    if input:wasPressed("up") then self.betIndex = math.max(0, self.betIndex - 1) end
    if input:wasPressed("down") then self.betIndex = math.min(2, self.betIndex + 1) end
    self.bet = 3 - self.betIndex
    if input:wasPressed("a") then
      if coins(self) < self.bet then
        -- engine/slots/slot_machine.asm:106
        self.message = require("src.render.TextBox").strip(
          romText(self.game.data, "_NotEnoughCoinsSlotMachineText", nil))
        self.afterMessage = "bet"
        self.stage = "message"
        return
      end
      save.coins = coins(self) - self.bet
      self:setFlags()
      self.stopping = 0
      self.slip = { 4, 4 }
      self.reroll = 4
      self.forbiddenRolls = 0
      self.winLines = nil
      self.frame = 0
      self.spinupSteps = SPINUP_STEPS
      self.stage = "spinup"
      Sound.play(self.game.data, "Slots_New_Spin")
    end
    return
  end

  if self.stage == "spinup" then
    -- SlotMachine_SpinWheels .loop1: 20 free steps before input is read
    self.frame = self.frame + 1
    if self.frame % STEP_FRAMES == 0 then
      for w = 1, 3 do self:animWheel(w) end
      self.spinupSteps = self.spinupSteps - 1
      if self.spinupSteps == 0 then self.stage = "spin" end
    end
    return
  end

  if self.stage == "spin" then
    -- SlotMachine_HandleInputWhileWheelsSpin: A stops the next wheel,
    -- but is ignored while the previous wheel is still slipping
    if input:wasPressed("a") then
      local held = (self.stopping == 1 and self.slip[1] > 0)
                or (self.stopping == 2 and self.slip[2] > 0)
      if not held then
        self.stopping = self.stopping + 1
        Sound.play(self.game.data, "Slots_Stop_Wheel")
      end
    end
    self.frame = self.frame + 1
    if self.frame % STEP_FRAMES == 0 then
      self:stopOrAnimWheel(1)
      self:stopOrAnimWheel(2)
      if self:stopOrAnimWheel3() then
        self:checkForMatches()
      end
    end
    return
  end

  if self.stage == "reroll" then
    self:animWheel(3)
    self.rerollSteps = self.rerollSteps - 1
    if self.rerollSteps == 0 then
      self:checkForMatches()
    end
    return
  end
end

-- ===== Presentación moderna (160x144) =====
-- Mueble de casino dibujado por código, sin assets nuevos: marquesina con
-- bombillas animadas, paneles de crédito/premio, tres rodillos grandes con
-- luz de parada por rodillo, tabla de premios y caja inferior legible.
-- La lógica (ruedas, paradas, pagos, suerte oculta) no cambia.
local REEL_X = { 23, 63, 103 }   -- ventana de cada rodillo (ancho 34)
local REEL_W = 34
local WIN_TOP, WIN_BOT = 38, 98  -- ventana vertical (3 filas de 20)
local ROW_H = 20
local SYM_SCALE = 1.25           -- símbolo ROM de 16px -> 20px

local C = {
  bgTop = { 0.10, 0.05, 0.28 }, bgBot = { 0.32, 0.08, 0.42 },
  gold = { 1.00, 0.78, 0.25 }, goldDark = { 0.72, 0.48, 0.10 },
  panel = { 0.08, 0.06, 0.20 }, panelEdge = { 0.45, 0.30, 0.85 },
  reelBg = { 0.97, 0.96, 0.92 }, reelShade = { 0.82, 0.80, 0.74 },
  white = { 1, 1, 1 }, ink = { 0.10, 0.08, 0.22 },
  pink = { 1.00, 0.35, 0.65 }, cyan = { 0.30, 0.85, 1.00 },
  green = { 0.35, 0.95, 0.45 }, red = { 0.95, 0.25, 0.30 },
}

local function set(c, a) love.graphics.setColor(c[1], c[2], c[3], a or 1) end

-- Texto moderno con la fuente TTF de LÖVE: el glifo ROM es negro y el
-- tinte no lo aclara, así que títulos/paneles van en TTF coloreable y el
-- mensaje inferior conserva la fuente del juego sobre fondo crema.
local fonts = {}
local function text(str, x, y, size, color, align)
  if not fonts[size] then fonts[size] = love.graphics.newFont(size) end
  local f = fonts[size]
  local prev = love.graphics.getFont()
  love.graphics.setFont(f)
  set(color)
  if align == "center" then x = x - f:getWidth(str) / 2
  elseif align == "right" then x = x - f:getWidth(str) end
  love.graphics.print(str, x, y)
  if prev then love.graphics.setFont(prev) end
end

local function roundRect(x, y, w, h, r, mode)
  love.graphics.rectangle(mode or "fill", x, y, w, h, r, r)
end

-- Lazily load the symbol sheet (symbols.png, OAM wheel tiles).
function SlotMachine:loadArt()
  local art = self.game.data.field.slotSymbols
  if not art then return nil end
  if not self.symbolImg and not self.symbolImgFailed then
    local ok, img = pcall(love.graphics.newImage, art.sheet)
    if ok then self.symbolImg = img else self.symbolImgFailed = true end
  end
  return art
end

local function wheelStopped(self, w)
  if self.stage == "bet" or self.stage == "onemore"
     or self.stage == "message" or self.stage == "flash"
     or self.stage == "payout" then return true end
  if w == 3 then return self.stopping >= 3 and self.offset[3] % 2 == 1 end
  return self.stopping >= w and (self.slip[w] or 0) == 0
end

-- Los tres rodillos: tira que se desplaza en medios símbolos como el
-- original, símbolos grandes, sombra superior/inferior para dar cilindro
-- y resaltado dorado de la línea ganadora.
function SlotMachine:drawReels(art)
  local spinning = self.stage == "spinup" or self.stage == "spin"
                   or self.stage == "reroll"
  for w = 1, 3 do
    local x = REEL_X[w]
    -- marco y fondo del rodillo
    set(C.goldDark) roundRect(x - 2, WIN_TOP - 2, REEL_W + 4, WIN_BOT - WIN_TOP + 4, 4)
    set(C.reelBg) roundRect(x, WIN_TOP, REEL_W, WIN_BOT - WIN_TOP, 3)
    local wheel = self.wheels[w]
    local period = math.max(#wheel - 3, 1)
    local d = (self.offset[w] - 1) % 30
    local k = math.floor(d / 2)
    local cx = x + REEL_W / 2
    love.graphics.setScissor(x, WIN_TOP, REEL_W, WIN_BOT - WIN_TOP)
    for j = k - 1, k + 3 do
      -- fila j: centro en WIN_BOT-10 -20*j +10*d (medio símbolo = 10px)
      local cy = (WIN_BOT - ROW_H / 2) - ROW_H * j + (ROW_H / 2) * d
      local sym = wheel[(j % period) + 1]
      local rect = self.symbolImg and art and art.symbols[sym]
      if rect then
        local tint = sym == "7" and { 1, 0.30, 0.30 }
          or sym == "BAR" and { 0.35, 0.55, 1 }
          or sym == "CHERRY" and { 1, 0.45, 0.60 } or C.white
        set(tint, spinning and not wheelStopped(self, w) and 0.88 or 1)
        self.reelQuad = self.reelQuad or love.graphics.newQuad(0, 0, 16, 16,
          self.symbolImg:getDimensions())
        self.reelQuad:setViewport(rect.x, rect.y, rect.w, rect.h,
          self.symbolImg:getDimensions())
        love.graphics.draw(self.symbolImg, self.reelQuad,
          cx - 8 * SYM_SCALE, cy - 8 * SYM_SCALE, 0, SYM_SCALE, SYM_SCALE)
      else
        set(C.ink)
        local label = SHORT[sym] or sym
        Font.draw(label, cx - Font.width(label) / 2, cy - 4)
      end
    end
    -- sombra de cilindro arriba/abajo
    set(C.ink, 0.18)
    love.graphics.rectangle("fill", x, WIN_TOP, REEL_W, 7)
    love.graphics.rectangle("fill", x, WIN_BOT - 7, REEL_W, 7)
    love.graphics.setScissor()
    -- separadores de fila y línea central
    set(C.reelShade)
    love.graphics.rectangle("fill", x, WIN_TOP + ROW_H, REEL_W, 1)
    love.graphics.rectangle("fill", x, WIN_TOP + 2 * ROW_H, REEL_W, 1)
    -- luz de parada sobre el rodillo
    local stopped = wheelStopped(self, w)
    set(stopped and C.green or C.red)
    love.graphics.circle("fill", cx, WIN_TOP - 6, 3)
    set(C.white, 0.85)
    love.graphics.circle("fill", cx - 1, WIN_TOP - 7, 1)
  end
  -- líneas ganadoras: trazo dorado pulsante por cada línea premiada; la
  -- pareja de cerezas solo une los rodillos 1-2 (cells = 2)
  if (self.winLines or self.winLine) and (self.stage == "flash"
      or self.stage == "message" or self.stage == "payout") then
    local pulse = 0.65 + 0.35 * math.sin((self.uiTick or 0) * 0.35)
    local entries = self.winLines
      or { { line = self.winLine, cells = 3 } }
    set(C.gold, pulse)
    love.graphics.setLineWidth(3)
    for _, entry in ipairs(entries) do
      local pts = {}
      for w = 1, (entry.cells or 3) do
        local row = entry.line[w] -- 0 abajo, 1 centro, 2 arriba
        pts[#pts + 1] = REEL_X[w] + REEL_W / 2
        pts[#pts + 1] = WIN_BOT - ROW_H / 2 - row * ROW_H
      end
      love.graphics.line(pts)
      for w = 1, (entry.cells or 3) do
        love.graphics.circle("line", pts[w * 2 - 1], pts[w * 2], 12)
      end
    end
    love.graphics.setLineWidth(1)
  end
  set(C.white)
end

local function romLines(game, label)
  local lines = {}
  local text = require("src.render.TextBox").strip(romText(game.data, label, nil))
  for line in (text .. "\n"):gmatch("(.-)\n") do
    if line ~= "" then lines[#lines + 1] = line end
  end
  return lines
end

-- Caja inferior moderna: mensaje a la izquierda y, según la fase, fichas
-- de apuesta x1/x2/x3 o SÍ/NO a la derecha con la opción encendida.
function SlotMachine:drawBottom()
  local lines
  if self.stage == "bet" and self.betPrompt then
    lines = {}
    for line in (self.betPrompt .. "\n"):gmatch("(.-)\n") do
      if line ~= "" then lines[#lines + 1] = line end
    end
  elseif self.stage == "bet" then
    lines = romLines(self.game, "_BetHowManySlotMachineText")
  elseif self.stage == "onemore" then
    lines = romLines(self.game, "_OneMoreGoSlotMachineText")
  elseif self.stage == "flash" then
    lines = romLines(self.game, self.yeah and "_YeahText" or "_StartSlotMachineText")
  elseif self.stage == "spinup" or self.stage == "spin"
         or self.stage == "reroll" then
    lines = romLines(self.game, "_StartSlotMachineText")
  elseif self.message then
    lines = {}
    for line in (self.message .. "\n"):gmatch("(.-)\n") do
      if line ~= "" then lines[#lines + 1] = line end
    end
  end
  if not lines then return end
  set(C.reelBg) roundRect(4, 109, 152, 33, 5)
  set(C.goldDark) roundRect(4, 109, 152, 33, 5, "line")
  local firstX = 10
  local art = self.winSymbol and self.message and self.symbolImg
              and self:loadArt()
  local rect = art and art.symbols and art.symbols[self.winSymbol]
  if rect and self.stage ~= "flash" then
    set(C.white)
    self.winQuad = self.winQuad or love.graphics.newQuad(0, 0, 16, 16,
      self.symbolImg:getDimensions())
    self.winQuad:setViewport(rect.x, rect.y, rect.w, rect.h,
      self.symbolImg:getDimensions())
    love.graphics.draw(self.symbolImg, self.winQuad, 10, 115, 0, 1.25, 1.25)
    firstX = 34
  end
  set(C.ink)
  Font.draw(lines[1] or "", firstX, 114)
  Font.draw(lines[2] or "", firstX, 126)
  if self.winSymbol and self.stage == "message"
     and (self.arrowTimer or 0) % 60 < 30 then
    Font.drawCode(0xEE, 146, 131)
  end
  if self.stage == "bet" then
    -- fichas de apuesta: la elegida encendida en dorado
    for i, bet in ipairs({ 1, 2, 3 }) do
      local x = 104 + (i - 1) * 18
      local on = self.bet == bet
      set(on and C.gold or { 0.78, 0.72, 0.95 })
      love.graphics.circle("fill", x + 7, 126, 8)
      set(on and C.ink or C.white)
      Font.draw("×" .. bet, x + 1, 122)
    end
  elseif self.stage == "onemore" then
    for i, label in ipairs({ Strings("YES"), Strings("NO") }) do
      local x = 104 + (i - 1) * 28
      local on = self.yesno == i
      set(on and C.gold or { 0.78, 0.72, 0.95 })
      roundRect(x, 124, 26, 15, 4)
      set(on and C.ink or C.white)
      Font.draw(label, x + 13 - Font.width(label) / 2, 128)
    end
  end
  set(C.white)
end

-- Panel de combinaciones (izquierda/derecha en apuesta/otra vez).  Lo
-- dibuja también el hook del mod llamando a este método, para que la
-- tabla viva en un solo sitio (PAYTABLE) sea cual sea la presentación.
function SlotMachine:drawHelp()
  if not self.helpOpen then return end
  set(C.ink, 0.72)
  love.graphics.rectangle("fill", 0, 0, 160, 144)
  set(C.panel) roundRect(18, 14, 124, 116, 6)
  set(C.gold) roundRect(18, 14, 124, 116, 6, "line")
  text(Strings("COMBINATIONS"), 80, 19, 11, C.gold, "center")
  local y = 34
  for _, row in ipairs(SlotMachine.helpLines()) do
    local label = SHORT[row.symbol] or row.symbol
    local combo = label
    for _ = 2, row.count do combo = combo .. " " .. label end
    if row.count == 2 then combo = combo .. " --" end
    text(combo, 30, y, 9, C.white)
    text(tostring(row.payout), 130, y, 9, C.gold, "right")
    y = y + 10
  end
  text(Strings("All lines add up"), 80, y + 1, 8, C.cyan, "center")
  text(Strings("Cherry pair: reels 1-2"), 80, y + 10, 8, C.cyan, "center")
  text(Strings("Left/Right: close"), 80, 122, 8, C.white, "center")
  set(C.white)
end

function SlotMachine:draw()
  local art = self:loadArt()
  local tick = self.uiTick or 0
  local celebrating = self.stage == "flash" or self.stage == "payout"
  -- fondo degradado del mueble
  for i = 0, 17 do
    local t = i / 17
    love.graphics.setColor(
      C.bgTop[1] + (C.bgBot[1] - C.bgTop[1]) * t,
      C.bgTop[2] + (C.bgBot[2] - C.bgTop[2]) * t,
      C.bgTop[3] + (C.bgBot[3] - C.bgTop[3]) * t, 1)
    love.graphics.rectangle("fill", 0, i * 8, 160, 8)
  end
  -- bombillas de marquesina: alternan; en premio corren el doble de rápido
  local speed = celebrating and 4 or 12
  local phase = math.floor(tick / speed) % 2
  for i = 0, 19 do
    local on = (i % 2) == phase
    set(on and C.gold or C.pink, on and 1 or 0.45)
    love.graphics.circle("fill", 4 + i * 8, 4, 2.5)
  end
  for i = 0, 16 do
    local on = (i % 2) ~= phase
    set(on and C.cyan or C.gold, on and 0.9 or 0.4)
    love.graphics.circle("fill", 4, 12 + i * 8, 2)
    love.graphics.circle("fill", 156, 12 + i * 8, 2)
  end
  -- título en banda dorada
  set(C.gold) roundRect(28, 7, 104, 13, 5)
  text(Strings("SLOT MACHINE"), 80, 8, 11, C.ink, "center")
  -- paneles crédito / premio
  local function panel(x, label, value, accent)
    set(C.panel) roundRect(x, 21, 70, 12, 4)
    set(accent) roundRect(x, 21, 70, 12, 4, "line")
    text(label, x + 4, 24, 7, accent)
    text(("%04d"):format(value), x + 66, 23, 10, C.white, "right")
  end
  panel(8, Strings("CREDIT"), math.min(9999, coins(self)), C.cyan)
  panel(82, Strings("PAYOUT"), self.payoutDisplay or 0, C.gold)
  if art then self:drawReels(art) end
  -- tabla de premios y pista de la ayuda
  text("7:300 BAR:100 *:15 CHR3:8 CHR2:4 </>:HELP", 80, 100, 7, C.gold,
       "center")
  self:drawBottom()
  self:drawHelp()
  set(C.white)
end

return SlotMachine
