#!/usr/bin/env python3
"""Contrato estatico de lotes de dibujo (sin LÖVE ni cargo).

Comprueba lo que la sesion en Mac no debe descubrir: toda
funcion drawBatch* esta expuesta con permiso y rechazada sin
el en el Loader, el cdef de NativeMesher casa con el header C,
el simbolo Rust existe y los ficheros nuevos no pasan de 300
lineas. Ejecutar desde la raiz del staging o del fork:
  python3 tests/draw_batch_facade_contract_test.py [raiz]
"""
import pathlib
import sys

ROOT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else \
    pathlib.Path(__file__).resolve().parent.parent

FACADE = ["drawBatchAvailable", "drawBatchRegister",
          "drawBatchUpdate", "drawBatchRelease",
          "drawBatchExecute", "drawBatchInvalidateTextures",
          "drawBatchStats", "submitDrawBatch"]
NEW_FILES = ["src/mods/DrawBatch.lua",
             "src/mods/DrawBatchCompact.lua",
             "src/mods/DrawBatchRegistry.lua",
             "src/mods/DrawBatchUniforms.lua",
             "src/mods/DrawBatchSubmit.lua",
             "src/mods/DrawBatchSubmitShadows.lua",
             "native/terrarium_mesher/src/draw_batch.rs"]


def read(rel):
    path = ROOT / rel
    return path.read_text() if path.exists() else ""


def main():
    failures = []

    def check(name, cond):
        print(("ok - " if cond else "FAIL - ") + name)
        if not cond:
            failures.append(name)

    loader = read("src/mods/Loader.lua")
    for fn in FACADE:
        check(f"Loader expone {fn}",
              loader.count(fn + " = function") >= 1
              or loader.count(fn + " = refuse") >= 1)
        check(f"Loader rechaza {fn} sin permiso",
              (fn + " = refuse") in loader
              or loader.count(fn + " = function") >= 2)
    mesher = read("src/mods/NativeMesher.lua")
    header = read("native/terrarium_mesher/include/"
                  "terrarium_mesher.h")
    rust = read("native/terrarium_mesher/src/draw_batch.rs")
    check("cdef declara tm_draw_batch_compact",
          "tm_draw_batch_compact" in mesher)
    if not header and not rust:
        # En el repo del fork el Rust/header viven en el repo
        # del mod (native/terrarium_mesher/): esas comprobaciones
        # se hacen alli; aqui solo fachada y cdef.
        print("ok - header/Rust en repo del mod (omitido aqui)")
        for rel in NEW_FILES[:-1]:
            lines = read(rel).count("\n")
            check(f"{rel} <= 300 lineas ({lines})",
                  0 < lines <= 300)
        print("FAILURES:", failures if failures else "ninguna")
        return 1 if failures else 0
    check("header declara tm_draw_batch_compact",
          "tm_draw_batch_compact" in header)
    check("Rust exporta tm_draw_batch_compact",
          "pub unsafe extern \"C\" fn tm_draw_batch_compact"
          in rust)
    check("sin subida de version (simbolo aditivo)",
          'NativeMesher.VERSION = "0.3.0"' in mesher
          and '#define TM_VERSION "0.3.0"' in header)
    for field in ["mesh_id", "texture_id", "first", "count",
                  "instances", "model_id"]:
        check(f"campo {field} en cdef/header/Rust",
              field in mesher and field in header
              and field in rust)
    for rel in NEW_FILES:
        lines = read(rel).count("\n")
        check(f"{rel} <= 300 lineas ({lines})",
              0 < lines <= 300)
    print("FAILURES:", failures if failures else "ninguna")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
