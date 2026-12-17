#!/usr/bin/env python3
# Lua 5.1/LuaJIT en todo el repo: sintaxis posterior a 5.1 y require
# sin fichero (caso exacto) prohibidos. Ver auditoria_sintaxis.py.
import subprocess, sys
from pathlib import Path
raiz = Path(__file__).resolve().parent.parent
sys.exit(subprocess.run([sys.executable, str(raiz / "tests" / "auditoria_sintaxis.py"),
                         str(raiz), "--lua"]).returncode)
