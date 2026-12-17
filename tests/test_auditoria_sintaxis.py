#!/usr/bin/env python3
# El auditor tiene que cazar la familia heredoc-en-sustitucion y
# bash4+/Lua5.2+, y no dar falsos positivos con los osascript de
# run.sh ni con GLSL/comentarios Lua.
import subprocess,pathlib,shutil,sys
A=str(pathlib.Path(__file__).resolve().parent/"auditoria_sintaxis.py")
casos={
 "heredoc-||": ("a.sh","#!/usr/bin/env bash\nx=\"$(python3 - <<'PY' || echo no\nprint(1)\nPY\n)\"\n"),
 "heredoc-&&": ("a.sh","#!/usr/bin/env bash\nx=\"$(python3 - <<'PY' && echo si\nprint(1)\nPY\n)\"\n"),
 "heredoc-;": ("a.sh","#!/usr/bin/env bash\nx=\"$(python3 - <<'PY'; echo si\nprint(1)\nPY\n)\"\n"),
 "heredoc-|": ("a.sh","#!/usr/bin/env bash\nx=\"$(python3 - <<'PY' | head\nprint(1)\nPY\n)\"\n"),
 "heredoc-cierre-||": ("a.sh","#!/usr/bin/env bash\nx=\"$(python3 - <<'PY'\nprint(1)\nPY || echo no\n)\"\n"),
 "heredoc-backtick": ("a.sh","#!/usr/bin/env bash\nx=`python3 - <<'PY'\nprint(1)\nPY`\n"),
 "declare-A": ("a.sh","#!/usr/bin/env bash\ndeclare -A m\n"),
 "mapfile": ("a.sh","#!/usr/bin/env bash\nmapfile -t a < f\n"),
 "var^^": ("a.sh","#!/usr/bin/env bash\necho ${x^^}\n"),
 "wait-n": ("a.sh","#!/usr/bin/env bash\nwait -n\n"),
 "grep-P": ("a.sh","#!/usr/bin/env bash\ngrep -P x f\n"),
 "sh-bashismo": ("a.sh","#!/bin/sh\ndone < <(git ls-files)\n"),
 "pipestatus": ("a.sh","#!/usr/bin/env bash\npython3 x >t; cat t\nc=\"${PIPESTATUS[0]}\"\n"),
 "arr-vacio": ("a.sh","#!/usr/bin/env bash\nset -u\necho \"${arr[@]}\"\n"),
 "lua-goto": ("a.lua","goto fin\n::fin::\n"),
 "lua-//": ("a.lua","local x = 7 // 2\n"),
 "lua-bitwise": ("a.lua","local x = a & b\n"),
 "lua-string-unpack": ("a.lua","local x = string.unpack('B', s)\n"),
 "lua-%a": ("a.lua","local x = string.format('%a', 1.5)\n"),
 "lua-require-src": ("a.lua","local x = require('src.no.Existe')\n"),
 "lua-require-bare": ("a.lua","local x = V.require('NoExiste')\n"),
 "ok-osascript": ("a.sh","#!/usr/bin/env bash\nsalida=\"$(osascript - \"$T\" 2>&1 <<'OSA'\nwith timeout of 10 seconds\nend timeout\nOSA\n)\" || codigo=$?\n"),
 "ok-heredoc-if": ("a.sh","#!/usr/bin/env bash\nif python3 - <<'PY'; then\nprint('timeout mapfile')\nPY\necho ok\nfi\n"),
 "ok-lua": ("a.lua","local u = unpack or table.unpack\nlocal s = 'a // b & c' -- goto\nreturn u\n"),
}
fallan=0
for nombre,(f,contenido) in casos.items():
    d=pathlib.Path("/tmp/fixture-sintaxis"); shutil.rmtree(d,ignore_errors=True); d.mkdir(parents=True)
    (d/f).write_text(contenido)
    r=subprocess.run([sys.executable,A,str(d),"--lua" if f.endswith(".lua") else "--scripts"],capture_output=True,text=True)
    esperado_ok=nombre.startswith("ok-")
    bien=(r.returncode==0)==esperado_ok
    print(("OK " if bien else "MAL"),nombre,"exit",r.returncode)
    if not bien: fallan+=1; print(r.stdout)
print("fixture:", "TODO OK" if not fallan else f"{fallan} mal")
sys.exit(1 if fallan else 0)
