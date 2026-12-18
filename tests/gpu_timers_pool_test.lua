-- Harness puro: pool de GpuTimers (muestreo 1/10, cabeza
-- atascada descartada contándola, [gpu] con leidas/edad) y
-- rotación de ritmo.log (un proceso cap 30 no pisa la
-- sesión jugada). Ejecutar desde la raíz del fork:
-- lua tests/gpu_timers_pool_test.lua
local root = arg[0]:match("^(.*)/tests/[^/]+$") or "."

local failures, total = 0, 0
local function check(name, cond)
  total = total + 1
  if cond then
    print("ok " .. total .. " - " .. name)
  else
    failures = failures + 1
    print("FAIL " .. total .. " - " .. name)
  end
end

local GpuTimers = assert(loadfile(
  root .. "/src/core/GpuTimers.lua"))()

-- gl falso: counter deja marca creciente; getIv/getUi64
-- devuelven número (costura de tests del módulo). Ojo: el
-- camino FFI real es void+buffer (sección 3); este fake solo
-- no reproduce errores de aridad FFI.
local function glFalso(disponible)
  local reloj = 0
  local marcas = {}
  return {
    ext = false,
    counter = function(id)
      reloj = reloj + 1000000 -- 1 ms por marca
      marcas[id] = reloj
    end,
    getIv = function() return disponible and 1 or 0 end,
    getUi64 = function(id) return marcas[id] or 0 end,
    bufInt = { [0] = 0 },
    bufU64 = { [0] = 0 },
  }
end

local FASES = { "sombras", "terreno", "edificios", "proxy",
  "arboles", "personajes", "hierba", "agua", "update",
  "dibujo", "flush", "subida" }
local function fotograma()
  -- Como en juego: fases secuenciales o anidadas LIFO, nunca
  -- todas abiertas a la vez cerrando en orden de apertura.
  for _, f in ipairs(FASES) do
    GpuTimers.beginPhase(f)
    GpuTimers.endPhase(f)
  end
  GpuTimers.poll()
end

-- 1. Disponible: muestreo 1/10, en 100 fotogramas entran
--    ~10 hornadas x 12 fases y se leen; pool no se agota.
GpuTimers._setDepsForTest({ gl = glFalso(true) })
for _ = 1, 100 do fotograma() end
local st = GpuTimers.stats()
check("muestreo: leidas ~120 (10 hornadas x 12 fases)",
  st.leidas >= 108 and st.leidas <= 132)
check("muestreo: sin descartes por pool lleno",
  st.descartadas == 0 and st.descartadasCabeza == 0)
local linea = GpuTimers.lineaLog()
check("[gpu] trae leidas/polls/edad/ultimoDisponible",
  linea:find("leidasVentana=", 1, true) ~= nil
    and linea:find("pollsVentana=", 1, true) ~= nil
    and linea:find("edadCabeza=", 1, true) ~= nil
    and linea:find("ultimoDisponible=1", 1, true) ~= nil
    and linea:find("muestreo=1/10", 1, true) ~= nil)
check("[gpu] desglose edificios/proxy con ms/f y seg>0",
  linea:find("edificios=%d+%.%d+ms/f%(fotogramas=%d+ seg=%d+")
    ~= nil
    and linea:find("proxy=%d+%.%d+ms/f%(fotogramas=%d+ seg=%d+")
      ~= nil
    and linea:find("sin doble conteo", 1, true) ~= nil)

-- 2. Nunca disponible (el atasco del Mac): la cabeza vieja
--    se descarta contándola, la cola no se bloquea para
--    siempre y leidas=0 queda dicho en el log.
GpuTimers._setDepsForTest({ gl = glFalso(false) })
for _ = 1, 200 do fotograma() end
st = GpuTimers.stats()
check("atasco: leidas=0", st.leidas == 0)
check("atasco: cabeza descartada contándola",
  st.descartadasCabeza > 0)
check("atasco: pendientes acotados (pool no lleno)",
  st.pendientes < 96)
check("atasco: ultimoDisponible crudo = 0",
  st.ultimoDisponible == 0)
linea = GpuTimers.lineaLog()
check("[gpu] atasco discriminante en una línea",
  linea:find("leidasVentana=0", 1, true) ~= nil
    and linea:find("descartadasCabezaVentana=", 1, true) ~= nil
    and linea:find("sin-dato", 1, true) ~= nil)

-- 3. Semántica FFI real (sesión 20261217_122755): getIv y
--    getUi64 son void, escriben en el buffer y no devuelven
--    nada; llamar con menos argumentos es error, como en
--    LuaJIT FFI. El código viejo hacía `b and fn(...) or
--    fn(a, buf)`: fn void devuelve nil, se la llamaba otra
--    vez con 2 argumentos, el pcall tragaba el error y la
--    cabeza nunca constaba disponible (leidas=0,
--    ultimoDisponible=-1, pendientes=27 en el Mac).
local function glFfiVoid(disponibleTras)
  local reloj, marcas, escritasEn = 1000000000000000, {}, {}
  local fotograma = 0
  local gl = { ext = false, bufInt = { [0] = 0 },
    bufU64 = { [0] = 0 } }
  function gl.counter(id)
    reloj = reloj + 1000000
    marcas[id], escritasEn[id] = reloj, fotograma
  end
  function gl.getIv(id, _, buf)
    if buf == nil then
      error("wrong number of arguments for function call")
    end
    buf[0] = (fotograma - (escritasEn[id] or 0))
      >= disponibleTras and 1 or 0
  end
  function gl.getUi64(id, _, buf)
    if buf == nil then
      error("wrong number of arguments for function call")
    end
    buf[0] = marcas[id] or 0
  end
  function gl.avanza() fotograma = fotograma + 1 end
  return gl
end
local function correFfi(disponibleTras, fotogramas)
  local gl = glFfiVoid(disponibleTras)
  GpuTimers._setDepsForTest({ gl = gl })
  for _ = 1, fotogramas do
    for _, f in ipairs(FASES) do
      GpuTimers.beginPhase(f)
      GpuTimers.endPhase(f)
    end
    gl.avanza()
    GpuTimers.poll()
  end
  return GpuTimers.stats()
end
st = correFfi(2, 300)
check("ffi void: leidas>0 con GPU que publica a los 2f",
  st.leidas >= 288)
check("ffi void: ultimoDisponible=1 y sin errores de lectura",
  st.ultimoDisponible == 1 and st.erroresLectura == 0)
check("ffi void: sin descartes de cabeza",
  st.descartadasCabeza == 0)
linea = GpuTimers.lineaLog()
check("ffi void: [gpu] ms/f por fase, sin sin-dato",
  linea:find("sombras=%d+%.%d+ms/f%(fotogramas=%d+ seg=%d+")
    ~= nil
    and linea:find("sin-dato", 1, true) == nil)
st = correFfi(1000000, 300)
check("ffi void nunca disponible: ultimoDisponible=0",
  st.leidas == 0 and st.ultimoDisponible == 0
    and st.erroresLectura == 0)
check("ffi void nunca disponible: cabeza contada, cola acotada",
  st.descartadasCabeza > 0 and st.pendientes <= 36)


-- 3b. Elapsed (Mac: TIMESTAMP bits=0): glBeginQuery/
-- glEndQuery con pila; anidar suspende/reanuda la exterior
-- y cada fase suma tiempo exclusivo, sin perder segmentos
-- ni devolver la misma query dos veces al pool.
local function glElapsed()
  local reloj, activa, duraciones = 0, nil, {}
  local gl = { ext = false, modo = "elapsed",
    bufInt = { [0] = 0 }, bufU64 = { [0] = 0 } }
  function gl.beginQuery(_, id)
    assert(activa == nil, "elapsed anidado sin suspender")
    activa = { id = id, ini = reloj }
  end
  function gl.endQuery()
    assert(activa ~= nil, "endQuery sin beginQuery")
    duraciones[activa.id] = reloj - activa.ini
    activa = nil
  end
  function gl.getIv() return 1 end
  function gl.getUi64(id) return duraciones[id] or 0 end
  function gl.avanza(ms) reloj = reloj + ms * 1000000 end
  return gl
end
local gle = glElapsed()
GpuTimers._setDepsForTest({ gl = gle })
GpuTimers.beginPhase("dibujo") gle.avanza(2)
GpuTimers.beginPhase("sombras") gle.avanza(3)
GpuTimers.endPhase("sombras") gle.avanza(1)
GpuTimers.endPhase("dibujo")
GpuTimers.poll()
st = GpuTimers.stats()
check("elapsed: modo y lecturas de segmentos",
  st.modo == "elapsed" and st.leidas == 3
    and st.descartadas == 0)
check("elapsed: sombras exclusiva 3ms",
  st.fases.sombras ~= nil
    and math.abs(st.fases.sombras.mediaMs - 3) < 0.001)
check("elapsed: dibujo 2+1ms en 2 segmentos = 3ms/f",
  st.fases.dibujo ~= nil and st.fases.dibujo.n == 2
    and math.abs(st.fases.dibujo.mediaMs - 3) < 0.001)
linea = GpuTimers.lineaLog()
check("elapsed: [gpu] nombra modo=elapsed y ms/f reales",
  linea:find("modo=elapsed", 1, true) ~= nil
    and linea:find("sombras=3.00ms/f", 1, true) ~= nil
    and linea:find("edificios=sin-dato", 1, true) ~= nil
    and linea:find("proxy=sin-dato", 1, true) ~= nil)

-- 3c. Timestamp tambien exclusivo: terreno 2ms + edificios
-- 3ms + proxy 1ms + terreno 1ms: sin doble conteo.
-- Y proxy raro: 6ms en 1 de 10 fotogramas muestreados
-- sale 0.60ms/f, no 6ms/f.
local function glTimestampManual()
  local reloj, marcas = 0, {}
  local gl = { ext = false, bufInt = { [0] = 0 },
    bufU64 = { [0] = 0 } }
  function gl.counter(id) marcas[id] = reloj end
  function gl.getIv() return 1 end
  function gl.getUi64(id) return marcas[id] or 0 end
  function gl.avanza(ms) reloj = reloj + ms * 1000000 end
  return gl
end
local glt = glTimestampManual()
GpuTimers._setDepsForTest({ gl = glt })
GpuTimers.beginPhase("terreno") glt.avanza(2)
GpuTimers.beginPhase("edificios") glt.avanza(3)
GpuTimers.beginPhase("proxy") glt.avanza(1)
GpuTimers.endPhase("proxy")
GpuTimers.endPhase("edificios") glt.avanza(1)
GpuTimers.endPhase("terreno")
GpuTimers.poll()
st = GpuTimers.stats()
check("timestamp: terreno exclusivo 2+1=3ms/f",
  st.fases.terreno ~= nil
    and math.abs(st.fases.terreno.mediaMs - 3) < 0.001)
check("timestamp: edificios exclusivo 3ms/f, proxy 1",
  st.fases.edificios ~= nil
    and math.abs(st.fases.edificios.mediaMs - 3) < 0.001
    and st.fases.proxy ~= nil
    and math.abs(st.fases.proxy.mediaMs - 1) < 0.001)
-- 9 fotogramas muestreados mas sin proxy (poll cada 10):
-- denominador ventana 10, proxy 1ms total -> 0.10ms/f.
for _ = 1, 90 do GpuTimers.poll() end
linea = GpuTimers.lineaLog()
check("proxy raro: media por fotograma muestreado",
  linea:find("proxy=0.10ms/f%(fotogramas=10 seg=1") ~= nil)

-- 4. Ritmo: sesión jugada previa se guarda en
--    ritmo-anterior.log; un proceso trivial cap 30 no la
--    pisa después.
package.loaded["src.core.GcSolape"] = {
  reset = function() end,
}
local ficheros = {
  ["logs/ritmo.log"] = "[ritmo] --- arranque ---\n"
    .. "[ritmo] resumen fotogramas=300 modo=panel\n"
    .. "[gpu] estado=disponible sombras=1.00ms(n=3)\n",
}
love = { filesystem = {
  createDirectory = function() end,
  read = function(path) return ficheros[path] end,
  write = function(path, contenido)
    ficheros[path] = contenido
    return true
  end,
  append = function(path, contenido)
    ficheros[path] = (ficheros[path] or "") .. contenido
    return true
  end,
} }
local FramePacing = assert(loadfile(
  root .. "/src/core/FramePacing.lua"))()
FramePacing.plan({ paced = true, cap = 30, hz = 60,
  now = 0, presentEnd = 0, visible = true })
check("ritmo: sesión jugada guardada en anterior",
  ficheros["logs/ritmo-anterior.log"] ~= nil
    and ficheros["logs/ritmo-anterior.log"]
      :find("[gpu]", 1, true) ~= nil)
check("ritmo: marcador nombra el anterior guardado",
  ficheros["logs/ritmo.log"]
    :find("ritmo-anterior.log", 1, true) ~= nil)
-- Segundo proceso trivial: su ritmo.log (2 líneas cap 30)
-- no debe pisar el anterior jugada.
FramePacing.reset()
FramePacing.plan({ paced = true, cap = 30, hz = 60,
  now = 0, presentEnd = 0, visible = true })
check("ritmo: proceso trivial no pisa el anterior",
  ficheros["logs/ritmo-anterior.log"]
    :find("[gpu]", 1, true) ~= nil)

if failures > 0 then
  print(failures .. " fallos de " .. total)
  os.exit(1)
end
print("todo OK (" .. total .. " comprobaciones)")
