#!/usr/bin/env bash
# Sintaxis de TODOS los scripts del repo (recursivo, no solo 4
# carpetas): ningun script que el bash 3.2 de macOS parsee mal puede
# publicarse. El barrido vive en auditoria_sintaxis.py (una sola
# fuente; este test y test_sintaxis_lua.py lo llaman). Falla cerrado:
# sin python3 no hay OK silencioso.
set -u
RAIZ="$(cd "$(dirname "$0")/.." && pwd)"
command -v python3 >/dev/null 2>&1 || { echo "FALLO: sin python3 no se puede auditar la sintaxis; no se da por bueno"; exit 1; }
[ -f "$RAIZ/tests/auditoria_sintaxis.py" ] || { echo "FALLO: falta tests/auditoria_sintaxis.py"; exit 1; }
echo "bash del sistema: $(/bin/bash --version 2>/dev/null | head -n 1 || bash --version | head -n 1)"
python3 "$RAIZ/tests/auditoria_sintaxis.py" "$RAIZ" --scripts
