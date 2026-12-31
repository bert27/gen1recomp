-- Temporizadores GPU por fase con lectura diferida (2026-12-16
-- 10:56, Pallet quieto: CPU 9,8-10,7 ms, dibujo 6,4-8,0,
-- cuadro 18,7-19,7, present 7,2-8,9; el pico migra de fase
-- con conteos idénticos: espera de cola GPU sin medir).
-- Sesión 20261218_105955 (Mac M4): GL_QUERY_COUNTER_BITS de
-- GL_TIMESTAMP = 0, latcheado sin medir. El driver OpenGL de
-- Apple no da marcas absolutas pero sí GL_TIME_ELAPSED
-- (glBeginQuery/glEndQuery): si TIMESTAMP bits=0 se cambia a
-- elapsed, misma lectura diferida.
-- [falsos-verdes] Rotacion (present-gpu 3.1): en cada
-- fotograma muestreado solo se abre la query de UNA fase,
-- rotando por ORDEN_LOG; las demas begin/end mantienen la
-- pila sin query. Antes ~10 queries elapsed anidadas con
-- suspender/reanudar sumaban el doble del intervalo en este
-- driver (141922): el span carga huecos de envio/cola y la
-- atribucion migraba de fase. Con una sola query activa el
-- span de la fase del turno no compite con las demas marcas.
-- Cuando el turno es personajes se emite antes una sonda
-- vacia (personajes-vacio, begin/end sin draws): si marca
-- >1 ms, el span carga backlog de entrada, no draws.
-- La media divide por fotogramasMuestreados/#ORDEN_LOG (cada
-- fase tiene turno 1 de cada 12 muestreados), no por todos
-- los muestreados, que la infravaloraria 12 veces.
-- Marcas GL_TIMESTAMP (glQueryCounter) al entrar/salir de cada
-- segmento: el resultado se lee SOLO con
-- GL_QUERY_RESULT_AVAILABLE, en poll() tras present; leer sin
-- estar listo sincronizaría CPU/GPU y crearía el tirón medido.
-- Mide el span GPU entre marcas: span de dibujo >> dibujo CPU
-- = cola llena, manda GPU; span ~= CPU y present grande =
-- vblank/compositor. Símbolos vía SDL_GL_GetProcAddress, core
-- o EXT (GLES, descarte por GL_GPU_DISJOINT_EXT). Sin símbolos
-- o POKEPORT_GPU_TIMERS=0: no-disponible en [gpu], coste cero.
-- Pool/fases acotados: descartadas cuenta lo que no cupo.
-- Sesión 20261217_122755: leidas=0 y ultimoDisponible=-1 en
-- 36 líneas. Causa: leerInt usaba `b and fn(...) or fn(a,buf)`;
-- la fn FFI void devuelve nil, así que se la llamaba otra vez
-- con 2 argumentos, FFI daba error, el pcall lo tragaba y la
-- cabeza nunca constaba disponible. El fake de test devolvía
-- número y no lo reproducía; ahora erroresLectura lo nombra.
local GpuTimers = {}
local GL_TIMESTAMP, GL_QUERY_RESULT = 0x8E28, 0x8866
local GL_QUERY_RESULT_AVAILABLE, GL_GPU_DISJOINT = 0x8867, 0x8FBB
local GL_QUERY_COUNTER_BITS = 0x8864
local GL_TIME_ELAPSED = 0x88BF
local POOL_QUERIES = 384 -- segmentos edificios/proxy incluidos
-- MAX_POLL acota las lecturas por poll() tras present: una
-- hornada muestreada son ~20 segmentos; 128 solo se alcanzaba
-- al descartar una cabeza atascada y leer todo el atraso de
-- golpe en el fotograma que ya va tarde. 32 reparte el atraso
-- entre polls (el log se retrasa un fotograma, nada visible).
local MAX_FASES, MAX_POLL, REINTENTOS_MAX = 16, 32, 12
-- Orden fijo del desglose en [gpu]: las seis fases que el jugador
-- pide ver siempre (sin-dato si no corrieron en la ventana),
-- luego el resto registrado en su orden de llegada.
local ORDEN_LOG = { "sombras", "terreno", "edificios",
  "proxy", "arboles", "personajes", "hierba", "agua",
  "update", "dibujo", "flush", "subida" }
local EN_ORDEN_LOG = {}
for _, n in ipairs(ORDEN_LOG) do EN_ORDEN_LOG[n] = true end
-- Muestreo 1/10 + descarte de cabeza atascada: a ~10
-- fases/fotograma el pool de 96 pares se agotaba en ~10
-- fotogramas y poll() se detenía en la primera query no
-- disponible (sesión 17:02: pendientes=96, descartadas=
-- 1296, cero leídas en 300 fotogramas). Muestreando 1/10
-- no se agota; una cabeza >30 fotogramas sin disponible
-- se descarta contándola (descartadasCabeza).
local MUESTREO_CADA = 10
-- Reintentos espaciados por fotograma: antes beginPhase llamaba
-- a inicializar() en cada fase ANTES del filtro 1/10 y los 12
-- intentos se quemaban en pocos fotogramas si el contexto GL
-- aun no existia; latcheado toda la sesion con motivo rancio.
local REINTENTO_CADA_FOTOGRAMAS = 30
local CABEZA_MAX_FOTOGRAMAS = 30
local deps, estado = nil, nil -- deps: costura de tests
local function nuevoEstado()
  return {
    listo = false, motivo = "sin inicializar", ext = false,
    gl = nil, ffi = nil, intentos = 0, pollDesdeIntento = 0,
    ultimoIntentoFotograma = nil, latcheado = false,
    pool = {}, pendientes = {}, cabeza = 1,
    fases = {}, orden = {}, -- nombre -> ventana {suma,n,max}
    fotogramasMuestreadosVentana = 0,
    descartadas = 0, disjuntas = 0, leidas = 0,
    fotograma = 0, polls = 0, descartadasCabeza = 0,
    erroresLectura = 0, ultimoErrorLectura = nil,
    bitsContador = nil, marcasCero = 0, marcasPositivas = 0,
    modo = nil, bitsElapsed = nil, pila = {}, -- elapsed
    emptyProbes = 0,
    ultimoDisponible = -1, -- crudo de la última cabeza (-1: sin leer)
  }
end
estado = nuevoEstado()
function GpuTimers.reset()
  local gl, ffi, pool = estado.gl, estado.ffi, estado.pool
  local intentos, latcheado, motivoPrevio =
    estado.intentos, estado.latcheado, estado.motivo
  local ultimoIntento = estado.ultimoIntentoFotograma
  -- Las queries pendientes/abiertas vuelven al pool: sin esto
  -- cada reset encogía el pool hasta agotar las marcas.
  for i = estado.cabeza, #estado.pendientes do
    pool[#pool + 1] = estado.pendientes[i].ini
    if not estado.pendientes[i].elapsed then
      pool[#pool + 1] = estado.pendientes[i].fin
    end
  end
  for _, e in ipairs(estado.pila) do
    if e.id then
      -- Query elapsed ACTIVA: sin endQuery el id no puede volver
      -- al pool (beginQuery con el mismo target/id daria
      -- GL_INVALID_OPERATION y la fase quedaria sin medir). Si
      -- ni cerrar se puede, el id se descarta, no se recicla.
      if estado.gl and estado.gl.endQuery
          and pcall(estado.gl.endQuery, GL_TIME_ELAPSED) then
        pool[#pool + 1] = e.id
      end
    end
    if e.ini then pool[#pool + 1] = e.ini end
  end
  local modo, bitsC, bitsE =
    estado.modo, estado.bitsContador, estado.bitsElapsed
  estado = nuevoEstado()
  estado.gl, estado.ffi, estado.pool = gl, ffi, pool
  estado.intentos, estado.latcheado = intentos, latcheado
  estado.ultimoIntentoFotograma = ultimoIntento
  estado.modo, estado.bitsContador, estado.bitsElapsed =
    modo, bitsC, bitsE
  if gl then estado.listo, estado.motivo = true, "disponible"
  elseif intentos > 0 then estado.motivo = motivoPrevio end
end
local function apagado()
  if deps and deps.apagado ~= nil then return deps.apagado end
  local v = os.getenv and os.getenv("POKEPORT_GPU_TIMERS")
  return v == "0"
end
-- Carga FFI + símbolos GL (reintentos si aún no hay contexto).
local function inicializar()
  if estado.listo then return true end
  if apagado() then
    estado.motivo = "apagado por POKEPORT_GPU_TIMERS=0"
    return false
  end
  if deps and deps.gl then
    estado.gl, estado.ext = deps.gl, deps.gl.ext == true
    estado.modo = deps.gl.modo or "timestamp"
    for i = POOL_QUERIES, 1, -1 do estado.pool[i] = i end
    estado.listo, estado.motivo = true, "disponible (inyectado)"
    return true
  end
  if estado.intentos >= REINTENTOS_MAX then
    estado.latcheado = true
    return false
  end
  -- Puerta de espaciado: available()/lineaLog()/beginPhase no
  -- queman intentos; solo se consume uno cada 30 fotogramas.
  if estado.ultimoIntentoFotograma ~= nil
      and (estado.fotograma - estado.ultimoIntentoFotograma)
        < REINTENTO_CADA_FOTOGRAMAS then
    return false
  end
  estado.ultimoIntentoFotograma = estado.fotograma
  estado.intentos = estado.intentos + 1
  local okFfi, ffi = pcall(require, "ffi")
  if not okFfi then
    estado.motivo = "sin FFI en este runtime"
    estado.intentos, estado.latcheado = REINTENTOS_MAX, true
    return false
  end
  estado.ffi = ffi
  pcall(ffi.cdef, "void *SDL_GL_GetProcAddress(const char *proc);")
  local sdl = nil
  local okLoad, lib = pcall(ffi.load, "SDL2")
  if okLoad then sdl = lib end
  if not sdl then
    local okSym = pcall(function() return ffi.C.SDL_GL_GetProcAddress end)
    if okSym then sdl = ffi.C end
  end
  if not sdl then
    estado.motivo = "SDL2 no cargable para SDL_GL_GetProcAddress"
    return false
  end
  local function simbolo(nombre, firma)
    local ok, p = pcall(sdl.SDL_GL_GetProcAddress, nombre)
    if not ok or p == nil or p == ffi.NULL then return nil end
    local okCast, fn = pcall(ffi.cast, firma, p)
    return okCast and fn or nil
  end
  local function juego(sufijo)
    return {
      gen = simbolo("glGenQueries" .. sufijo, "void (*)(int, unsigned int *)"),
      counter = simbolo("glQueryCounter" .. sufijo,
        "void (*)(unsigned int, unsigned int)"),
      getIv = simbolo("glGetQueryObjectiv" .. sufijo,
        "void (*)(unsigned int, unsigned int, int *)"),
      getUi64 = simbolo("glGetQueryObjectui64v" .. sufijo,
        "void (*)(unsigned int, unsigned int, unsigned long long *)"),
      getIntegerv = simbolo("glGetIntegerv", "void (*)(unsigned int, int *)"),
      getQueryiv = simbolo("glGetQueryiv" .. sufijo,
        "void (*)(unsigned int, unsigned int, int *)"),
      beginQuery = simbolo("glBeginQuery" .. sufijo,
        "void (*)(unsigned int, unsigned int)"),
      endQuery = simbolo("glEndQuery" .. sufijo,
        "void (*)(unsigned int)"),
    }
  end
  local function usable(g)
    return g.gen and g.getIv and g.getUi64
      and (g.counter or (g.beginQuery and g.endQuery))
  end
  local gl = juego("")
  local ext = false
  if not usable(gl) then gl, ext = juego("EXT"), true end
  if not usable(gl) then
    estado.motivo = "sin glQueryCounter ni glBeginQuery/"
      .. "glEndQuery (ni core ni EXT): driver sin "
      .. "temporizadores GPU"
    return false
  end
  -- Buffers de lectura reutilizados: cero asignación por poll.
  gl.bufId = ffi.new("unsigned int[?]", POOL_QUERIES)
  gl.bufInt = ffi.new("int[1]")
  gl.bufU64 = ffi.new("unsigned long long[1]")
  local okGen = pcall(gl.gen, POOL_QUERIES, gl.bufId)
  if not okGen or gl.bufId[0] == 0 then
    estado.motivo = "glGenQueries no devolvió queries "
      .. "(¿contexto GL aún sin crear?)"
    return false
  end
  for i = POOL_QUERIES - 1, 0, -1 do
    estado.pool[#estado.pool + 1] = tonumber(gl.bufId[i])
  end
  -- Bits por target: TIMESTAMP manda si tiene bits; con 0
  -- (Mac) se prueba TIME_ELAPSED antes de rendirse. Sin
  -- simbolo de bits no se inventa: se asume TIMESTAMP y la
  -- ventana sin-medir de lineaLog cubre el caso.
  local function bitsDe(target)
    if not gl.getQueryiv then return nil end
    local ok, bits = pcall(function()
      gl.getQueryiv(target, GL_QUERY_COUNTER_BITS, gl.bufInt)
      return tonumber(gl.bufInt[0])
    end)
    return (ok and bits) or nil
  end
  estado.bitsContador = bitsDe(GL_TIMESTAMP)
  estado.bitsElapsed = bitsDe(GL_TIME_ELAPSED)
  local envVal = os and os.getenv and os.getenv("POKEPORT_GPU_TIMERS")
  local permitirElapsed = (envVal == "1" or envVal == "elapsed")
  if gl.counter and estado.bitsContador ~= 0 then
    estado.modo = "timestamp"
  elseif permitirElapsed and gl.beginQuery and gl.endQuery
      and estado.bitsElapsed ~= 0 then
    estado.modo = "elapsed"
  else
    if gl.beginQuery and gl.endQuery and estado.bitsElapsed ~= 0 then
      estado.motivo = "GL_TIME_ELAPSED desactivado por defecto "
        .. "(TIMESTAMP bits=0; provoca pausas de 90-200ms en macOS; "
        .. "usa POKEPORT_GPU_TIMERS=1 para activarlo)"
    else
      estado.motivo = "driver sin bits de contador GPU "
        .. "(TIMESTAMP bits=" .. tostring(estado.bitsContador)
        .. " TIME_ELAPSED bits=" .. tostring(estado.bitsElapsed)
        .. ": ni marcas ni elapsed, no se mide)"
    end
    estado.latcheado = true
    estado.intentos = REINTENTOS_MAX
    return false
  end
  estado.gl, estado.ext = gl, ext
  estado.listo = true
  estado.motivo = "disponible modo=" .. estado.modo
    .. (ext and " (EXT_disjoint_timer_query)" or "")
    .. (estado.modo == "elapsed"
      and " (TIMESTAMP bits=0 en este driver)" or "")
  return true
end
local function nombreValido(n)
  return type(n) == "string" and #n >= 1 and #n <= 32
    and n:match("^[%w_%-]+$") ~= nil
end
local function faseDe(nombre)
  local f = estado.fases[nombre]
  if f then return f end
  if #estado.orden >= MAX_FASES then return nil end
  f = { suma = 0, n = 0, max = 0, ceros = 0,
    fotogramas = 0, ultimoFotograma = nil }
  estado.fases[nombre] = f
  estado.orden[#estado.orden + 1] = nombre
  return f
end
-- Toma una query del pool y deja la marca; nil si no hay.
local function marca()
  local id = table.remove(estado.pool)
  if not id then return nil end
  if not pcall(estado.gl.counter, id, GL_TIMESTAMP) then
    estado.pool[#estado.pool + 1] = id
    return nil
  end
  return id
end
-- Cierra el segmento activo de la cima y lo encola como
-- pendiente. Elapsed: una query (ini=fin=id). Timestamp: par
-- ini/fin. La fase exterior queda suspendida sin segmento
-- abierto mientras corre la interior: tiempo exclusivo.
local function cierraSegmento()
  local cima = estado.pila[#estado.pila]
  if not cima or cima.noQuery then return end
  if estado.modo == "elapsed" then
    if not cima.id then return end
    local id = cima.id
    cima.id = nil
    if not pcall(estado.gl.endQuery, GL_TIME_ELAPSED) then
      -- La query sigue activa: reciclar su id romperia el
      -- siguiente beginQuery. Se descarta el id (pool -1) y se
      -- cuenta; nunca se reusa una query sin cerrar.
      estado.descartadas = estado.descartadas + 1
      return
    end
    estado.pendientes[#estado.pendientes + 1] =
      { nombre = cima.nombre, ini = id, fin = id,
        elapsed = true, fotograma = estado.fotograma }
    return
  end
  if not cima.ini then return end
  local ini = cima.ini
  cima.ini = nil
  local fin = marca()
  if not fin then
    estado.pool[#estado.pool + 1] = ini
    estado.descartadas = estado.descartadas + 1
    return
  end
  estado.pendientes[#estado.pendientes + 1] =
    { nombre = cima.nombre, ini = ini, fin = fin,
      fotograma = estado.fotograma }
end
local function abreSegmento()
  local cima = estado.pila[#estado.pila]
  if not cima or cima.noQuery or cima.id or cima.ini then return end
  if estado.modo == "elapsed" then
    local id = table.remove(estado.pool)
    if not id then
      estado.descartadas = estado.descartadas + 1
      return
    end
    if not pcall(estado.gl.beginQuery, GL_TIME_ELAPSED, id) then
      estado.pool[#estado.pool + 1] = id
      estado.descartadas = estado.descartadas + 1
      return
    end
    cima.id = id
    return
  end
  cima.ini = marca()
  if not cima.ini then
    estado.descartadas = estado.descartadas + 1
  end
end
-- Fase con turno en este fotograma muestreado.
local function phaseOfTurn()
  local idx = math.floor(estado.fotograma / MUESTREO_CADA)
    % #ORDEN_LOG + 1
  return ORDEN_LOG[idx]
end

-- Sonda vacia: begin/end sin draws justo antes de personajes.
-- Mide el backlog/espera de entrada que el span de personajes
-- cargaria sin haber dibujado nada.
local function emptyProbe()
  if not faseDe("personajes-vacio") then
    estado.descartadas = estado.descartadas + 1
    return
  end
  if estado.modo == "elapsed" then
    local id = table.remove(estado.pool)
    if not id then
      estado.descartadas = estado.descartadas + 1
      return
    end
    if not pcall(estado.gl.beginQuery, GL_TIME_ELAPSED, id) then
      estado.pool[#estado.pool + 1] = id
      estado.descartadas = estado.descartadas + 1
      return
    end
    if not pcall(estado.gl.endQuery, GL_TIME_ELAPSED) then
      estado.descartadas = estado.descartadas + 1
      return
    end
    estado.pendientes[#estado.pendientes + 1] =
      { nombre = "personajes-vacio", ini = id, fin = id,
        elapsed = true, fotograma = estado.fotograma }
  else
    local ini = marca()
    local fin = ini and marca() or nil
    if not fin then
      if ini then estado.pool[#estado.pool + 1] = ini end
      estado.descartadas = estado.descartadas + 1
      return
    end
    estado.pendientes[#estado.pendientes + 1] =
      { nombre = "personajes-vacio", ini = ini, fin = fin,
        fotograma = estado.fotograma }
  end
  estado.emptyProbes = estado.emptyProbes + 1
end

--- Marca el inicio de una fase. Solo la fase del turno abre
--- query en el fotograma muestreado; las demas mantienen la
--- pila sin query para que el cierre LIFO siga alineado.
function GpuTimers.beginPhase(nombre)
  if not nombreValido(nombre) then return end
  -- Muestreo ANTES de inicializar: en fotogramas no muestreados
  -- no se consume ningun intento de arranque.
  if estado.fotograma % MUESTREO_CADA ~= 0 then return end
  if not estado.listo and not inicializar() then return end
  if not faseDe(nombre) then
    estado.descartadas = estado.descartadas + 1
    return
  end
  if nombre ~= phaseOfTurn() then
    estado.pila[#estado.pila + 1] = { nombre = nombre, noQuery = true }
    return
  end
  if nombre == "personajes" then emptyProbe() end
  cierraSegmento() -- suspende la exterior, si la hay
  estado.pila[#estado.pila + 1] = { nombre = nombre }
  abreSegmento()
end
--- Cierra la fase y encola su segmento para lectura diferida.
function GpuTimers.endPhase(nombre)
  -- Cierre LIFO; si llega desordenado se cierran las de
  -- encima contándolas, nunca queda query abierta colgada.
  local pos = nil
  for i = #estado.pila, 1, -1 do
    if estado.pila[i].nombre == nombre then pos = i break end
  end
  if not pos then return end
  while #estado.pila > pos do
    cierraSegmento()
    estado.pila[#estado.pila] = nil
    estado.descartadas = estado.descartadas + 1
  end
  cierraSegmento()
  estado.pila[#estado.pila] = nil
  abreSegmento() -- reanuda la exterior suspendida
end
-- En tests el gl inyectado devuelve el valor; con FFI se lee
-- del buffer reutilizado. Solo se llama si ya está disponible.
local function leerU64(gl, id)
  local v = gl.getUi64(id, GL_QUERY_RESULT, gl.bufU64)
  if type(v) == "number" then return v end -- fake de tests
  -- Crudo (cdata uint64 con FFI): restar antes de tonumber
  -- conserva la precisión; el timestamp ns supera 2^53.
  return gl.bufU64[0]
end
local function leerInt(fn, a, b, buf)
  -- Sin `b and fn(...) or fn(a, buf)`: la fn FFI void devuelve
  -- nil y ese patrón la llamaba otra vez con 2 argumentos.
  local v
  if b then v = fn(a, b, buf) else v = fn(a, buf) end
  if type(v) == "number" then return v end -- fake de tests
  return tonumber(buf[0])
end
-- Error de lectura contado y nombrado (solo en el camino de
-- error; el mensaje se guarda saneado para una sola línea).
local function anotaErrorLectura(err)
  estado.erroresLectura = estado.erroresLectura + 1
  local msg = tostring(err):gsub("%s+", "_"):sub(1, 80)
  if msg ~= estado.ultimoErrorLectura then
    estado.ultimoErrorLectura = msg
  end
end
--- Lee los resultados ya disponibles (sin bloquear nunca) y
--- acumula la ventana. Llamar una vez por fotograma tras
--- present: lo leído es de fotogramas anteriores, por diseño.
-- Pila que llega abierta a poll() es fuga: ninguna fase legitima
-- cruza present (update/dibujo/flush/subida cierran antes; la
-- subida tras present abre DESPUES de poll y cierra antes del
-- siguiente). Un begin sin end (retorno temprano/error entre
-- ambos) dejaba la query elapsed activa para siempre y el
-- siguiente begin la suspendia como segmento gigante. Aqui se
-- cierra descartando el segmento y contandolo, nunca en silencio.
local function cerrarPilaFugada()
  while #estado.pila > 0 do
    local cima = estado.pila[#estado.pila]
    estado.pila[#estado.pila] = nil
    if cima.id and estado.gl and estado.gl.endQuery
        and pcall(estado.gl.endQuery, GL_TIME_ELAPSED) then
      estado.pool[#estado.pool + 1] = cima.id
    end
    if cima.ini then
      estado.pool[#estado.pool + 1] = cima.ini
    end
    estado.descartadas = estado.descartadas + 1
  end
end
function GpuTimers.poll()
  -- Denominador real de la media: fotogramas muestreados de
  -- la ventana. Una fase rara (proxy solo con vecino frio)
  -- no se lee como si corriera cada fotograma.
  if estado.listo
      and estado.fotograma % MUESTREO_CADA == 0 then
    estado.fotogramasMuestreadosVentana =
      estado.fotogramasMuestreadosVentana + 1
  end
  estado.fotograma = estado.fotograma + 1
  estado.polls = estado.polls + 1
  if not estado.listo then
    -- Reintento espaciado si el contexto GL aún no existía.
    estado.pollDesdeIntento = estado.pollDesdeIntento + 1
    if estado.pollDesdeIntento >= 60 then
      estado.pollDesdeIntento = 0
      inicializar()
    end
    return 0
  end
  cerrarPilaFugada()
  local gl = estado.gl
  if estado.ext and gl.getIntegerv then
    local ok, disjunto = pcall(leerInt, gl.getIntegerv,
      GL_GPU_DISJOINT, nil, gl.bufInt)
    if not ok then anotaErrorLectura(disjunto) end
    if ok and disjunto and disjunto ~= 0 then
      -- Muestra disjunta (reloj GPU reiniciado): todo lo
      -- pendiente es sospechoso, se descarta entero.
      for i = estado.cabeza, #estado.pendientes do
        local p = estado.pendientes[i]
        estado.pool[#estado.pool + 1] = p.ini
        if not p.elapsed then
          estado.pool[#estado.pool + 1] = p.fin
        end
        estado.disjuntas = estado.disjuntas + 1
      end
      estado.pendientes, estado.cabeza = {}, 1
      return 0
    end
  end
  local leidasAhora, procesadasAhora = 0, 0
  while estado.cabeza <= #estado.pendientes
      and procesadasAhora < MAX_POLL do
    local p = estado.pendientes[estado.cabeza]
    local okDisp, disp = pcall(leerInt, gl.getIv, p.fin,
      GL_QUERY_RESULT_AVAILABLE, gl.bufInt)
    estado.ultimoDisponible =
      (okDisp and disp) and disp or -1
    if not okDisp then anotaErrorLectura(disp) end
    if not okDisp or not disp or disp == 0 then
      -- Cabeza vieja sin disponible: fuera contándola y
      -- a por la siguiente; reciente: esperar al poll.
      local edad = estado.fotograma - (p.fotograma or 0)
      if edad <= CABEZA_MAX_FOTOGRAMAS then break end
      estado.pool[#estado.pool + 1] = p.ini
      if not p.elapsed then
        estado.pool[#estado.pool + 1] = p.fin
      end
      estado.cabeza = estado.cabeza + 1
      estado.descartadasCabeza =
        estado.descartadasCabeza + 1
    else
    -- Elapsed: ini=fin=id, una sola lectura basta (antes se
    -- leia la misma query dos veces y se pisaba el resultado).
    local okIni, ini = true, 0
    if not p.elapsed then
      okIni, ini = pcall(leerU64, gl, p.ini)
      if not okIni then anotaErrorLectura(ini) end
    end
    local okFin, fin = pcall(leerU64, gl, p.fin)
    if not okFin then anotaErrorLectura(fin) end
    estado.pool[#estado.pool + 1] = p.ini
    if not p.elapsed then
      estado.pool[#estado.pool + 1] = p.fin
    end
    estado.cabeza = estado.cabeza + 1
    procesadasAhora = procesadasAhora + 1
    -- leidas SOLO validadas: ambas lecturas ok, fin>=ini y
    -- muestra plausible que entra en la ventana de su fase.
    -- Antes subia aunque fallaran los leerU64 (verde parcial).
    local validada = false
    if okIni and okFin and ini and fin and fin >= ini then
      local ms = tonumber(fin - ini) / 1000000
      local f = ms <= 250 and faseDe(p.nombre) or nil
      if f then
        f.suma, f.n = f.suma + ms, f.n + 1
        if f.ultimoFotograma ~= p.fotograma then
          f.ultimoFotograma = p.fotograma
          f.fotogramas = (f.fotogramas or 0) + 1
        end
        if ms > f.max then f.max = ms end
        if fin == ini then
          estado.marcasCero = estado.marcasCero + 1
          f.ceros = (f.ceros or 0) + 1
        else
          estado.marcasPositivas =
            estado.marcasPositivas + 1
        end
        validada = true
      end
    end
    if validada then
      leidasAhora = leidasAhora + 1
      estado.leidas = estado.leidas + 1
    else
      estado.descartadas = estado.descartadas + 1
    end
    end -- cabeza disponible
  end
  if estado.cabeza > 64 and estado.cabeza > #estado.pendientes / 2 then
    local resto = {}
    for i = estado.cabeza, #estado.pendientes do
      resto[#resto + 1] = estado.pendientes[i]
    end
    estado.pendientes, estado.cabeza = resto, 1
  end
  return leidasAhora
end
function GpuTimers.available() return estado.listo or inicializar() end
function GpuTimers.stats()
  local fases = {}
  for _, nombre in ipairs(estado.orden) do
    local f = estado.fases[nombre]
    -- Denominador de rotacion: cada fase tiene turno 1 de cada
    -- #ORDEN_LOG fotogramas muestreados.
    local denom = math.max(1,
      (estado.fotogramasMuestreadosVentana or 0) / #ORDEN_LOG)
    fases[nombre] = {
      mediaMs = f.n > 0 and f.suma / denom or nil,
      n = f.n, segmentos = f.n,
      fotogramas = f.fotogramas or 0,
      fotogramasMuestreados =
        estado.fotogramasMuestreadosVentana or 0,
      maxMs = f.max, maxSegMs = f.max, ceros = f.ceros or 0 }
  end
  return { disponible = estado.listo, motivo = estado.motivo,
    fases = fases, pendientes = #estado.pendientes - estado.cabeza + 1,
    descartadas = estado.descartadas, disjuntas = estado.disjuntas,
    leidas = estado.leidas, polls = estado.polls,
    descartadasCabeza = estado.descartadasCabeza,
    erroresLectura = estado.erroresLectura,
    ultimoErrorLectura = estado.ultimoErrorLectura,
    ultimoDisponible = estado.ultimoDisponible,
    intentos = estado.intentos, latcheado = estado.latcheado,
    bitsContador = estado.bitsContador,
    modo = estado.modo, bitsElapsed = estado.bitsElapsed,
    marcasCero = estado.marcasCero,
    marcasPositivas = estado.marcasPositivas,
    emptyProbes = estado.emptyProbes,
    phaseOfTurn = phaseOfTurn(),
    edadCabeza = estado.pendientes[estado.cabeza]
      and (estado.fotograma
        - (estado.pendientes[estado.cabeza].fotograma or 0))
      or 0 }
end
--- Línea [gpu] para ritmo.log y reinicia la ventana. Sin
--- muestras de una fase sale sin-dato, nunca 0 inventado.
function GpuTimers.lineaLog(intervaloPresentMs)
  if not estado.listo then
    inicializar()
    if not estado.listo then
      return ("[gpu] estado=no-disponible motivo=%s intentos=%d/%d"
        .. " latcheado=%s re-sondeo=%s (sin gpuMs: la espera de"
        .. " present sigue sin partir)"):format(estado.motivo,
        estado.intentos, REINTENTOS_MAX,
        estado.latcheado and "si" or "no",
        estado.latcheado and "nunca-en-sesion"
          or ("cada-" .. REINTENTO_CADA_FOTOGRAMAS .. "-fotogramas"))
    end
  end
  local prev0 = estado._logPrevio or {}
  local ceroVentana = estado.marcasCero - (prev0.marcasCero or 0)
  local positivasVentana = estado.marcasPositivas
    - (prev0.marcasPositivas or 0)
  local sinMedir = ceroVentana > 0 and positivasVentana == 0
  local partes = { "[gpu] estado=" .. (sinMedir
    and ("sin-medir marcas-a-cero bitsContador="
      .. tostring(estado.bitsContador)
      .. " (leer no es medir: el driver devuelve cero)")
    or estado.motivo) }
  local nombresLog = {}
  for _, nombre in ipairs(ORDEN_LOG) do
    nombresLog[#nombresLog + 1] = nombre
    if nombre == "personajes" and estado.fases["personajes-vacio"] then
      nombresLog[#nombresLog + 1] = "personajes-vacio"
    end
  end
  for _, nombre in ipairs(estado.orden) do
    if not EN_ORDEN_LOG[nombre] then
      nombresLog[#nombresLog + 1] = nombre
    end
  end
  local sumaFasesMsF = 0
  for _, nombre in ipairs(nombresLog) do
    local f = estado.fases[nombre]
    if f and f.n > 0 and (f.ceros or 0) < f.n then
      -- Media por fotograma muestreado de la ventana, no por
      -- segmento: proxy con 3 segmentos en 1 fotograma de 30
      -- muestreados suma su coste real por fotograma. Las
      -- marcas a cero se nombran para que un ms bajo no se
      -- lea como GPU rapida sin mas.
      local denom = math.max(1,
        (estado.fotogramasMuestreadosVentana or 0) / #ORDEN_LOG)
      -- La sonda vacia es diagnostico de backlog, no una fase
      -- del fotograma: no suma en sumaFases.
      if nombre ~= "personajes-vacio" then
        sumaFasesMsF = sumaFasesMsF + f.suma / denom
      end
      partes[#partes + 1] =
        ("%s=%.2fms/f(muestras=%d seg=%d maxSeg=%.2f ceros=%d)")
        :format(nombre, f.suma / denom, f.fotogramas or 0, f.n, f.max,
          f.ceros or 0)
    elseif f and f.n > 0 then
      partes[#partes + 1] = nombre
        .. "=sin-dato(marcas-a-cero seg=" .. f.n .. ")"
    else
      partes[#partes + 1] = nombre .. "=sin-dato"
    end
    if f then
      f.suma, f.n, f.max, f.ceros = 0, 0, 0, 0
      f.fotogramas, f.ultimoFotograma = 0, nil
    end
  end
  local cabeza = estado.pendientes[estado.cabeza]
  -- [auditoria-logs] leidas/polls/descartadas/errores eran
  -- acumulados de sesion en una linea de ventana: leidas>0 no
  -- probaba lecturas EN esta ventana (el falso verde de
  -- leidas=0 al reves). Ahora delta de ventana + total.
  local prev = estado._logPrevio or {}
  local function delta(k) return estado[k] - (prev[k] or 0) end
  partes[#partes + 1] = ("leidasVentana=%d leidasTotal=%d "
    .. "pollsVentana=%d pendientes=%d "
    .. "descartadasVentana=%d descartadasCabezaVentana=%d "
    .. "disjuntasVentana=%d "
    .. "edadCabeza=%d ultimoDisponible=%d "
    .. "erroresLecturaVentana=%d erroresLecturaTotal=%d "
    .. "intentos=%d modo=%s bitsContador=%s bitsElapsed=%s marcasCeroVentana=%d "
    .. "marcasPositivasVentana=%d muestreo=1/%d "
    .. "fotogramasMuestreados=%d sumaFases=%.2fms/f "
    .. "rotacion=1-fase/%d-muestreados sondasVaciasVentana=%d "
    .. "intervaloPresent=%s veredicto=%s "
     -- [falsos-verdes] Demostrado en sesion 141922: la suma de
     -- fases (43,8-47,5) doblaba el intervalo (24,8-27,0); el span
     -- elapsed incluye huecos de envio/cola en este driver y NO es
     -- GPU ocupada exclusiva. La linea ya no afirma lo contrario.
    .. "(ms/fotograma muestreado, span elapsed incluye huecos "
    .. "de envio/cola, no es GPU ocupada ni exclusivo, "
    .. "lectura diferida)")
    :format(delta("leidas"), estado.leidas, delta("polls"),
      math.max(0, #estado.pendientes - estado.cabeza + 1),
      delta("descartadas"), delta("descartadasCabeza"),
      delta("disjuntas"),
      cabeza and (estado.fotograma
        - (cabeza.fotograma or 0)) or 0,
      estado.ultimoDisponible, delta("erroresLectura"),
      estado.erroresLectura, estado.intentos,
      tostring(estado.modo), tostring(estado.bitsContador),
      tostring(estado.bitsElapsed), ceroVentana,
      positivasVentana, MUESTREO_CADA,
      estado.fotogramasMuestreadosVentana or 0, sumaFasesMsF,
      #ORDEN_LOG,
      estado.emptyProbes - (prev.emptyProbes or 0),
      intervaloPresentMs
        and ("%.2fms/f"):format(intervaloPresentMs) or "sin-dato",
      (not intervaloPresentMs) and "sin-intervalo-present"
        or (sumaFasesMsF > 1.2 * intervaloPresentMs
          and "span-no-exclusivo-en-driver-no-ordenar-cuellos"
          or "suma-dentro-del-intervalo"))
  estado._logPrevio = { leidas = estado.leidas,
    polls = estado.polls, descartadas = estado.descartadas,
    descartadasCabeza = estado.descartadasCabeza,
    disjuntas = estado.disjuntas,
    marcasCero = estado.marcasCero,
    marcasPositivas = estado.marcasPositivas,
    emptyProbes = estado.emptyProbes,
    erroresLectura = estado.erroresLectura }
  estado.fotogramasMuestreadosVentana = 0
  if estado.erroresLectura > 0 then
    partes[#partes + 1] =
      "ultimoErrorLectura=" .. (estado.ultimoErrorLectura or "?")
  end
  return table.concat(partes, " ")
end
-- Costura de tests: gl falso devolviendo números en Lua.
function GpuTimers._setDepsForTest(d) deps, estado = d, nuevoEstado() end
return GpuTimers
