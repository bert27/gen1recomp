-- Tragaperras: suma de líneas, pareja de cerezas, ayuda y cobro rápido.
-- Determinista, sin ROM: ruedas sintéticas y stubs de love/entrada.
-- En el repo:  luajit tests/engine/slot_machine_lines_test.lua
-- En staging:  lua tests/engine/slot_machine_lines_test.lua <SlotMachine.lua> [SlotMachineUI.lua]

package.path = "./?.lua;./?/init.lua;" .. package.path

local checks, failures = 0, 0
local function check(cond, msg)
  checks = checks + 1
  if cond then print("ok   " .. msg)
  else failures = failures + 1 print("FAIL " .. msg) end
end
local function eq(got, want, msg)
  check(got == want, msg .. " (got " .. tostring(got)
        .. ", want " .. tostring(want) .. ")")
end

-- Stubs antes de cargar la lógica.
local sounds, prints, lineCalls = {}, {}, {}
package.loaded["src.render.Font"] = {
  draw = function() end, drawCode = function() end,
  width = function(s) return #tostring(s) * 8 end,
}
package.loaded["src.core.Sound"] = {
  play = function(_, name) sounds[#sounds + 1] = name end,
}
package.loaded["src.core.Strings"] = function(s) return s end
package.loaded["src.core.RomText"] = function(_, label, _, pay)
  return label .. ":" .. tostring(pay)
end
package.loaded["src.render.TextBox"] = { strip = function(s) return s end }
local randomQueue = {}
love = {
  math = { random = function()
    return table.remove(randomQueue, 1) or 0 end },
  timer = { getTime = function() return 0 end },
  graphics = {
    setColor = function() end, rectangle = function() end,
    circle = function() end, setScissor = function() end,
    setLineWidth = function() end,
    line = function(pts) lineCalls[#lineCalls + 1] = pts end,
    newFont = function() return { getWidth = function(_, s) return #s * 5 end } end,
    getFont = function() return nil end, setFont = function() end,
    print = function(s) prints[#prints + 1] = tostring(s) end,
  },
}

local SlotMachine
if arg and arg[1] then SlotMachine = dofile(arg[1])
else SlotMachine = require("src.ui.SlotMachine") end
local ev, chk = SlotMachine.evaluate, SlotMachine.checkForMatch
local S = { 1, 1, 1 }

-- ===== evaluate: suma de líneas =====
-- Arriba FISH (15) + centro 7 (300) con apuesta 2: antes solo pagaba la
-- primera línea comprobada (15); ahora suma 315 y titula el 7.
local wOrder = { { "X", "7", "FISH" }, { "Y", "7", "FISH" }, { "Z", "7", "FISH" } }
local win = ev(wOrder, S, 2)
eq(win and win.payout, 315, "suma arriba+centro")
eq(win and #win.lines, 2, "dos líneas premiadas")
eq(win and win.symbol, "7", "titular el mayor pago")
eq(win and win.hasSeven, true, "hasSeven presente")
eq(win and win.line[1], 1, "línea titular la del centro")

-- Trío simple intacto y apuesta que no activa la línea.
eq(ev({ { "7", "7", "7" }, { "7", "7", "7" }, { "7", "7", "7" } }, S, 1).payout,
   300, "7-7-7 sigue pagando 300 (solo centro activo con x1: 5 líneas no)")
local wTop = { { "X", "Y", "CHERRY" }, { "A", "B", "CHERRY" }, { "C", "D", "CHERRY" } }
eq(ev(wTop, S, 1), nil, "x1 ignora la fila de arriba (ni trío ni pareja)")
eq(ev(wTop, S, 2).payout, 8, "x2 paga el trío de cerezas de arriba")

-- ===== evaluate: pareja de cerezas =====
local wPair = { { "A", "CHERRY", "B" }, { "C", "CHERRY", "D" }, { "E", "FISH", "G" } }
win = ev(wPair, S, 1)
eq(win and win.payout, 4, "pareja cerezas rodillos 1-2 paga 4")
eq(win and win.lines[1].kind, "cherryPair", "kind cherryPair")
eq(win and win.lines[1].cells, 2, "la pareja resalta 2 rodillos")
eq(win and win.cherryPairs, 1, "una pareja contada")

-- Trío de cerezas no cobra también la pareja: 8, no 12.
win = ev({ { "A", "CHERRY", "B" }, { "C", "CHERRY", "D" },
           { "E", "CHERRY", "G" } }, S, 1)
eq(win and win.payout, 8, "trío cerezas paga 8 sin doble conteo")
eq(win and #win.lines, 1, "trío cerezas es una sola línea")

-- Cereza suelta no paga (ni en rodillo 1 ni en el 2), ni pareja 2-3.
eq(ev({ { "A", "CHERRY", "B" }, { "C", "FISH", "D" }, { "E", "BIRD", "G" } }, S, 1),
   nil, "cereza suelta rodillo 1 no paga")
eq(ev({ { "A", "FISH", "B" }, { "C", "CHERRY", "D" }, { "E", "BIRD", "G" } }, S, 1),
   nil, "cereza suelta rodillo 2 no paga")
eq(ev({ { "A", "FISH", "B" }, { "C", "CHERRY", "D" }, { "E", "CHERRY", "G" } }, S, 1),
   nil, "pareja rodillos 2-3 no paga")

-- Pareja en diagonal solo con x3.
local wDiagPair = { { "CHERRY", "A", "B" }, { "C", "CHERRY", "D" }, { "E", "F", "G" } }
eq(ev(wDiagPair, S, 2), nil, "x2 ignora la pareja diagonal")
eq(ev(wDiagPair, S, 3).payout, 4, "x3 paga la pareja diagonal")

-- Pareja + trío en otra línea suman.
local wMix = { { "A", "CHERRY", "FISH" }, { "B", "CHERRY", "FISH" },
               { "C", "D", "FISH" } }
win = ev(wMix, S, 2)
eq(win and win.payout, 19, "pareja 4 + trío FISH 15 = 19")
eq(win and win.symbol, "FISH", "titular FISH sobre la pareja")

-- Cinco parejas (rodillos 1-2 todo cerezas, rodillo 3 sin cereza): 20.
win = ev({ { "CHERRY", "CHERRY", "CHERRY" }, { "CHERRY", "CHERRY", "CHERRY" },
           { "FISH", "FISH", "FISH" } }, S, 3)
eq(win and win.payout, 20, "cinco parejas suman 20")
eq(win and win.cherryPairs, 5, "cinco parejas contadas")
eq(win and win.triples, 0, "sin tríos en las cinco parejas")

-- ===== checkForMatch: suerte oculta y reroll =====
local action
action, win = chk(wPair, S, 1, false, false)
eq(action, "accept", "pareja sin suerte se cobra (consuelo)")
eq(win and win.payout, 4, "pareja sin suerte paga 4")
action = chk(wPair, S, 1, true, false)
eq(action, "upgrade", "pareja con canWin busca el trío (upgrade)")
action = chk(wPair, S, 1, false, true)
eq(action, "upgrade", "pareja con sevenBar busca el trío (upgrade)")
action, win = chk(wMix, S, 2, true, false)
eq(action, "accept", "trío permitido + pareja se acepta sumando")
eq(win and win.payout, 19, "aceptado paga el total 19")

-- Trío prohibido + pareja: rueda el rodillo 3, parte permitida = pareja.
local wForbid = { { "A", "CHERRY", "CHERRY" }, { "B", "CHERRY", "CHERRY" },
                  { "C", "D", "CHERRY" } }
action, win = chk(wForbid, S, 2, false, false)
eq(action, "roll", "trío prohibido con pareja rueda")
eq(win and win.payout, 12, "total visible 12")
eq(win and win.allowedPayout, 4, "parte permitida solo la pareja")
eq(win and win.forbiddenPayout, 8, "parte prohibida el trío")

-- 7 prohibido junto a trío permitido: rueda, no deja el 7 sin pagar.
action, win = chk(wOrder, S, 2, true, false)
eq(action, "roll", "7 sin sevenBar rueda aunque FISH pague")
eq(win and win.allowedPayout, 15, "permitido solo FISH")
eq(win and win.forbiddenPayout, 300, "prohibido el 7")
action, win = chk(wOrder, S, 2, false, true)
eq(action, "accept", "sevenBar acepta 7+FISH")
eq(win and win.payout, 315, "sevenBar paga el total")
eq(chk({ { "A", "B", "C" }, { "D", "E", "F" }, { "G", "H", "I" } }, S, 3, true, false),
   "nomatch", "sin nada sigue siendo nomatch")

-- ===== instancia: reroll, válvula, efectos de suerte =====
local function machine(wheels, bet, canWin, sevenBar)
  local game = {
    data = { field = { slotWheels = wheels } },
    save = { coins = 100 },
    stack = { pop = function() end },
    input = { wasPressed = function() return false end,
              isDown = function() return false end },
  }
  local sm = SlotMachine.new(game, false)
  sm.bet, sm.canWin, sm.sevenBar = bet, canWin, sevenBar
  sm.offset = { 1, 1, 1 }
  return sm, game
end

local sm = machine(wPair, 1, true, false)
sm.reroll = 4
sm:checkForMatches()
eq(sm.stage, "reroll", "pareja canWin rerolla buscando trío")
eq(sm.reroll, 3, "upgrade gasta una carga como el nomatch original")

sm = machine(wPair, 1, true, false)
sm.reroll = 1
sm:checkForMatches()
eq(sm.stage, "flash", "cargas agotadas: se cobra la pareja")
eq(sm.payoutDisplay, 4, "cobra los 4 de la pareja")
eq(sm.winLines and #sm.winLines, 1, "winLines guarda la pareja")

sm = machine({ { "A", "A", "A" }, { "B", "B", "B" }, { "C", "C", "C" } },
             1, true, false)
sm.reroll = 4
sm:checkForMatches()
eq(sm.stage, "reroll", "nomatch canWin sigue rerollando")
eq(sm.reroll, 3, "nomatch gasta una carga")

-- Válvula anti-cuelgue: vuelta completa prohibida paga solo lo permitido.
sm = machine(wForbid, 2, false, false)
sm.forbiddenRolls = 15
sm:checkForMatches()
eq(sm.stage, "flash", "válvula resuelve sin colgar")
eq(sm.payoutDisplay, 4, "válvula paga solo la pareja permitida")
eq(sm.winLines and sm.winLines[1].kind, "cherryPair",
   "válvula resalta solo la línea permitida")

-- BAR + 7 sumados: efectos por presencia (BAR limpia siempre, 7 cierra
-- la racha), sonido/flash del titular 7.
local wBar7 = { { "X", "7", "BAR" }, { "Y", "7", "BAR" }, { "Z", "7", "BAR" } }
sm = machine(wBar7, 2, false, true)
sm.allowMatchesCounter = 10
randomQueue = { 0 } -- el 7 por sí solo no limpiaría con este azar
sm:resolveWin(ev(wBar7, S, 2))
eq(sm.payoutDisplay, 400, "BAR+7 suman 400")
eq(sm.sevenBar, false, "BAR presente limpia sevenBar siempre")
eq(sm.canWin, false, "BAR presente limpia canWin")
eq(sm.allowMatchesCounter, 0, "7 presente cierra la racha allow-matches")
eq(sm.yeah, true, "Yeah! con 7 presente")
eq(sm.flashLeft, 20, "flash del titular 7")
eq(sm.winLines and #sm.winLines, 2, "winLines con las dos líneas")

-- Premio pequeño multilínea quema UNA carga allow-matches, no por línea.
sm = machine(wMix, 2, true, false)
sm.allowMatchesCounter = 5
sm:resolveWin(ev(wMix, S, 2))
eq(sm.allowMatchesCounter, 4, "una carga quemada por tirada premiada")
eq(sm.flashLeft, 4, "flash de premio 15")

-- Win antiguo sin líneas (compatibilidad con tests/presentación viejos).
sm = machine(wPair, 1, false, false)
sm:resolveWin({ symbol = "CHERRY", payout = 8 })
eq(sm.payoutDisplay, 8, "win antiguo {symbol,payout} sigue cobrando")
eq(sm.winLines and #sm.winLines, 1, "win antiguo sintetiza su línea")

-- ===== ayuda de combinaciones =====
local rows = SlotMachine.helpLines()
eq(#rows, 7, "ayuda lista 7 combinaciones")
local pairRow, singleRow = nil, nil
for _, r in ipairs(rows) do
  if r.symbol == "CHERRY" and r.count == 2 then pairRow = r end
  if r.count == 1 then singleRow = r end
end
eq(pairRow and pairRow.payout, 4, "ayuda anuncia pareja cerezas 4")
eq(singleRow, nil, "ayuda no anuncia cereza suelta")

local pressed = {}
sm = machine(wPair, 3, false, false)
sm.game.input = {
  wasPressed = function(_, b) return pressed[b] and true or false end,
  isDown = function() return false end,
}
local popped = false
sm.game.stack = { pop = function() popped = true end }
pressed = { right = true } sm:update(1 / 60)
eq(sm.helpOpen, true, "derecha abre la ayuda en apuesta")
eq(sm.stage, "bet", "abrir ayuda no cambia de fase")
pressed = { a = true } sm:update(1 / 60)
eq(sm.helpOpen, false, "A cierra la ayuda")
eq(sm.stage, "bet", "A con ayuda abierta no apuesta")
eq(sm.game.save.coins, 100, "A con ayuda abierta no cobra apuesta")
pressed = { left = true } sm:update(1 / 60)
eq(sm.helpOpen, true, "izquierda también abre la ayuda")
pressed = { b = true } sm:update(1 / 60)
eq(sm.helpOpen, false, "B cierra la ayuda")
eq(popped, false, "B con ayuda abierta no sale de la máquina")
sm.stage = "spin"
pressed = { right = true } sm:update(1 / 60)
eq(sm.helpOpen, false, "en giro la ayuda no se abre")

prints = {}
sm.helpOpen = true
sm:drawHelp()
local helpText = table.concat(prints, "|")
check(helpText:find("COMBINATIONS", 1, true) ~= nil, "panel titula combinaciones")
check(helpText:find("CHR CHR", 1, true) ~= nil, "panel muestra la pareja CHR CHR")

-- ===== cobro rápido =====
eq(SlotMachine.collectBatch(true), 5, "lote rápido de 5 por fotograma")
eq(SlotMachine.collectBatch(false), 1, "goteo normal de 1")

local function payoutMachine(heldBtn)
  local m, game = machine(wPair, 1, false, false)
  m.stage = "payout"
  m.win = ev(wPair, S, 1)
  m.payoutRemaining, m.payoutDisplay = 23, 23
  m.dripFrames, m.dripTimer, m.dripFlash = 8, 0, 5
  game.input = {
    wasPressed = function() return false end,
    isDown = function(_, b) return b == heldBtn end,
  }
  return m, game
end

sm = payoutMachine("a")
sm:update(1 / 60)
eq(sm.game.save.coins, 105, "mantener A cobra 5 en un fotograma")
eq(sm.payoutRemaining, 18, "restan 18 tras el lote")
sm = payoutMachine("start")
sm:update(1 / 60)
eq(sm.game.save.coins, 105, "mantener START cobra igual de rápido")
sm = payoutMachine(nil)
for _ = 1, 7 do sm:update(1 / 60) end
eq(sm.game.save.coins, 100, "sin mantener, 7 fotogramas aún no cobran")
sm:update(1 / 60)
eq(sm.game.save.coins, 101, "sin mantener, cobra 1 cada 8 fotogramas")
sm = payoutMachine("a")
sm.game.save.coins, sm.payoutRemaining = 9998, 10
sm:update(1 / 60)
eq(sm.game.save.coins, 9999, "tope 9999 igual que moneda a moneda")
eq(sm.payoutRemaining, 5, "el lote descuenta entero aunque sobre del tope")
sm = payoutMachine("a")
sm.payoutRemaining = 3
sm:update(1 / 60)
eq(sm.game.save.coins, 103, "último lote cobra solo lo que queda")
eq(sm.payoutRemaining, 0, "cobro terminado sin negativos")

-- ===== exhaustivo: el reroll siempre termina y nunca paga prohibido =====
-- Todas las paradas de unas ruedas sintéticas de 15, todas las apuestas y
-- combinaciones de suerte, simulando cargas y válvula como la instancia.
local base = { "7", "BAR", "CHERRY", "MOUSE", "FISH", "BIRD", "CHERRY",
               "MOUSE", "FISH", "BIRD", "CHERRY", "MOUSE", "FISH", "BIRD",
               "7" }
local function rotated(k)
  local w = {}
  for i = 1, 15 do w[i] = base[((i + k - 1) % 15) + 1] end
  return w
end
local synth = { rotated(0), rotated(5), rotated(10) }
local spins, bad = 0, 0
for bet = 1, 3 do
  for _, flags in ipairs({ { false, false }, { true, false },
                           { false, true }, { true, true } }) do
    for p1 = 1, 15 do for p2 = 1, 15 do for p3 = 1, 15 do
      spins = spins + 1
      local reroll, forbidden, pos3, steps = 4, 0, p3, 0
      while true do
        steps = steps + 1
        if steps > 40 then bad = bad + 1 break end
        local act, w = chk(synth, { p1, p2, pos3 }, bet, flags[1], flags[2])
        if act == "accept" then
          if not flags[2] and (w.hasSeven or w.hasBar) then bad = bad + 1 end
          if not (flags[1] or flags[2]) and w.triples > 0 then bad = bad + 1 end
          break
        elseif act == "roll" then
          forbidden = forbidden + 1
          if forbidden > 15 then
            for _, e in ipairs(w.allowedLines) do
              if not e.allowed then bad = bad + 1 end
            end
            break
          end
          pos3 = pos3 % 15 + 1
        elseif act == "upgrade" then
          forbidden = 0
          reroll = reroll - 1
          if reroll == 0 then
            if w.triples ~= 0 then bad = bad + 1 end
            break
          end
          pos3 = pos3 % 15 + 1
        else -- nomatch
          forbidden = 0
          if not (flags[1] or flags[2]) then break end
          reroll = reroll - 1
          if reroll == 0 then break end
          pos3 = pos3 % 15 + 1
        end
      end
    end end end
  end
end
eq(bad, 0, "exhaustivo: " .. spins .. " tiradas terminan sin pagar prohibido")

-- ===== hook del mod: líneas resaltadas (si se pasa su ruta) =====
if arg and arg[2] then
  local UI = dofile(arg[2])
  lineCalls = {}
  UI.drawWinLines({ stage = "flash", winLines = {
    { line = { 1, 1, 1 }, cells = 2 },
    { line = { 2, 2, 2 }, cells = 3 },
  } })
  eq(#lineCalls, 2, "hook dibuja las dos líneas premiadas")
  eq(lineCalls[1] and #lineCalls[1], 4, "pareja: trazo de 2 rodillos")
  eq(lineCalls[2] and #lineCalls[2], 6, "trío: trazo de 3 rodillos")
  lineCalls = {}
  UI.drawWinLines({ stage = "bet", winLines = { { line = { 1, 1, 1 }, cells = 3 } } })
  eq(#lineCalls, 0, "hook no resalta fuera de premio")
end

print(string.format("%d checks, %d failures", checks, failures))
os.exit(failures == 0 and 0 or 1)
