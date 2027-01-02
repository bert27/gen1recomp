-- Movement permission checks: tile passability (from generated collision
-- data), map bounds, and entity occupancy.

local Runtime = require("src.mods.Runtime")

local Collision = {}

-- DELTA stays cardinal-only on purpose: unknown callers may iterate it
-- expecting the four facings.  The eight headings live in DELTA8; a
-- heading is the primary movement/rotation direction ("upright" etc.)
-- and `facing` everywhere else remains its cardinal projection.
local DELTA = { up = { 0, -1 }, down = { 0, 1 }, left = { -1, 0 }, right = { 1, 0 } }
Collision.DELTA = DELTA
local DELTA8 = {
  up = { 0, -1 }, upright = { 1, -1 }, right = { 1, 0 },
  downright = { 1, 1 }, down = { 0, 1 }, downleft = { -1, 1 },
  left = { -1, 0 }, upleft = { -1, -1 },
}
Collision.DELTA8 = DELTA8
Collision.HEADINGS = { "up", "upright", "right", "downright",
                       "down", "downleft", "left", "upleft" }

function Collision.isHeading(dir) return DELTA8[dir] ~= nil end
function Collision.isDiagonal(dir)
  local d = DELTA8[dir]
  return d ~= nil and d[1] ~= 0 and d[2] ~= 0
end

function Collision.headingFromDelta(dx, dy)
  dx = dx > 0 and 1 or dx < 0 and -1 or 0
  dy = dy > 0 and 1 or dy < 0 and -1 or 0
  for _, name in ipairs(Collision.HEADINGS) do
    local d = DELTA8[name]
    if d[1] == dx and d[2] == dy then return name end
  end
  return nil
end

-- Cardinal components of a heading, horizontal first then vertical;
-- either may be nil for a cardinal heading.
function Collision.components(dir)
  local d = DELTA8[dir]
  if not d then return nil, nil end
  local horiz = d[1] > 0 and "right" or d[1] < 0 and "left" or nil
  local vert = d[2] > 0 and "down" or d[2] < 0 and "up" or nil
  return horiz, vert
end

-- The one place a heading becomes the cardinal `facing` the sprite,
-- scripts and saves speak.  `dominant` (the stronger stick axis, when
-- the caller knows it) wins if it is a component; an exact diagonal
-- (d-pad) projects to its vertical component.
function Collision.cardinal(dir, dominant)
  if DELTA[dir] then return dir end
  local horiz, vert = Collision.components(dir)
  if dominant == horiz or dominant == vert then return dominant end
  return vert or horiz
end

-- Heading angle in radians, 0 = up/north, positive clockwise seen
-- from above (right = pi/2, upright = pi/4, down = pi, left = -pi/2).
-- This is the contract a 3D renderer rotates the model by; it maps
-- the sign/offset to its own yaw convention once.
function Collision.headingAngle(dir)
  local d = DELTA8[dir]
  if not d then return 0 end
  return (math.atan2 or math.atan)(d[1], -d[2])
end

function Collision.target(cx, cy, dir)
  local d = DELTA8[dir]
  return cx + d[1], cy + d[2]
end

-- HandleLedges matches both tiles and the input direction. The caller
-- checks occupancy and whether the landing is across a map connection.
function Collision.ledgeLanding(map, ledges, x, y, dir)
  if not ledges then return end
  local fx, fy = Collision.target(x,y,dir)
  if not map:inBounds(fx,fy) then return end
  local standing, front = map:cellTile(x,y), map:cellTile(fx,fy)
  for _, ledge in ipairs(ledges) do
    if (ledge.tileset or "OVERWORLD") == map.def.tileset
        and ledge.facing == dir and ledge.input == dir
        and ledge.standingTile == standing and ledge.ledgeTile == front then
      return Collision.target(fx,fy,dir)
    end
  end
end

-- entities: array of anything with cellX/cellY (and optional targetX/targetY
-- while mid-step, so nobody walks into a cell being entered).
-- e.passable entities never block (Yellow's companion Pikachu: the player
-- walks straight through and it re-trails, pikachu_follow.asm).
function Collision.occupied(entities, cx, cy, ignore)
  for _, e in ipairs(entities) do
    if e ~= ignore and not e.passable then
      if (e.cellX == cx and e.cellY == cy) or
         (e.targetX == cx and e.targetY == cy) then
        return e
      end
    end
  end
  return nil
end

-- Tile-pair (elevation) collisions: certain tile pairs can't be crossed
-- in a given tileset (cave/forest ledges).  data set via Collision.load.
local tilePairs = nil

function Collision.load(data)
  tilePairs = data.field and data.field.tilePairs or { land = {}, water = {} }
end

local function pairBlocked(map, mover, sx, sy, tx, ty)
  if not tilePairs then return false end
  local list = mover.surfing and tilePairs.water or tilePairs.land
  if not list or #list == 0 then return false end
  local tileset = map.def.tileset
  local a = map:cellTile(sx, sy)
  local b = map:cellTile(tx, ty)
  for _, p in ipairs(list) do
    if p.tileset == tileset
       and ((p.a == a and p.b == b) or (p.a == b and p.b == a)) then
      return true
    end
  end
  return false
end
Collision.pairBlocked = pairBlocked

local function verdict(map, entities, mover, dir, tx, ty)
  if not map:inBounds(tx, ty) then
    return false, "bounds"
  end
  if not map:isWalkableCell(tx, ty) then
    -- surfers may ride water cells
    if not (mover.surfing and map:isWaterCell(tx, ty)) then
      return false, "tile"
    end
  end
  if pairBlocked(map, mover, mover.cellX, mover.cellY, tx, ty) then
    return false, "tile"
  end
  if Collision.occupied(entities, tx, ty, mover) then
    return false, "entity"
  end
  return true
end

-- the movement.collision chain sees the boolean; a wrapper that flips it
-- rewrites ctx.reason to say why (the engine's own reasons are bounds /
-- tile / entity), so the hook stays a single-value middleware
local function passthrough(allowed) return allowed end

-- Returns true when the mover may step from (cx,cy) toward dir.
-- Out-of-bounds is blocked here; the OverworldController handles map
-- connections and edge warps before asking.  Per-step hot path: with an
-- empty chain this costs one table lookup and no ctx allocation.
-- Diagonal corner rule: the step passes the point shared by the two
-- flank cells.  Both flanks blocked = no squeezing between two solids
-- into a closed pocket ("corner"); exactly one flank blocked = the
-- corner is cut ("recortada" in the log) and the step is allowed, so
-- walking diagonally along a wall or a tree line stays diagonal.
-- Returns cornerCut (bool) or nil, "corner" when both flanks block.
local function cornerVerdict(map, entities, mover, dir)
  local horiz, vert = Collision.components(dir)
  local hx, hy = Collision.target(mover.cellX, mover.cellY, horiz)
  local vx, vy = Collision.target(mover.cellX, mover.cellY, vert)
  local hOk = verdict(map, entities, mover, horiz, hx, hy)
  local vOk = verdict(map, entities, mover, vert, vx, vy)
  if not hOk and not vOk then return nil, "corner" end
  return not (hOk and vOk)
end
Collision.cornerVerdict = cornerVerdict

-- Returns true when the mover may step from (cx,cy) toward dir (a
-- cardinal or a diagonal heading), plus an info table for diagonal
-- steps: { diagonal=true, cornerCut=bool }.  Out-of-bounds is blocked
-- here; the OverworldController handles map connections and edge warps
-- before asking.  Per-step hot path: with an empty hook chain and a
-- cardinal dir this costs one table lookup and no ctx allocation.
function Collision.canMove(map, entities, mover, dir)
  local tx, ty = Collision.target(mover.cellX, mover.cellY, dir)
  local allowed, why = verdict(map, entities, mover, dir, tx, ty)
  local info
  if Collision.isDiagonal(dir) then
    info = { diagonal = true, cornerCut = false }
    if allowed then
      local cut, cornerWhy = cornerVerdict(map, entities, mover, dir)
      if cut == nil then
        allowed, why = false, cornerWhy
      else
        info.cornerCut = cut
      end
    end
  end
  if Runtime.wantsHook("movement.collision") then
    -- dir is the 8-way heading; cardinal is its projection, for mods
    -- written against the four facings.
    local ctx = { map = map, mover = mover, dir = dir,
                  cardinal = Collision.cardinal(dir),
                  diagonal = info ~= nil,
                  cornerCut = info and info.cornerCut or false,
                  fromX = mover.cellX, fromY = mover.cellY,
                  toX = tx, toY = ty, reason = why }
    allowed = Runtime.call("movement.collision", passthrough, allowed, ctx)
    why = ctx.reason
  end
  if allowed then return true, info end
  return false, why
end

return Collision
