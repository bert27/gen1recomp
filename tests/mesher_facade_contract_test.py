"""Contrato fachada mod.mesher <-> NativeMesher.api.

Toda funcion de NativeMesher.api debe estar expuesta en la
fachada con permiso "mesh" de src/mods/Loader.lua Y rechazada
explicitamente (refuse) en la tabla sin permiso. Sin esto, una
funcion nueva en la api queda inerte en silencio (el mod la
busca con type(...) == "function" y cae a su camino anterior)
o da "attempt to call nil" sin permiso en vez del refuse que
nombra el permiso. Paso con skinPartVerts/frustumCullAabbs/
packInstanceMatrices y con meshTrees/scanChunkBounds/
evalPoseBind en refuse (auditoria 2026-12-16).
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


def claves_api():
    texto = (ROOT / "src/mods/NativeMesher.lua").read_text(
        encoding="utf-8")
    bloque = texto.split("NativeMesher.api = {", 1)[1]
    bloque = bloque.split("\n}", 1)[0]
    return set(re.findall(r"^\s{2}(\w+)\s*=", bloque, re.M))


def bloque_loader(inicio, fin):
    texto = (ROOT / "src/mods/Loader.lua").read_text(
        encoding="utf-8")
    return texto.split(inicio, 1)[1].split(fin, 1)[0]


class TestMesherFacadeContract(unittest.TestCase):
    def test_toda_api_expuesta_y_rechazada(self):
        api = claves_api()
        self.assertTrue(api, "sin claves en NativeMesher.api")
        con_permiso = bloque_loader(
            "if mod.manifest.permissionSet.mesh and api then",
            "error(('[%s] mod.mesher needs")
        sin_permiso = bloque_loader(
            "error(('[%s] mod.mesher needs",
            "-- namespaced per mod")
        for nombre in sorted(api):
            self.assertRegex(
                con_permiso, rf"\b{nombre}\s*=\s*function",
                nombre + " no esta en la fachada con permiso")
            self.assertRegex(
                sin_permiso, rf"\b{nombre}\s*=",
                nombre + " no esta en la tabla refuse")


if __name__ == "__main__":
    unittest.main()
