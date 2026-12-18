-- PC storage: 12 boxes of 20, like the original (wBoxDataStart / Bill's
-- PC, engine/pokemon/bills_pc.asm).  Older saves with a single `box`
-- list are migrated into box 1.

local Boxes = {}

Boxes.COUNT = 12
Boxes.CAPACITY = 20

function Boxes.ensure(save)
  if not save.boxes then
    save.boxes = {}
    for i = 1, Boxes.COUNT do save.boxes[i] = {} end
    save.currentBox = 1
    if save.box then -- migrate pre-12-box saves
      for _, mon in ipairs(save.box) do
        table.insert(save.boxes[1], mon)
      end
      save.box = nil
    end
  end
  save.currentBox = math.max(1, math.min(Boxes.COUNT, save.currentBox or 1))
  return save.boxes
end

function Boxes.active(save)
  return Boxes.ensure(save)[save.currentBox]
end

-- Depositar en el PC cura como en las generaciones clásicas: HP y
-- PP al máximo y estado limpio (Pokemon.heal, el mismo del Centro
-- Pokémon). Vive AQUÍ, en la fuente canónica de depósito, para que
-- cure todo camino que entra en caja (PC manual, captura enviada a
-- caja, intercambio) y no solo el menú que se acordó de hacerlo.
-- También al retirar: el mon guardado no conserva daño (box_struct
-- no guarda HP/estado), así un mon herido de una partida vieja sale
-- curado. Requiere perezoso para no crear ciclo de carga.
function Boxes.healStored(mon)
  if not mon or mon.isEgg then return mon end
  local okStats, Stats = pcall(require, "src.pokemon.Stats")
  local okData, Data = pcall(require, "src.core.Data")
  if okStats and okData and Data.pokemon and Data.pokemon[mon.species] then
    Stats.ensure(Data.pokemon[mon.species], mon)
  end
  local okPokemon, Pokemon = pcall(require, "src.pokemon.Pokemon")
  if okPokemon and Pokemon.heal then Pokemon.heal(mon) end
  print("[pc-caja] curado especie=" .. tostring(mon.species)
    .. " hp=" .. tostring(mon.hp)
    .. "/" .. tostring(mon.stats and mon.stats.hp))
  return mon
end

function Boxes.depositTo(save, mon, boxIndex)
  local boxes = Boxes.ensure(save)
  local box = boxes[boxIndex]
  if not box or #box >= Boxes.CAPACITY then return nil end
  Boxes.healStored(mon)
  table.insert(box, mon)
  return boxIndex
end

function Boxes.deposit(save, mon)
  local boxes = Boxes.ensure(save)
  for off = 0, Boxes.COUNT - 1 do
    local i = ((save.currentBox - 1 + off) % Boxes.COUNT) + 1
    if #boxes[i] < Boxes.CAPACITY then
      return Boxes.depositTo(save, mon, i)
    end
  end
  return nil
end

return Boxes
