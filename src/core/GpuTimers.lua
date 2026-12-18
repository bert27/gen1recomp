-- Temporizadores GPU por fase con lectura diferida (2026-12-16
-- 10:56, Pallet quieto: CPU 9,8-10,7 ms, dibujo 6,4-8,0,
-- cuadro 18,7-19,7, present 7,2-8,9; el pico migra de fase
-- con conteos idénticos: espera de cola GPU sin medir).
-- Marcas GL_TIMESTAMP (glQueryCounter) al entrar/salir de cada
-- fase: se anidan y el resultado se lee SOLO con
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
local POOL_QUERIES = 192 -- 96 pares en vuelo
local MAX_FASES, MAX_POLL, REINTENTOS_MAX = 16, 64, 12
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
    abiertas = {}, -- nombre -> id de marca inicial
    fases = {}, orden = {}, -- nombre -> ventana {suma,n,max}
    descartadas = 0, disjuntas = 0, leidas = 0,
    fotograma = 0, polls = 0, descartadasCabeza = 0,
    erroresLectura = 0, ultimoErrorLectura = nil,
    bitsContador = nil, marcasCero = 0, marcasPositivas = 0,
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
    pool[#pool + 1] = estado.pendientes[i].fin
  end
  for _, id in pairs(estado.abiertas) do pool[#pool + 1] = id end
  estado = nuevoEstado()
  estado.gl, estado.ffi, estado.pool = gl, ffi, pool
  estado.intentos, estado.latcheado = intentos, latcheado
  estado.ultimoIntentoFotograma = ultimoIntento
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
    }
  end
  local gl = juego("")
  local ext = false
  if not (gl.gen and gl.counter and gl.getIv and gl.getUi64) then
    gl, ext = juego("EXT"), true
  end
  if not (gl.gen and gl.counter and gl.getIv and gl.getUi64) then
    estado.motivo = "sin glQueryCounter/glGetQueryObjectui64v "
      .. "(ni core ni EXT): driver sin temporizadores GPU"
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
  -- Bits del contador TIMESTAMP: con 0 el driver devuelve
  -- siempre cero (sesion 213859: 0.00ms con leidas>0). Sin
  -- simbolo no se inventa: bitsContador queda nil y la
  -- ventana sin-medir de lineaLog cubre el caso.
  if gl.getQueryiv then
    local okBits, bits = pcall(function()
      gl.getQueryiv(GL_TIMESTAMP, GL_QUERY_COUNTER_BITS,
        gl.bufInt)
      return tonumber(gl.bufInt[0])
    end)
    if okBits and bits then
      estado.bitsContador = bits
      if bits == 0 then
        estado.motivo = "driver sin bits de contador TIMESTAMP "
          .. "(GL_QUERY_COUNTER_BITS=0: las marcas serian "
          .. "siempre cero, no se mide)"
        estado.latcheado = true
        estado.intentos = REINTENTOS_MAX
        return false
      end
    end
  end
  estado.gl, estado.ext = gl, ext
  estado.listo = true
  estado.motivo = ext and "disponible (EXT_disjoint_timer_query)"
    or "disponible"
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
  f = { suma = 0, n = 0, max = 0 }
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
--- Marca el inicio de una fase. Anidar fases distintas es
--- válido; reabrir la misma sin cerrar descarta la marca vieja
--- (un error en el código envuelto no deja la fase colgada).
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
  local vieja = estado.abiertas[nombre]
  if vieja then -- reapertura sin cierre: fuera la marca vieja
    estado.pool[#estado.pool + 1] = vieja
    estado.abiertas[nombre] = nil
    estado.descartadas = estado.descartadas + 1
  end
  estado.abiertas[nombre] = marca()
  if not estado.abiertas[nombre] then
    estado.descartadas = estado.descartadas + 1
  end
end
--- Cierra la fase y encola el par para lectura diferida.
function GpuTimers.endPhase(nombre)
  local idIni = estado.abiertas[nombre]
  if not idIni then return end
  estado.abiertas[nombre] = nil
  local idFin = marca()
  if not idFin then
    estado.pool[#estado.pool + 1] = idIni
    estado.descartadas = estado.descartadas + 1
    return
  end
  estado.pendientes[#estado.pendientes + 1] =
    { nombre = nombre, ini = idIni, fin = idFin,
      fotograma = estado.fotograma }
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
function GpuTimers.poll()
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
        estado.pool[#estado.pool + 1] = p.fin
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
      estado.pool[#estado.pool + 1] = p.fin
      estado.cabeza = estado.cabeza + 1
      estado.descartadasCabeza =
        estado.descartadasCabeza + 1
    else
    local okIni, ini = pcall(leerU64, gl, p.ini)
    local okFin, fin = pcall(leerU64, gl, p.fin)
    if not okIni then anotaErrorLectura(ini) end
    if not okFin then anotaErrorLectura(fin) end
    estado.pool[#estado.pool + 1] = p.ini
    estado.pool[#estado.pool + 1] = p.fin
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
    fases[nombre] = { mediaMs = f.n > 0 and f.suma / f.n or nil,
      n = f.n, maxMs = f.max }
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
    marcasCero = estado.marcasCero,
    marcasPositivas = estado.marcasPositivas,
    edadCabeza = estado.pendientes[estado.cabeza]
      and (estado.fotograma
        - (estado.pendientes[estado.cabeza].fotograma or 0))
      or 0 }
end
--- Línea [gpu] para ritmo.log y reinicia la ventana. Sin
--- muestras de una fase sale sin-dato, nunca 0 inventado.
function GpuTimers.lineaLog()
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
  for _, nombre in ipairs(estado.orden) do
    local f = estado.fases[nombre]
    if f.n > 0 and (f.ceros or 0) < f.n then
      -- La media incluye las marcas a cero: se nombran para
      -- que un ms bajo no se lea como GPU rapida sin mas.
      partes[#partes + 1] = ("%s=%.2fms(n=%d max=%.2f ceros=%d)"):format(
        nombre, f.suma / f.n, f.n, f.max, f.ceros or 0)
    elseif f.n > 0 then
      partes[#partes + 1] = nombre
        .. "=sin-dato(marcas-a-cero n=" .. f.n .. ")"
    else
      partes[#partes + 1] = nombre .. "=sin-dato"
    end
    f.suma, f.n, f.max, f.ceros = 0, 0, 0, 0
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
    .. "intentos=%d bitsContador=%s marcasCeroVentana=%d "
    .. "marcasPositivasVentana=%d muestreo=1/%d "
    .. "(span GPU entre marcas, lectura diferida)")
    :format(delta("leidas"), estado.leidas, delta("polls"),
      math.max(0, #estado.pendientes - estado.cabeza + 1),
      delta("descartadas"), delta("descartadasCabeza"),
      delta("disjuntas"),
      cabeza and (estado.fotograma
        - (cabeza.fotograma or 0)) or 0,
      estado.ultimoDisponible, delta("erroresLectura"),
      estado.erroresLectura, estado.intentos,
      tostring(estado.bitsContador), ceroVentana,
      positivasVentana, MUESTREO_CADA)
  estado._logPrevio = { leidas = estado.leidas,
    polls = estado.polls, descartadas = estado.descartadas,
    descartadasCabeza = estado.descartadasCabeza,
    disjuntas = estado.disjuntas,
    marcasCero = estado.marcasCero,
    marcasPositivas = estado.marcasPositivas,
    erroresLectura = estado.erroresLectura }
  if estado.erroresLectura > 0 then
    partes[#partes + 1] =
      "ultimoErrorLectura=" .. (estado.ultimoErrorLectura or "?")
  end
  return table.concat(partes, " ")
end
-- Costura de tests: gl falso devolviendo números en Lua.
function GpuTimers._setDepsForTest(d) deps, estado = d, nuevoEstado() end
return GpuTimers
