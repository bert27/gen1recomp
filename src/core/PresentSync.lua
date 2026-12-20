-- Cross-platform present sync: layered fail-safe for vsync / frame pacing.
--
-- Defense in depth:
--   1. Probe isolation, calibration runs with FrameCap OFF and no FixedStep
--      refresh snap.  Cadence between presents is the signal (Wayland often
--      returns from present() immediately and waits on the next frame).
--   2. Tight classification, stable, panel-aligned cadence only; jitter /
--      unknown rates fail closed.
--   3. Fallback cascade, ungated / failed / abandoned waits force FrameCap
--      immediately; logic never snaps to panel Hz unless sync is confirmed.

local PresentSync = {}
local fixedMemo = nil -- clave de applyFixedStepPeriod (abajo)

local function probe()
  return require("src.core.PresentProbe")
end

function PresentSync.waitBeforePresent()
  probe().waitBeforePresent()
end

function PresentSync.notePresent()
  probe().notePresent()
end

-- True while DISPLAY+vsync still has no gated/ungated verdict.
function PresentSync.probingDisplaySync()
  if probe().gated() ~= nil then return false end
  local FrameCap = require("src.core.FrameCap")
  local VSync = require("src.core.VSync")
  return FrameCap.selected() == FrameCap.DISPLAY and VSync.isOn()
end

-- Software FrameCap is required only after sync has failed (or a bound wait
-- was abandoned).  During probe we deliberately do NOT soft-cap: the
-- calibration must observe the raw swapchain, not our own limiter.
function PresentSync.needsSoftwareCap()
  return probe().needsSoftwareCap() == true
end

function PresentSync.displayNeedsSoftwareCap()
  if not require("src.core.VSync").isOn() then return true end
  return PresentSync.needsSoftwareCap()
end

-- Hardware gating is trusted only after a finished probe says gated and the
-- fallback flag is clear.  Probing or failed → not confirmed.
function PresentSync.displaySyncConfirmed()
  if not require("src.core.VSync").isOn() then return false end
  if PresentSync.needsSoftwareCap() then return false end
  return probe().gated() == true
end

-- True while the probe has no gated/ungated verdict yet, whatever cap
-- mode is selected.  The loop must not software-sleep in this window:
-- calibration grades present cadence, and a limiter sleep phased
-- against vblank manufactures the jitter that fails the probe closed
-- (observed on desktop numeric caps, where only DISPLAY had isolation).
function PresentSync.probing()
  return probe().gated() == nil
end

-- Veredicto escalar para main.lua: status().gated asignaba una tabla
-- por fotograma solo para leer este campo.
function PresentSync.gated()
  return probe().gated()
end

-- True when display sync already gates at or above the numeric cap, so
-- FrameCap sleep adds nothing but phase error.  Requires vsync on and a
-- known panel rate at or below the cap.  While probing (gated == nil)
-- this is also true, for probe isolation: if the verdict comes back
-- ungated, needsSoftwareCap flips and the limiter resumes next frame,
-- so the unpaced window is bounded by the probe length.  Never true on
-- a guessed rate.
function PresentSync.hardwarePacesCap(cap)
  cap = tonumber(cap)
  if not cap or cap <= 0 then return false end
  if not require("src.core.VSync").isOn() then return false end
  if PresentSync.needsSoftwareCap() then return false end
  local gated = probe().gated()
  if gated == false then return false end
  local hz = require("src.core.RefreshRate").hz()
  if not hz or hz <= 0 then return false end
  return cap >= hz
end

-- Vsync cannot be turned on usefully once the probe has failed; the row still
-- allows stepping to OFF.  Warmup does not block the row.
function PresentSync.vsyncEnableBlocked()
  local VSync = require("src.core.VSync")
  if not VSync.isOn() then return false end
  return PresentSync.needsSoftwareCap()
end

function PresentSync.vsyncStepAllowed(mode, dir)
  if not PresentSync.vsyncEnableBlocked() then return true end
  local VSync = require("src.core.VSync")
  return VSync.cycle(mode, dir) == "off"
end

function PresentSync.onDisplayChange()
  probe().onDisplayChange()
end

function PresentSync.reprobe()
  probe().reprobe()
end

function PresentSync.reset()
  fixedMemo = nil
  probe().reset()
end

function PresentSync.status()
  return probe().status()
end

-- FixedStep.refreshPeriod only when display sync is confirmed working.
-- Never during probe, never when FrameCap is the live pacing path (#1958).
function PresentSync.logicRefreshPeriod()
  local FrameCap = require("src.core.FrameCap")
  local VSync = require("src.core.VSync")
  local RefreshRate = require("src.core.RefreshRate")
  local cap = FrameCap.selected()

  if cap == FrameCap.DISPLAY then
    if not VSync.isOn() then return nil end
    if not PresentSync.displaySyncConfirmed() then return nil end
    return RefreshRate.period()
  end

  if not cap or cap <= 0 then return nil end
  -- Numeric cap matching panel Hz may snap; still withhold while a DISPLAY
  -- probe failure forced the software limiter (cap may still read DISPLAY
  -- until main.lua overrides the live sleep budget).
  if PresentSync.needsSoftwareCap() then return nil end

  local hz = RefreshRate.hz()
  if not hz or hz <= 0 then return nil end
  if cap == hz then return 1 / hz end
  -- Cap por encima del panel con vsync: manda el panel y la
  -- cadencia de present es su periodo (cap120 en panel60 presenta
  -- cada 16,7 ms); sin snap la lógica suavizaba el dt y la fase del
  -- acumulador quedaba al borde, con fotogramas de 0 y de 2 pasos.
  if cap > hz and VSync.isOn() then return 1 / hz end
  -- Cap por debajo del panel dividiéndolo exacto (60 en 120, 30 en
  -- 60): la rejilla de plan() presenta cada 1/cap, esa es la
  -- cadencia que la lógica debe snapar. Antes solo cap == hz
  -- snapaba y cap60/panel120 suavizaba: un dt de 33,3 ms repartía
  -- su paso extra tres fotogramas después (1,1,2,1) y el jitter
  -- normal daba fotogramas de 0 y de 2 pasos corriendo.
  if cap < hz and hz % cap == 0 then return 1 / cap end
  return nil
end

-- Memo escalar del camino caliente: applyFixedStepPeriod() corre tras
-- cada present y antes rehacía refresh()+logicRefreshPeriod() enteros
-- (varios require, status() con tabla, hz() con reloj) para asignar el
-- mismo refreshPeriod. Si ninguna entrada cambió, el resultado es el
-- mismo por construcción: cap seleccionado y vivo, vsync, veredicto de
-- la sonda, needsSoftwareCap y hz del panel. Cualquier cambio de
-- opción, foco/resize (re-sondeo: gated pasa a nil) o panel invalida
-- la clave y se recalcula ese mismo fotograma. reset() la limpia.
function PresentSync.applyFixedStepPeriod()
  local FrameCap = require("src.core.FrameCap")
  local VSync = require("src.core.VSync")
  local RefreshRate = require("src.core.RefreshRate")
  local selected = FrameCap.selected()
  local vsyncOn = VSync.isOn()
  local gated = probe().gated()
  local needsCap = PresentSync.needsSoftwareCap()
  local hz = RefreshRate.hz()
  local m = fixedMemo
  if m and m.selected == selected and m.current == FrameCap.current
      and m.vsyncOn == vsyncOn and m.gated == gated
      and m.needsCap == needsCap and m.hz == hz then
    return
  end
  FrameCap.refresh()
  require("src.core.FixedStep").refreshPeriod = PresentSync.logicRefreshPeriod()
  fixedMemo = {
    selected = selected, current = FrameCap.current,
    vsyncOn = vsyncOn, gated = gated, needsCap = needsCap, hz = hz,
  }
end

return PresentSync
