-- Contabilidad de ventana de lotes de dibujo (DrawBatch.lua).
-- ============================================================================
-- Ejecuciones y ms separados por via (nativo/Lua): la via de la
-- ultima ejecucion ocultaba la mezcla dentro de la ventana y el
-- motivo de sesion se repetia en ventanas limpias. Aqui viven los
-- totales, el reloj, la causa saneada de los pcall y la linea de
-- ventana; DrawBatch solo incrementa contadores al ejecutar.
-- ============================================================================

local WindowStats = {}
local logPrev = nil

function WindowStats.nuevo()
  return { executes = 0, draws = 0, coalesced = 0, binds = 0,
    modelSends = 0, fallbacks = 0, lastError = nil, lastVia = nil,
    lastReason = nil, ejecNativo = 0, ejecLua = 0, msNativo = 0,
    msLua = 0, fallosNativos = 0, sinPacked = 0, errores = 0,
    erroresPcall = 0, ultimoErrorPcall = nil }
end

-- Causa de un pcall en una sola linea (sin espacios ni saltos).
function WindowStats.causa(err)
  return tostring(err):gsub("%s+", "_"):sub(1, 80)
end

-- Cuenta el error pcall y devuelve su causa saneada para el
-- motivo inmediato; el conteo sale en el resumen de ventana.
function WindowStats.anotaPcall(totals, err)
  totals.erroresPcall = totals.erroresPcall + 1
  totals.ultimoErrorPcall = WindowStats.causa(err)
  return totals.ultimoErrorPcall
end

function WindowStats.relojMs(deps)
  if deps and deps.clock then return deps.clock() * 1000 end
  if love and love.timer and love.timer.getTime then
    return love.timer.getTime() * 1000
  end
  return os and os.clock and os.clock() * 1000 or 0
end

function WindowStats.snapshot(totals, nBatches, nEntries)
  return { batches = nBatches, entries = nEntries,
    executes = totals.executes, draws = totals.draws,
    coalesced = totals.coalesced, binds = totals.binds,
    modelSends = totals.modelSends, fallbacks = totals.fallbacks,
    lastError = totals.lastError, lastVia = totals.lastVia,
    lastReason = totals.lastReason, ejecNativo = totals.ejecNativo,
    ejecLua = totals.ejecLua, msNativo = totals.msNativo,
    msLua = totals.msLua, fallosNativos = totals.fallosNativos,
    sinPacked = totals.sinPacked, errores = totals.errores,
    erroresPcall = totals.erroresPcall,
    ultimoErrorPcall = totals.ultimoErrorPcall }
end

function WindowStats.resetLog() logPrev = nil end

--- Linea de ventana (deltas): via=mixta si corrieron las dos,
--- ms por via, y motivo/error solo si hubo caida o error EN
--- esta ventana, no arrastrados de sesion.
function WindowStats.logLine(totals, nBatches, nEntries)
  local st = WindowStats.snapshot(totals, nBatches, nEntries)
  local prev = logPrev or WindowStats.nuevo()
  logPrev = {}
  for k, v in pairs(totals) do logPrev[k] = v end
  local function d(k) return (st[k] or 0) - (prev[k] or 0) end
  local nN, nL = d("ejecNativo"), d("ejecLua")
  local via = "sin-ejecutar-en-ventana"
  if nN > 0 and nL > 0 then via = "mixta"
  elseif nN > 0 then via = "nativo"
  elseif nL > 0 then via = "lua" end
  local linea = string.format("[lotes-dibujo] via=%s lotes=%d"
    .. " entradas=%d ejecucionesVentana=%d"
    .. " ejecNativoVentana=%d ejecLuaVentana=%d"
    .. " msNativoVentana=%.2f msLuaVentana=%.2f"
    .. " drawsVentana=%d fusionadosVentana=%d bindsVentana=%d"
    .. " modelosVentana=%d fallbacksVentana=%d"
    .. " fallosNativosVentana=%d sinPackedVentana=%d"
    .. " erroresVentana=%d erroresPcallVentana=%d"
    .. " ejecucionesSesion=%d drawsSesion=%d",
    via, st.batches, st.entries, d("executes"), nN, nL,
    d("msNativo"), d("msLua"), d("draws"), d("coalesced"),
    d("binds"), d("modelSends"), d("fallbacks"),
    d("fallosNativos"), d("sinPacked"), d("errores"),
    d("erroresPcall"), st.executes, st.draws)
  if (nL > 0 or d("fallbacks") > 0) and st.lastReason then
    linea = linea .. " motivo=" .. st.lastReason
  end
  if d("errores") > 0 and st.lastError then
    linea = linea .. " ultimoError=" .. st.lastError
  end
  if d("erroresPcall") > 0 and st.ultimoErrorPcall then
    linea = linea .. " ultimoErrorPcall=" .. st.ultimoErrorPcall
  end
  return linea
end

return WindowStats
