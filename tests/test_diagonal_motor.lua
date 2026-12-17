-- Diagonal verdadera en el motor: rumbo primario de 8 direcciones,
-- un solo paso diagonal celda a celda.  Corre sin LOVE (stubs):
--   lua tests/test_diagonal_motor.lua [raiz-del-fork]
local root = arg and arg[1] or "."
package.path = root .. "/?.lua;" .. package.path

local checks, failures = 0, 0
local function ok(cond, name)
  checks = checks + 1
  if not cond then
    failures = failures + 1
    print("FALLO: " .. name)
  end
end
local function eq(a, b, name)
  ok(a == b, name .. " (esperado " .. tostring(b) .. ", obtenido " .. tostring(a) .. ")")
end

-- stubs de dependencias
local hooks = {}
local Runtime = {
  wantsHook = function(name) return hooks[name] ~= nil end,
  call = function(name, fn, ...)
    if hooks[name] then return hooks[name](fn, ...) end
    return fn(...)
  end,
  emit = function() end,
  wants = function() return false end,
}
package.loaded["src.mods.Runtime"] = Runtime
package.preload["src.mods.Runtime"] = function() return Runtime end
package.preload["src.world.FieldDefaults"] = function()
  return { world = function() return nil end,
           fieldValue = function() return nil end,
           field = function() return nil end,
           constant = function() return nil end }
end
package.preload["src.core.GameVersion"] = function()
  return { isYellow = function() return true end }
end
package.preload["src.render.SpriteRenderer"] = function()
  return { new = function() return { draw = function() end } end,
           imagePath = function() return nil end }
end
local Game = { save = {}, input = nil, stack = { top = function() return nil end } }
package.loaded["src.core.Game"] = Game
package.preload["src.core.Game"] = function() return Game end
package.preload["src.core.GamepadMap"] = function()
  return { gamepadBindings = function() return {} end,
           rawBindings = function() return {} end,
           DEFAULT_PAD_ACTIONS = {}, TRIGGER_AXES = {},
           TRIGGER_ON = 0.5, TRIGGER_OFF = 0.3,
           displayChordDigit = function() return nil end,
           ignoreRawForJoystick = function() return false end,
           isAccelerometer = function() return false end }
end
package.preload["src.core.PadHints"] = function()
  return { windowMinimized = function() return false end }
end
love = { math = { random = function(a, b) return a or 0 end },
         graphics = { newImage = function() return {} end },
         timer = { getTime = function() return 0 end } }

local Collision = require("src.world.Collision")
local Player = require("src.world.Player")
local NPC = require("src.world.NPC")
local Input = require("src.core.Input")
local Follower = require("src.world.PikachuFollower")

local data = { sprites = { walk = {}, SPRITE_PIKACHU = {} }, field = {} }
local function newMap(blocked)
  blocked = blocked or {}
  return {
    id = "TEST", def = { tileset = "OVERWORLD" },
    widthCells = 20, heightCells = 20,
    inBounds = function(_, x, y) return x >= 0 and y >= 0 and x < 20 and y < 20 end,
    isWalkableCell = function(_, x, y) return not blocked[x .. "," .. y] end,
    isWaterCell = function() return false end,
    cellTile = function() return 0 end,
    warpAtCell = function() return nil end,
  }
end
local function newPlayer(x, y, facing)
  Game.save = {}
  local p = Player.new(data, x, y, facing or "down")
  p.turnArmed = false
  return p
end
local function runStep(p)
  local frames = 0
  while p.moving and frames < 100 do
    if p:update() then return frames + 1 end
    frames = frames + 1
  end
  return frames
end

-- rumbo / proyeccion / angulo
eq(Collision.cardinal("upright"), "up", "proyeccion exacta vertical")
eq(Collision.cardinal("upright", "right"), "right", "proyeccion dominante stick")
eq(Collision.headingFromDelta(1, -1), "upright", "headingFromDelta")
ok(math.abs(Collision.headingAngle("upright") - math.pi / 4) < 1e-9, "angulo upright pi/4")
ok(math.abs(Collision.headingAngle("right") - math.pi / 2) < 1e-9, "angulo right pi/2")
eq(Collision.DELTA.upright, nil, "DELTA sigue cardinal (compat iteradores)")

-- paso diagonal: un solo paso, interpolacion recta, duracion sqrt2
do
  local p, map = newPlayer(5, 5, "upright"), newMap()
  eq(p.heading, "upright", "heading primario al nacer")
  eq(p.facing, "up", "facing proyeccion cardinal")
  local res, info = p:tryMove("upright", map, { p })
  eq(res, "moved", "tryMove diagonal mueve")
  eq(p.targetX, 6, "destino diagonal x")
  eq(p.targetY, 4, "destino diagonal y")
  eq(p.stepFramesCur, 23, "duracion diagonal 16*sqrt2=23")
  for _ = 1, 11 do p:update() end
  eq(p.px - 80, 80 - p.py, "mitad de paso: px y py avanzan lo mismo (recta)")
  eq(p.cellX, 5, "nunca ocupa celda intermedia (x)")
  eq(p.cellY, 5, "nunca ocupa celda intermedia (y)")
  local frames = 11 + runStep(p)
  eq(frames, 23, "aterriza en 23 frames")
  eq(p.cellX, 6, "aterriza celda diagonal x")
  eq(p.cellY, 4, "aterriza celda diagonal y")
  ok(p.lastStepInfo.deviationDeg < 0.01, "desviacion dibujada ~0")
  ok(math.abs(p.lastStepInfo.speedPxS - 60) < 3, "velocidad diagonal ~60px/s")
  local _, _, _, facing, _, _, _, heading, angle = p:pose()
  eq(facing, "up", "pose facing cardinal")
  eq(heading, "upright", "pose expone rumbo")
  ok(math.abs(angle - math.pi / 4) < 1e-9, "pose expone angulo")
  local fx, fy = p:facingCell()
  eq(fx, 7, "facingCell diagonal x"); eq(fy, 3, "facingCell diagonal y")
  local cx, cy = p:cardinalCell()
  eq(cx, 6, "cardinalCell proyeccion x"); eq(cy, 3, "cardinalCell proyeccion y")
end

-- giro primero desde parado; encadenado sin pausa
do
  local p, map = newPlayer(5, 5, "down"), newMap()
  p.turnArmed = true
  local res = p:tryMove("upright", map, { p })
  eq(res, "turned", "desde parado gira primero")
  eq(p.heading, "upright", "rotado a la diagonal antes de avanzar")
  eq(p.moving, false, "sin avance durante el giro")
  eq(p.cellX, 5, "sigue en origen tras girar")
  for _ = 1, 4 do p:update() end
  eq(p:tryMove("upright", map, { p }), "moved", "tras el giro avanza recto")
  runStep(p)
  eq(p:tryMove("downright", map, { p }), "moved", "encadenado cambia rumbo sin pausa de giro")
  eq(p.heading, "downright", "rumbo encadenado")
end

-- bici diagonal 11 frames
do
  local p, map = newPlayer(5, 5, "upright"), newMap()
  p.bikeStepFrames = 8
  Game.save = { onBike = true }
  eq(p:stepLength("upright"), 11, "bici diagonal 8*sqrt2=11")
  eq(p:stepLength("up"), 8, "bici cardinal 8")
  Game.save = {}
end

-- esquina: una flanco bloqueada recorta; ambas bloquean; destino bloqueado desliza
do
  local map = newMap({ ["6,5"] = true }) -- flanco horizontal
  local p = newPlayer(5, 5, "upright")
  local res, info = p:tryMove("upright", map, { p })
  eq(res, "moved", "una flanco bloqueada: pasa recortando esquina")
  eq(info.cornerCut, true, "esquina recortada registrada")
  runStep(p); eq(p.cellX, 6, "recorte aterriza diagonal")
end
do
  local map = newMap({ ["6,5"] = true, ["5,4"] = true }) -- ambas flancos
  local p = newPlayer(5, 5, "upright")
  local res, why = p:tryMove("upright", map, { p })
  eq(res, "blocked", "ambas flancos bloqueadas: no se cuela entre solidos")
  eq(why, "corner", "motivo corner")
  eq(p.heading, "upright", "bloqueado mirando en diagonal")
end
do
  local map = newMap({ ["6,4"] = true }) -- destino
  local p = newPlayer(5, 5, "upright")
  local res, info = p:tryMove("upright", map, { p }, { dominant = "right" })
  eq(res, "moved", "destino bloqueado: desliza")
  eq(info.slide, true, "deslizamiento registrado")
  eq(info.intentHeading, "upright", "intencion diagonal conservada en info")
  eq(p.heading, "right", "desliza rotando a la direccion real (dominante)")
  runStep(p); eq(p.cellX, 6, "deslizamiento aterriza cardinal")
  eq(p:tryMove("upright", map, { p }), "moved", "recupera diagonal tras deslizar")
  eq(p.heading, "upright", "rumbo diagonal recuperado")
end
do
  -- entidad en destino bloquea; entidad en una flanco no
  local map = newMap()
  local p = newPlayer(5, 5, "upright")
  local npc = { cellX = 6, cellY = 4 }
  local res = p:tryMove("upright", map, { p, npc })
  eq(res, "moved", "entidad en destino: desliza por componente libre")
  eq(p.heading, "up", "desliza vertical (sin dominante)")
  local p2 = newPlayer(5, 5, "upright")
  local npc2 = { cellX = 6, cellY = 5 }
  local res2, info2 = p2:tryMove("upright", map, { p2, npc2 })
  eq(res2, "moved", "entidad en una flanco no bloquea")
  eq(info2.cornerCut, true, "flanco ocupada = esquina recortada")
end

-- asignacion externa de facing se adopta como rumbo
do
  local p = newPlayer(5, 5, "upright")
  p.facing = "left" -- warp/script clasico
  eq(p:currentHeading(), "left", "facing externo adoptado")
  eq(p.headingAngle, -math.pi / 2, "angulo tras adopcion")
end

-- intencion: dpad diagonal, opuestas, stick sector+histeresis, NO cardinal, hook rotacion
do
  local input = setmetatable({}, { __index = Input })
  input:init()
  input.sources = { up = { ["key:up"] = true }, right = { ["key:right"] = true } }
  input.state = { up = true, right = true }
  local intent = input:movementIntent(true)
  eq(intent.heading, "upright", "dpad arriba+derecha = upright")
  eq(intent.dominant, "up", "dpad exacto dominante vertical")
  intent = input:movementIntent(false)
  eq(intent.heading, "up", "MOV DIAGONALES NO = cardinal dominante")
  eq(intent.diagonal, false, "NO no es diagonal")
  input.sources = { up = { ["key:up"] = true }, down = { ["key:down"] = true },
                    right = { ["key:right"] = true } }
  intent = input:movementIntent(true)
  eq(intent.heading, "right", "opuestas se cancelan en su eje")
  input.sources, input.state = {}, {}
  input.stickAxis = { x = 0.35, y = -0.35 } -- media fuerza diagonal, mag ~0.49
  intent = input:movementIntent(true)
  eq(intent.heading, "upright", "stick media fuerza diagonal")
  eq(intent.source, "stick", "fuente stick")
  -- deriva cruzando la frontera de sector sin salir de la histeresis
  local deg = math.rad(-24) -- sector cardinal up, a 1,5 grados de la frontera
  input.stickAxis = { x = 0.6 * math.cos(deg), y = 0.6 * math.sin(deg) }
  intent = input:movementIntent(true)
  eq(intent.heading, "upright", "histeresis de sector conserva diagonal")
  deg = math.rad(-10)
  input.stickAxis = { x = 0.6 * math.cos(deg), y = 0.6 * math.sin(deg) }
  intent = input:movementIntent(true)
  eq(intent.heading, "right", "fuera de histeresis manda el sector real")
  input.stickAxis = { x = 0.1, y = 0 }
  eq(input:movementIntent(true), nil, "stick suelto sin intencion")
  -- hook de rotacion por cuadrante de camara: (dx,dy) -> (dy,-dx)
  hooks["movement.intent"] = function(fn, intent)
    intent.dx, intent.dy = intent.dy, -intent.dx
    intent.dominant = nil
    return fn(intent)
  end
  input.sources = { up = { ["key:up"] = true }, right = { ["key:right"] = true } }
  intent = input:movementIntent(true)
  eq(intent.heading, "upleft", "hook movement.intent rota la intencion")
  hooks["movement.intent"] = nil
end

-- NPC vector + pose; seguidor diagonal sin doble sqrt2
do
  local npc = NPC.new(data, "TEST", { index = 1, sprite = "walk",
    movement = "STAY", range = "NONE", x = 5, y = 5 })
  npc.wanders = false
  npc:setHeading("downright")
  npc.targetX, npc.targetY, npc.moving, npc.progress = 6, 6, true, 0
  npc.stepFrames = 16
  for _ = 1, 11 do npc:update(newMap(), {}) end
  eq(npc.px - 80, npc.py - 80, "NPC diagonal recta a mitad de paso")
  local frames = 11
  while npc.moving and frames < 60 do npc:update(newMap(), {}); frames = frames + 1 end
  eq(frames, 23, "NPC diagonal 23 frames (sqrt2 una vez)")
  eq(npc.cellX, 6, "NPC aterriza diagonal")
  local _, _, _, _, _, _, _, heading = npc:pose()
  eq(heading, "downright", "NPC pose expone rumbo")
end
do
  -- jugador da paso diagonal; seguidor en la celda vacada en diagonal
  local map = newMap()
  map.isWalkableCell = function() return true end
  local p = newPlayer(6, 4, "upright")
  p.targetX, p.targetY, p.moving = 7, 3, true
  p.stepFramesCur, p.stepDiagonal = 23, true
  local npc = NPC.new(data, "TEST", { index = 99, sprite = "SPRITE_PIKACHU",
    movement = "STAY", range = "NONE", x = 5, y = 5 })
  npc.pikachuFollower, npc.wanders = true, false
  local ow = { map = map, player = p, npcs = { npc }, entities = { p },
               pikachuTrail = { x = 6, y = 4 } }
  local game = { save = { flags = { EVENT_GOT_STARTER = true } },
                 data = { sprites = { SPRITE_PIKACHU = {} },
                          field = { ledges = {} } },
                 input = nil }
  Follower.setShouldSpawn(function() return true end)
  Follower.update(game, ow)
  eq(npc.targetX, 6, "seguidor destino diagonal x")
  eq(npc.targetY, 4, "seguidor destino diagonal y")
  eq(npc.heading, "upright", "seguidor rumbo diagonal")
  eq(npc.stepFrames, 23, "seguidor sin doble sqrt2 (23, no 33)")
  -- jugador cardinal, seguidor diagonal: escala una vez
  local p2 = newPlayer(6, 5, "right")
  p2.targetX, p2.targetY, p2.moving = 7, 5, true
  p2.stepFramesCur, p2.stepDiagonal = 16, false
  local npc2 = NPC.new(data, "TEST", { index = 99, sprite = "SPRITE_PIKACHU",
    movement = "STAY", range = "NONE", x = 5, y = 6 })
  npc2.pikachuFollower, npc2.wanders = true, false
  ow.player, ow.npcs, ow.entities = p2, { npc2 }, { p2 }
  ow.pikachuTrail = { x = 6, y = 5 }
  Follower.update(game, ow)
  eq(npc2.heading, "upright", "seguidor diagonal tras jugador cardinal")
  eq(npc2.stepFrames, 23, "seguidor escala sqrt2 una vez desde cardinal")
end

print(string.format("[test-diagonal-motor] %d checks, %d fallos", checks, failures))
os.exit(failures == 0 and 0 or 1)
