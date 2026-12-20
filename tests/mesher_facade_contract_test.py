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


class TestMesherTextosVigentes(unittest.TestCase):
    """Los literales que mod_mesher_tests.lua espera del mesher
    tienen que existir en NativeMesher.lua: al traducir los
    mensajes de carga al espanol, el test Lua quedo esperando
    "looked in"/"not found" y nadie lo vio porque sin luajit en
    la VM el test no corre. Este cruce estatico si corre."""

    def test_literales_esperados_existen(self):
        nm = (ROOT / "src/mods/NativeMesher.lua").read_text(
            encoding="utf-8")
        tests = (ROOT / "tests/mod_mesher_tests.lua").read_text(
            encoding="utf-8")
        version = re.search(
            r'NativeMesher\.VERSION\s*=\s*"([^"]+)"', nm).group(1)
        # Toda version del mesher literal en el test Lua (no la
        # del manifest de ejemplo, 1.0.0) es la de la fachada.
        for v in re.findall(
                r"(?:VERSION == \"|version\(\) is |crate |v=|"
                r"libterrarium_mesher )(\d+\.\d+\.\d+)", tests):
            self.assertEqual(
                v, version,
                f"mod_mesher_tests espera version {v}, fachada {version}")
        # Fragmentos de mensaje esperados con find(..., true).
        for frag in re.findall(
                r':find\("([^"]*(?:buscada|encontrada|looked|not found)'
                r'[^"]*)", 1, true\)', tests):
            # El fragmento puede llevar la version interpolada en
            # el mensaje real ("libterrarium_mesher " .. VERSION
            # .. " no encontrada"): basta que exista la cola.
            cola = frag.split(version)[-1].strip()
            self.assertTrue(
                cola in nm,
                f"mod_mesher_tests espera {frag!r} y NativeMesher "
                f"no contiene {cola!r}")
        # La lista de api que comprueba el test Lua es la api real.
        bloque = tests.split("for _, name in ipairs({", 1)[1]
        bloque = bloque.split("}) do", 1)[0]
        listadas = set(re.findall(r'"(\w+)"', bloque))
        self.assertEqual(
            listadas, claves_api(),
            "la lista api de mod_mesher_tests no es NativeMesher.api")

    def test_worker_resolveflat_aridad(self):
        # mesh_worker llamaba resolveFlat(flat, opts): opts caia
        # en el hueco de rect. La firma es (flat, rect, opts).
        worker = (ROOT / "src/mods/mesh_worker.lua").read_text(
            encoding="utf-8")
        self.assertRegex(
            worker,
            r"api\.resolveFlat\(\s*payload\.flat,\s*payload\.rect,"
            r"\s*payload\.opts\)",
            "mesh_worker no llama resolveFlat(flat, rect, opts)")


if __name__ == "__main__":
    unittest.main()
