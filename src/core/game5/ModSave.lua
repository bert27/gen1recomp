-- Contexto de guardado para mods en sesiones nativas de Black/White (Gen 5).
-- Respaldo ligero hasta que upstream incluya src/core/game5/ModSave.lua.
local ModSave = {}

function ModSave.current(game)
  return {
    game = game,
    player = game and game.player or 1,
    paths = game and game.paths or nil,
  }
end

function ModSave.switch(game)
  if type(game) == "table" then
    game._modSavePlayer = game.player or 1
  end
end

return ModSave
