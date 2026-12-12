-- Opt-in native draw batching for image/quad runs.
--
-- Scope, deliberately narrow: consecutive draws of the SAME image (or
-- quads of it) under one shader/blend/canvas state coalesce into one
-- love.graphics SpriteBatch submission.  That is the only coalescing
-- that is safe without changing what callers see: order inside the run
-- is preserved, state is captured at begin() and restored at flush(),
-- and nothing is reordered across a flush.
--
-- What this does NOT do, on purpose: intercept love.graphics.draw
-- generically.  The heavy draw counts measured in the 3D mods
-- (~290/frame: terrain ~89, characters ~137) are meshes whose shader
-- uniforms (bone matrices, per-part transforms) differ per draw;
-- deferring and merging those from the engine would need per-draw
-- uniform snapshots and would reorder depth/painter order, breaking
-- mod API expectations for at most ~1 ms of CPU submission.  Mesh
-- batching stays with the mods that own the geometry (they already
-- merge terrain/trees); this module is the engine-side tool for the
-- image/quad runs the engine and future mod code can adopt explicitly.
-- Nothing calls it yet, so adopting it is a deliberate, reviewable
-- change at each call site -- no sandbox or API surface changes.
--
-- Usage:
--   local batch = DrawBatch.new(image, 256)
--   batch:begin()            -- captures shader/blend/canvas/color
--   batch:add(quad, x, y, r, sx, sy, ox, oy)
--   batch:flush()            -- one draw, state restored
-- add() past capacity flushes and restarts automatically.
-- Every love call is pcall-guarded: headless/stub graphics degrade to
-- counting submissions instead of raising in the frame path.

local DrawBatch = {}
DrawBatch.__index = DrawBatch

local function graphics()
  return love and love.graphics or nil
end

function DrawBatch.new(image, capacity)
  local self = setmetatable({}, DrawBatch)
  self.image = image
  self.capacity = math.max(1, math.floor(tonumber(capacity) or 256))
  self.count = 0
  self.submissions = 0 -- flushes that actually drew
  self.added = 0
  self.state = nil
  local g = graphics()
  if g and g.newSpriteBatch and image then
    local ok, batch = pcall(g.newSpriteBatch, image, self.capacity, "dynamic")
    if ok then self.batch = batch end
  end
  return self
end

local function captureState(g)
  local state = {}
  if g.getShader then
    local ok, shader = pcall(g.getShader)
    if ok then state.shader = shader end
  end
  if g.getBlendMode then
    local ok, mode, alpha = pcall(g.getBlendMode)
    if ok then state.blend, state.blendAlpha = mode, alpha end
  end
  if g.getCanvas then
    local ok, canvas = pcall(g.getCanvas)
    if ok then state.canvas = canvas end
  end
  if g.getColor then
    local ok, r, gg, b, a = pcall(g.getColor)
    if ok then state.color = { r, gg, b, a } end
  end
  return state
end

local function restoreState(g, state)
  if not state then return end
  if g.setShader then pcall(g.setShader, state.shader) end
  if g.setBlendMode and state.blend then
    pcall(g.setBlendMode, state.blend, state.blendAlpha)
  end
  if g.setCanvas then pcall(g.setCanvas, state.canvas) end
  if g.setColor and state.color then
    pcall(g.setColor, state.color[1], state.color[2],
      state.color[3], state.color[4])
  end
end

function DrawBatch:begin()
  local g = graphics()
  self.state = g and captureState(g) or nil
  self.count = 0
  if self.batch and self.batch.clear then pcall(self.batch.clear, self.batch) end
  return self
end

-- quad may be nil (whole image).  Transform args mirror
-- love.graphics.draw / SpriteBatch:add.
function DrawBatch:add(quad, x, y, r, sx, sy, ox, oy)
  if self.count >= self.capacity then
    self:flush()
    self:begin()
  end
  self.count = self.count + 1
  self.added = self.added + 1
  if self.batch and self.batch.add then
    if quad then
      pcall(self.batch.add, self.batch, quad, x, y, r, sx, sy, ox, oy)
    else
      pcall(self.batch.add, self.batch, x, y, r, sx, sy, ox, oy)
    end
  end
  return self
end

function DrawBatch:flush()
  local g = graphics()
  if self.count > 0 and g and g.draw and self.batch then
    restoreState(g, self.state)
    local ok = pcall(g.draw, self.batch)
    if ok then self.submissions = self.submissions + 1 end
  end
  self.count = 0
  self.state = nil
  if self.batch and self.batch.clear then pcall(self.batch.clear, self.batch) end
  return self
end

return DrawBatch
