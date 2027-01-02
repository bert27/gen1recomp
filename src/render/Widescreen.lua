-- Utilidades compartidas de pantalla completa y contorno (surround)
-- para Game.lua (Gen 1), Game2.lua (Gen 2) y Renderer.lua.
local Widescreen = {}

-- Busca el estado visible más alto que implemente drawsWidescreen/drawWidescreen.
function Widescreen.findOwner(stack, isVisible)
  local states = stack and stack.states
  if not states then return nil end
  for i = #states, 1, -1 do
    local s = states[i]
    if s and (not isVisible or isVisible(stack, s))
        and s.drawsWidescreen and s:drawsWidescreen()
        and s.drawWidescreen then
      return s
    end
  end
  return nil
end

-- Variante de Game2: resuelve si el estado superior o la base visible pintan widescreen.
function Widescreen.findTopOrBaseOwner(stack, top, base)
  if top and stack and stack:renderVisible(top)
      and top.drawsWidescreen and top:drawsWidescreen()
      and top.drawWidescreen then
    return top
  end
  if base and base.drawsWidescreen and base:drawsWidescreen()
      and base.drawWidescreen then
    return base
  end
  return nil
end

-- Dibuja el propietario widescreen a resolución real aislando el estado gráfico.
function Widescreen.drawOwner(owner, w, h)
  if not (owner and owner.drawWidescreen) then return false end
  love.graphics.push("all")
  love.graphics.origin()
  love.graphics.setScissor()
  love.graphics.setShader()
  owner:drawWidescreen(w, h)
  love.graphics.pop()
  return true
end

-- Localiza el estado más alto que declare surroundColor (y opcionalmente bandas/dibujo/overlay).
function Widescreen.resolveSurround(states)
  for i = #(states or {}), 1, -1 do
    local s = states[i]
    if s and s.surroundColor then
      local okS, sr, sg, sb = pcall(s.surroundColor, s)
      if okS and sr then
        local bands = nil
        if s.surroundBands then
          local okB, b = pcall(s.surroundBands, s)
          if okB and type(b) == "table" then bands = b end
        end
        local drawOwner = (s.surroundDraw or s.surroundOverlay) and s or nil
        return { sr, sg, sb }, bands, drawOwner
      end
    end
  end
  return nil, nil, nil
end

-- Pinta las bandas horizontales del contorno hasta los bordes inferiores de la ventana.
function Widescreen.drawBands(bands, vux, vuy, vuw, vuh, uoy, uvph)
  if not bands then return end
  for _, band in ipairs(bands) do
    local by = uoy + (tonumber(band.y) or 0) / 144 * uvph
    if by < vuy + vuh then
      love.graphics.setColor(band.r or 0, band.g or 0, band.b or 0, 1)
      local top = math.max(by, vuy)
      love.graphics.rectangle("fill", vux, top, vuw, vuy + vuh - top)
    end
  end
end

-- Invoca surroundDraw del propietario de forma segura. Devuelve owner o nil si falla.
function Widescreen.drawSurround(owner, geom)
  if not (owner and owner.surroundDraw) then return owner end
  local ok, err = pcall(owner.surroundDraw, owner, love.graphics, geom)
  love.graphics.setColor(1, 1, 1, 1)
  if not ok then
    print("[surround] dibujo contorno falló: " .. tostring(err))
    return nil
  end
  return owner
end

-- Invoca surroundOverlay del propietario a resolución de ventana. Devuelve owner o nil si falla.
function Widescreen.drawOverlay(owner, geom)
  if not (owner and owner.surroundOverlay) then return owner end
  local ok, err = pcall(owner.surroundOverlay, owner, love.graphics, geom)
  love.graphics.setColor(1, 1, 1, 1)
  love.graphics.setScissor()
  if not ok then
    print("[surround] overlay falló: " .. tostring(err))
    return nil
  end
  return owner
end

return Widescreen
