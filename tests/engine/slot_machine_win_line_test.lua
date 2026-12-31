package.path = "./?.lua;./?/init.lua;" .. package.path

local T = require("tests.modkit")
local SlotMachine = require("src.ui.SlotMachine")

-- Ruedas mínimas: la fila ganadora debe venir en el resultado para que la
-- presentación moderna la resalte sin recalcular pagos.
local wheels = {
  { "BAR", "7", "CHERRY", "MOUSE" },
  { "CHERRY", "MOUSE", "7", "BAR" },
  { "MOUSE", "CHERRY", "BAR", "7" },
}
-- stops pos=1: diagonal abajo/centro/arriba = BAR/MOUSE/BAR no; se busca
-- la diagonal 7: rueda1 centro, rueda2 arriba... stops {1,2,3} deja
-- centro 7/7/7 (pos+1 en cada rueda).
local win = SlotMachine.evaluate(wheels, { 1, 2, 3 }, 3)
T.check(win ~= nil, "hay premio en la fila central")
T.eq(win and win.payout, 300, "7-7-7 paga 300")
T.eq(win and win.line and win.line[1], 1, "línea ganadora: rueda 1 centro")
T.eq(win and win.line and win.line[2], 1, "línea ganadora: rueda 2 centro")
T.eq(win and win.line and win.line[3], 1, "línea ganadora: rueda 3 centro")
T.eq(SlotMachine.evaluate(wheels, { 1, 2, 3 }, 1).payout, 300,
  "la fila central también paga con apuesta x1")
T.check(SlotMachine.evaluate(wheels, { 2, 2, 2 }, 3) == nil,
  "sin línea no hay premio ni resaltado")

T.finish("slot_machine_win_line")
