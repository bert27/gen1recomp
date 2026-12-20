#!/usr/bin/env python3
"""Control estatico de logs de caida a Lua (frente fork).

Sin interprete Lua en la VM: comprueba el contrato que la
sesion en Mac no debe descubrir (sonda con el nombre correcto,
motivo de packed=nil, arranque sin dylib visible, descartados
de meshTrees, leidas solo validadas, ventana por via con ms y
causas pcall). Debe FALLAR contra el codigo anterior a este
trabajo y pasar en el staging. Ejecutar:
  python3 tests/test_logs_caida_lua.py [raiz-del-fork]
"""
import pathlib
import sys

ROOT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else \
    pathlib.Path(__file__).resolve().parent.parent


def read(rel):
    path = ROOT / rel
    return path.read_text() if path.exists() else ""


def main():
    failures = []

    def check(name, cond):
        print(("ok - " if cond else "FAIL - ") + name)
        if not cond:
            failures.append(name)

    compact = read("src/mods/DrawBatchCompact.lua")
    registry = read("src/mods/DrawBatchRegistry.lua")
    mesher = read("src/mods/NativeMesher.lua")
    drawbatch = read("src/mods/DrawBatch.lua")
    window = read("src/mods/DrawBatchWindowStats.lua")
    gpu = read("src/core/GpuTimers.lua")
    main_lua = read("main.lua")

    # 1. Sonda con el nombre que NativeMesher exporta de verdad.
    check("NativeMesher exporta drawBatchCompactProbe",
          "function NativeMesher.drawBatchCompactProbe()" in mesher)
    check("Compact sondea drawBatchCompactProbe",
          "type(NativeMesher.drawBatchCompactProbe)" in compact)
    check("Compact NO exige el nombre inexistente drawBatchCompact",
          "type(NativeMesher.drawBatchCompact)" not in compact
          and "fork sin NativeMesher.drawBatchCompact\"" not in compact)
    check("Compact declara re-sondeo o latcheado en el motivo",
          "re-sondeo=" in compact and "latcheado-en-sesion" in compact)
    check("Compact re-sondea tras RESONDEO_S, no latchea mudo",
          "RESONDEO_S" in compact and "ultimaSonda" in compact)
    check("Compact cuenta fallos nativos con reintento declarado",
          "fallosNativos" in compact
          and "reintento=cada-ejecucion" in compact)

    # 1b. packed=nil con motivo por rama, propagado al lote.
    check("packEntries devuelve motivo en cada rama",
          registry.count("return nil, \"") >= 6
          and "sin-ffi" in registry
          and "sin-love.data.newByteData" in registry
          and "getFFIPointer-fallo" in registry)
    check("register/update guardan packedReason",
          registry.count("packedReason = packEntries") == 2)
    check("Compact nombra packed=nil con su motivo",
          "packed=nil" in compact and "batch.packedReason" in compact
          and "sinPacked" in compact)

    # 2. Arranque sin dylib visible, en espanol, con re-sondeo.
    check("install imprime via=lua con identidad y motivo",
          "[mesher-nativo] via=lua identidad=sin-cargar" in mesher
          and "NativeMesher.loadError()" in mesher
          and "loadDetail()" in mesher)
    check("install imprime via=nativo con identidad en exito",
          "[mesher-nativo] via=nativo identidad=" in mesher)
    check("install no inunda: una vez por causa",
          "installLogueado" in mesher)
    check("ensureLib re-sondea cada RESONDEO_S, no latchea mudo",
          "libErrorAt" in mesher and "toca re-sondear" in mesher
          and "textoResondeo" in mesher)
    check("loadError declara re-sondeo/latcheado al mod",
          "function NativeMesher.loadError()" in mesher
          and "textoResondeo()" in mesher.split(
              "function NativeMesher.loadError()")[1][:400])
    check("cdef una sola vez con error conservado",
          "cdefDone" in mesher and "cdef fallo" in mesher)
    check("main.lua nombra el modulo roto, no lo traga",
          "okMesher" in main_lua
          and "modulo NativeMesher no cargo" in main_lua
          and 'pcall(function() require("src.mods.NativeMesher")'
              ".install() end)" not in main_lua)
    check("_resetForTest limpia la sonda de lotes",
          "drawBatchFn, drawBatchReason, drawBatchSondaAt = nil"
          in mesher)
    check("sonda de lotes re-sondea y conserva causa FFI",
          "drawBatchSondaAt" in mesher
          and "sin tm_draw_batch_compact" in mesher)

    # 3. meshTrees: descartados contados, logueados, devueltos.
    check("packTemplateFlat devuelve motivo con el campo",
          "plantilla-sin-" in mesher and "nombreV" in mesher
          and "nombreI" in mesher)
    check("meshTrees cuenta descartados por motivo",
          "descartados" in mesher and "motivosDescartados" in mesher
          and "placement-sin-plantilla" in mesher
          and "plantilla-vacia" in mesher)
    check("meshTrees loguea una vez por causa",
          "_meshTreesLogVistos" in mesher
          and "placements-descartados=" in mesher)
    check("meshTrees devuelve descartados como valor extra",
          mesher.count("descartados, resumenDescartados") >= 3)

    # 4. GpuTimers: leidas validadas, intentos, no quemar intentos.
    begin = gpu[gpu.index("function GpuTimers.beginPhase"):]
    begin = begin[:begin.index("function GpuTimers.endPhase")]
    check("beginPhase muestrea ANTES de inicializar",
          "MUESTREO_CADA" in begin and "inicializar()" in begin
          and begin.index("MUESTREO_CADA") < begin.index("inicializar()"))
    check("intentos espaciados por fotograma",
          "REINTENTO_CADA_FOTOGRAMAS" in gpu
          and "ultimoIntentoFotograma" in gpu)
    check("leidas solo sube si la muestra valida",
          gpu.count("estado.leidas = estado.leidas + 1") == 1
          and "if validada then" in gpu
          and gpu.index("if validada then")
          < gpu.index("estado.leidas = estado.leidas + 1"))
    check("poll devuelve validadas y acota por procesadas",
          "procesadasAhora" in gpu and "return leidasAhora" in gpu)
    check("lineaLog no-disponible trae intentos y latcheado",
          "intentos=%d/%d" in gpu and "latcheado=%s" in gpu
          and "re-sondeo=%s" in gpu)
    check("lineaLog disponible trae intentos",
          "intentos=%d muestreo" in gpu)
    check("disjoint que lanza cuenta error de lectura",
          "if not ok then anotaErrorLectura(disjunto) end" in gpu)

    # 5. DrawBatch: ventana por via + ms + causas pcall.
    check("DrawBatch cuenta ejecuciones y ms por via",
          "ejecNativo" in drawbatch and "ejecLua" in drawbatch
          and "msNativo" in drawbatch and "msLua" in drawbatch
          and "msEjecucion" in drawbatch)
    check("ventana separa nativo/Lua y declara mixta",
          "ejecNativoVentana" in window and "ejecLuaVentana" in window
          and "msNativoVentana" in window and "msLuaVentana" in window
          and '"mixta"' in window)
    check("motivo/error solo si hubo caida en la ventana",
          "nL > 0 or" in window and 'd("errores") > 0' in window)
    check("errores pcall con causa contados en ventana",
          drawbatch.count("anotaPcall(totals,") >= 6
          and "erroresPcallVentana" in window
          and "ultimoErrorPcall" in window)
    check("ningun pcall de dibujo colapsa a motivo generico",
          '": setTexture fallo"' not in drawbatch
          and '": draw fallo"' not in drawbatch
          and '"setShader fallo en lote"' not in drawbatch)
    check("isReleased que lanza se nombra, no es no-liberado",
          "isReleased fallo" in drawbatch)

    # Tamanos: modulos nuevos/tocados de lote bajo 300 lineas.
    for rel, texto in [
            ("src/mods/DrawBatch.lua", drawbatch),
            ("src/mods/DrawBatchCompact.lua", compact),
            ("src/mods/DrawBatchRegistry.lua", registry),
            ("src/mods/DrawBatchWindowStats.lua", window)]:
        check(f"{rel} <= 300 lineas",
              0 < len(texto.splitlines()) <= 300)

    print(f"\n{len(failures)} fallos")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
