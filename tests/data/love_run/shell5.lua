function love.run()
  _G.POKEPORT_LOOP_RESTART = true
  if love.load then love.load(love.arg.parseGameArguments(arg), arg) end

  -- don't let love.load's cost land in the first frame's dt
  if love.timer then love.timer.step() end

  local FrameCap = require("src.core.FrameCap")
  _G.POKEPORT_LOOP_PANEL_SYNC = true
  FrameCap.bootPanelSync()
  local RefreshRate = require("src.core.RefreshRate")
  local FixedStep = require("src.core.FixedStep")
  local VSync = require("src.core.VSync")
  local PresentSync = require("src.core.PresentSync")
  local FramePacing = require("src.core.FramePacing")
  local paced = pacingEnabled()
  -- Tablas de opciones reutilizadas: plan()/slack() solo leen campos
  -- (plan anota motivoPanel, que se limpia cada fotograma), así que no
  -- hace falta asignar dos tablas por fotograma para el ritmo.
  local planOpts, slackOpts = {}, {}
  local dt = 0
  local idleFor = 0
  local SLEEP_FLOOR = 0.001
  -- Sleep until deadline with one or two kernel waits, not 1 ms polling.
  local function sleepUntilFrame(deadline)
    while true do
      local remaining = deadline - love.timer.getTime()
      if remaining <= SLEEP_FLOOR then break end
      if remaining > 0.004 then
        love.timer.sleep(remaining - 0.002)
      else
        love.timer.sleep(remaining)
      end
    end
  end
  local WAKE = {
    keypressed = true, keyreleased = true, textinput = true,
    mousepressed = true, mousereleased = true, mousemoved = true,
    wheelmoved = true, touchpressed = true, touchreleased = true,
    touchmoved = true, joystickpressed = true, joystickreleased = true,
    joystickhat = true, gamepadpressed = true, gamepadreleased = true,
    joystickadded = true, joystickremoved = true, filedropped = true,
    directorydropped = true, focus = true, visible = true, resize = true,
  }

  return function()
    -- process events
    if love.event then
      love.event.pump()
      for name, a, b, c, d, e, f in love.event.poll() do
        if name == "quit" then
          if not love.quit or not love.quit() then
            -- Android keeps the process and its task alive after LOVE's own
            -- teardown, so the relaunched task re-enters an activity whose
            -- native main already returned; end the process outright once the
            -- love.quit hook has run (#339)
            if a ~= "restart" and love.system and love.system.getOS() == "Android" then
              os.exit(a or 0)
            end
            return a or 0
          end
        end
        if WAKE[name] then
          idleFor = 0
        elseif name == "joystickaxis" and type(c) == "number" and math.abs(c) > 0.5 then
          idleFor = 0
        end
        if name == "focus" and a then
          PresentSync.onDisplayChange()
        elseif name == "resize" then
          PresentSync.onDisplayChange()
        end
        love.handlers[name](a, b, c, d, e, f)
      end
    end

    -- update dt
    if love.timer then dt = love.timer.step() end
    idleFor = idleFor + dt
    RefreshRate.sample(dt)

    checkEmergencyQuit(dt)

    -- call update and draw
    local workStart = love.timer and love.timer.getTime() or nil
    if love.update then love.update(dt) end

    local visible = not (love.window and love.window.isVisible)
      or love.window.isVisible()
    local focused = not (love.window and love.window.hasFocus)
      or love.window.hasFocus()
    local cap = FrameCap.current
    if not visible then
      cap = 10
    elseif Importer and (not focused or idleFor > 30) then
      cap = 15
    else
      local idleCap = idlePresentationCap(idleFor)
      if idleCap then cap = idleCap end
    end
    if cap == FrameCap.DISPLAY and not VSync.isOn() then
      cap = FrameCap.DEFAULT
    elseif cap == FrameCap.DISPLAY and PresentSync.needsSoftwareCap() then
      -- Fallback cascade: probe failed / wait abandoned / sync non-
      -- deterministic → FrameCap is the live pacing path on every OS.
      -- (During an active probe we intentionally leave DISPLAY uncapped so
      -- calibration is not grading our own limiter.)
      cap = FrameCap.DEFAULT
    end

    local presentEnd = nil
    if visible and love.graphics and love.graphics.isActive() then
      love.graphics.origin()
      love.graphics.clear(love.graphics.getBackgroundColor())
      if love.draw then love.draw() end
      if workStart and love.timer then
        FramePacing.noteWork(love.timer.getTime() - workStart)
      end
      PresentSync.waitBeforePresent()
      love.graphics.present()
      PresentSync.notePresent()
      if love.timer then presentEnd = love.timer.getTime() end
    end

    PresentSync.applyFixedStepPeriod()

    if love.timer then
      if not paced then
        love.timer.sleep(0.001)
      else
        -- FramePacing owns the decision (src/core/FramePacing.lua):
        -- panel-paced frames sleep zero -- present() is the pacer and
        -- the old unconditional 1 ms here started every frame 1 ms
        -- into its budget; software-paced frames sleep only until the
        -- next present is due, anchored to this present's return, not
        -- to a carried deadline phased against vblank.  The bounded
        -- GC slice runs inside that slack (or the panel period's
        -- unused part) before any remaining sleep.
        local hz = RefreshRate.hz()
        planOpts.paced, planOpts.visible = paced, visible
        planOpts.cap, planOpts.hz = cap, hz
        planOpts.vsyncOn = VSync.isOn()
        planOpts.gated = PresentSync.gated()
        planOpts.now = love.timer.getTime()
        planOpts.presentEnd = presentEnd
        planOpts.motivoPanel = nil
        local sleep, mode = FramePacing.plan(planOpts)
        if mode == "legacy" then
          -- POKEPORT_FRAME_PACING=0: pre-shell-4 behaviour, verbatim
          -- enough to bisect pacing regressions in the field.
          if cap ~= FrameCap.DISPLAY
              and not PresentSync.hardwarePacesCap(cap) then
            sleepUntilFrame(love.timer.getTime() + 1 / cap)
          else
            love.timer.sleep(0.001)
          end
        else
          local wakeAt = sleep and sleep > 0
            and (love.timer.getTime() + sleep) or nil
          slackOpts.sleep, slackOpts.cap, slackOpts.hz = sleep, cap, hz
          local slack = FramePacing.slack(slackOpts)
          FramePacing.gcStep(slack, {
            -- Presupuesto que manda (cap o panel, el mayor), no
            -- solo el periodo del panel: cap60/panel120 con dt
            -- normal de 16,7 ms no ha perdido ningún fotograma.
            missedFrame = FramePacing.missedFrame(dt, cap, hz),
          })
          if wakeAt then sleepUntilFrame(wakeAt) end
        end
      end
    end
  end
end
