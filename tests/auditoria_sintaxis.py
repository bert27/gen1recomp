#!/usr/bin/env python3
# auditoria_sintaxis.py — prohibe en TODO el repo los patrones que el
# bash 3.2 de macOS / LuaJIT (Lua 5.1) parsean mal o no tienen, aunque
# el bash 5 / Lua 5.4 de la VM los acepten. Nacio del syntax error de
# run.sh linea 1671 (2026-12-17): heredoc dentro de $(...) con un
# operador tras el delimitador.
# Uso: auditoria_sintaxis.py [raiz] [--scripts|--lua]  (sin opcion: todo)
# Falla cerrado: sin python3, sin ficheros o con error de lectura no
# hay OK. Los cuerpos de heredoc y los comentarios no se escanean
# (son datos: python/AppleScript), las cadenas Lua tampoco (GLSL).
import os, re, subprocess, sys
from pathlib import Path

RAIZ = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 and not sys.argv[1].startswith("--") else Path(__file__).resolve().parent.parent
MODO = sys.argv[-1] if sys.argv[-1].startswith("--") else "--todo"
EXCLUIR = {".git", "target", "versiones", "node_modules", "__pycache__"}
fallos, avisos = [], []

def rel(p): return str(p.relative_to(RAIZ))
def fallo(p, linea, msg): fallos.append(f"FALLO {rel(p)}:{linea}: {msg}")
def aviso(p, linea, msg): avisos.append(f"AVISO {rel(p)}:{linea}: {msg}")

def ficheros():
    for dirpath, dirs, nombres in os.walk(RAIZ):
        dirs[:] = [d for d in dirs if d not in EXCLUIR and not d.endswith(".app")]
        for n in nombres:
            yield Path(dirpath) / n

# ---------- shell ----------
BASH4 = [
    (r"\b(declare|local|typeset|readonly)\s+-[A-Za-z]*[Alung]\b", "declare/local -A/-l/-u/-n/-g (bash 4+)"),
    (r"\b(mapfile|readarray|coproc)\b", "mapfile/readarray/coproc (bash 4+)"),
    (r"\$\{[^}]*(\^\^|,,|@[QEPAKa][}])", "${var^^}/${var,,}/${var@Q} (bash 4+)"),
    (r"&>>|\|&", "&>> o |& (bash 4+)"),
    (r";;&|;;;&|(?<!;);&(?!&)", ";;& / ;;& / ;& en case (bash 4+)"),
    (r"\[\[\s+-[vR]\s|\btest\s+-v\s", "[[ -v / -R (bash 4.2+)"),
    (r"\bread\b[^|;]*\s-[A-Za-z]*[Ni]\b", "read -N/-i (bash 4+)"),
    (r"\bread\b[^|;]*-t\s*[0-9]*\.[0-9]", "read -t fraccionario (bash 4+)"),
    (r"\{[A-Za-z_]\w*\}\s*[<>]", "asignacion de fd {var}> (bash 4.1+)"),
    (r"\$\{[A-Za-z_]\w*\[-[0-9]", "indice negativo arr[-1] (bash 4.3+)"),
    (r"\bwait\s+-[np]\b", "wait -n/-p (bash 4.3+/5.1+)"),
    (r"%\([^)]*\)T", "printf %()T (bash 4.2+)"),
    (r"\bshopt\b[^#]*(globstar|lastpipe|autocd|checkjobs|inherit_errexit|direxpand|assoc_expand_once)", "shopt de bash 4+"),
    (r"\b(EPOCHSECONDS|EPOCHREALTIME|SRANDOM|BASH_ARGV0)\b", "variable de bash 5+"),
    (r"\$\{[A-Za-z_]\w*\[@\]\}", "${arr[@]}: array vacio con set -u revienta en bash 3.2; usa ${arr[@]:-} o guarda de longitud"),
]
GNU = [
    (r"\bgrep\b[^|;]*\s-[A-Za-z]*P\b|--perl-regexp", "grep -P (GNU; el de macOS no lo trae)"),
    (r"\bsed\b[^|;]*\s-i(?!\s*['\"])", "sed -i sin '' (GNU; BSD exige argumento)"),
    (r"\bsed\b[^|;]*\s-[A-Za-z]*r\b", "sed -r (GNU; BSD usa -E)"),
    (r"\bdate\b[^|;]*\s-d\b|\bdate\b[^|;]*%N", "date -d / %N (GNU; BSD no)"),
    (r"\breadlink\s+-f|\bfind\b[^|;]*-printf|\bsort\b[^|;]*\s-V\b|\bhead\s+-n\s+-|\bmktemp\b[^|;]*--|\bbase64\s+-w|\bdu\s+-b|\bxargs\b[^|;]*\s-[A-Za-z]*r\b", "opcion GNU que BSD/macOS no trae"),
    (r"(?<![\w/.-])(timeout|flock|realpath|nproc|md5sum|sha256sum)\b", "comando ausente en macOS de serie"),
    (r"\bnm\s+-[A-Za-z]*D\b", "nm -D (GNU; macOS usa nm -g)"),
]
BASHISMOS = r"<\(|>\(|\[\[|\blocal\b|\bpipefail\b|<<<|\$\{[^}]*//|PIPESTATUS|\bsource\s"

def sin_heredocs(lineas):
    """Devuelve lineas con el cuerpo de cada heredoc en blanco."""
    salida, delimitadores = [], []
    for linea in lineas:
        if delimitadores:
            if linea.strip() == delimitadores[0] or linea.lstrip("\t") == delimitadores[0]:
                delimitadores.pop(0)
                salida.append(linea)  # la linea de cierre si se mira
            else:
                salida.append("")
            continue
        salida.append(linea)
        if "<<" in linea and "<<<" not in linea and not linea.lstrip().startswith("#"):
            for m in re.finditer(r"<<-?\s*(['\"]?)([A-Za-z_]\w*)\1", linea):
                # << dentro de una cadena de grep no abre heredoc: el
                # delimitador tiene que ir tras un comando, no tras comilla
                if linea[:m.start()].rstrip().endswith(("'", '"')):
                    continue
                delimitadores.append(m.group(2))
    return salida

def revisar_script(p):
    datos = p.read_bytes()
    if datos.startswith(b"\xef\xbb\xbf"): fallo(p, 1, "BOM UTF-8: bash 3.2 lo parsea como comando")
    if b"\r\n" in datos: fallo(p, 1, "CRLF: el \\r rompe heredocs y shebang en macOS")
    texto = datos.decode("utf-8", errors="replace")
    lineas = texto.splitlines()
    shebang = lineas[0] if lineas and lineas[0].startswith("#!") else ""
    es_sh = bool(re.search(r"/sh\b|env sh\b", shebang)) and "bash" not in shebang
    es_zsh = "zsh" in shebang
    bash = "/bin/bash" if Path("/bin/bash").exists() else "bash"
    r = subprocess.run([bash, "-n", str(p)], capture_output=True, text=True)
    if r.returncode != 0:
        fallo(p, 1, f"bash -n ({bash}): {r.stderr.strip()[:200]}")
    limpias = sin_heredocs(lineas)
    for i, linea in enumerate(limpias, 1):
        if linea.lstrip().startswith("#"):
            continue
        # Familia heredoc en sustitucion: nada tras el delimitador en
        # la linea de apertura dentro de $(...) o backticks, y ningun
        # operador en la linea del delimitador de cierre.
        if ("$(" in linea or "`" in linea) and "<<" in linea and "<<<" not in linea:
            m = re.search(r"<<-?\s*(['\"]?)([A-Za-z_]\w*)\1(.*)$", linea)
            if m and m.group(3).strip() not in ("",):
                fallo(p, i, "heredoc en $(...) con algo tras el delimitador (bash 3.2 lo parsea mal; error cientos de lineas despues)")
        m = re.match(r"^([A-Za-z_]\w*)\s*(\|\||&&|;|\||&)", linea)
        if m and i > 1 and any("<<"+m.group(1) in l or "<<'"+m.group(1) in l or '<<"'+m.group(1) in l for l in limpias[max(0,i-60):i-1]):
            fallo(p, i, "operador tras el delimitador de cierre de un heredoc (familia bash 3.2)")
        if "`" in linea and "<<" in linea and "<<<" not in linea:
            fallo(p, i, "heredoc dentro de backticks (bash 3.2)")
        sin_cadenas = re.sub(r"'[^']*'|\"[^\"]*\"", "''", linea)
        for patron, msg in BASH4 + GNU:
            # ${arr[@]} y ${var^^} viven dentro de comillas: linea entera
            if re.search(patron, linea if "\\$\\{" in patron else sin_cadenas):
                if "stat -c" in linea and "stat -f" in linea:
                    continue
                fallo(p, i, msg)
        if re.search(r"\bstat\s+-c", sin_cadenas) and "stat -f" not in linea:
            fallo(p, i, "stat -c (GNU; macOS usa stat -f) sin caida BSD en la misma linea")
        if (es_sh or es_zsh) and re.search(BASHISMOS, linea):
            fallo(p, i, f"bashismo en script con shebang {'sh' if es_sh else 'zsh'}: en macOS sh es bash 3.2 en modo POSIX y zsh no tiene PIPESTATUS/read -d")
        if "PIPESTATUS" in linea and i > 1:
            previa = limpias[i-2]
            if ";" in previa and "|" not in previa.split(";")[-1]:
                fallo(p, i, "PIPESTATUS tras un ; : mide el ultimo comando, no el anterior al ; (captura $? justo despues)")

# ---------- Lua ----------
def sin_cadenas_lua(t):
    salida, i, n = list(t), 0, len(t)
    def blanquear(a, b):
        for k in range(a, min(b, n)):
            if salida[k] != "\n": salida[k] = " "
    while i < n:
        m = re.match(r"--\[(=*)\[|\[(=*)\[", t[i:])
        if m:
            eq = m.group(1) or m.group(2) or ""
            fin = t.find("]" + eq + "]", i + m.end())
            fin = n if fin < 0 else fin + len(eq) + 2
            blanquear(i, fin); i = fin; continue
        if t.startswith("--", i):
            fin = t.find("\n", i); fin = n if fin < 0 else fin
            blanquear(i, fin); i = fin; continue
        if t[i] in "\"'":
            j = i + 1
            while j < n and t[j] not in (t[i], "\n"):
                j += 2 if t[j] == "\\" else 1
            blanquear(i, min(j + 1, n)); i = j + 1; continue
        i += 1
    return "".join(salida)

LUA51 = [
    (r"\bgoto\b|::\w+::", "goto/etiqueta (Lua 5.2+)"),
    (r"//", "division entera // (Lua 5.3+)"),
    (r"<<|>>", "desplazamiento bitwise (Lua 5.3+)"),
    (r"(?<![~<>=!&|])&(?![&])|(?<![|])\|(?![|])", "bitwise & / | (Lua 5.3+; en LuaJIT usa bit.*)"),
    (r"(?<![~=<>])~(?!=)", "bitwise ~ (Lua 5.3+)"),
    (r"<\s*(const|close)\s*>", "<const>/<close> (Lua 5.4+)"),
    (r"\butf8\s*\.", "utf8.* (Lua 5.3+)"),
    (r"\bmath\.(type|tointeger|ult|maxinteger|mininteger)\b", "math.* de Lua 5.3+"),
    (r"\bstring\.(pack|unpack)\b", "string.pack/unpack (Lua 5.3+; LuaJIT no lo trae, love.data.* si)"),
    (r"\btable\.(move|pack)\b", "table.move/pack (Lua 5.3+/5.2+)"),
    (r"\bbit32\s*\.", "bit32.* (Lua 5.2; LuaJIT usa bit.*)"),
    (r"\brawlen\b|\bpackage\.searchpath\b|\bcoroutine\.(isyieldable|close)\b", "funcion de Lua 5.2+/5.3+"),
    (r"[^\x00-\x7f]", "no-ASCII fuera de cadenas/comentarios: identificador invalido en Lua 5.1"),
]

def revisar_lua(p, indice_bases):
    datos = p.read_bytes()
    if datos.startswith(b"\xef\xbb\xbf"): aviso(p, 1, "BOM UTF-8 en Lua (LuaJIT lo tolera en loadfile, no en cadenas de require)")
    texto = datos.decode("utf-8", errors="replace")
    codigo = sin_cadenas_lua(texto)
    es_test = "tests" in p.parts
    for i, linea in enumerate(codigo.splitlines(), 1):
        for patron, msg in LUA51:
            if es_test and "string.pack" in msg:
                continue  # los tests corren en Lua 5.4 de la VM, no en LOVE
            if re.search(patron, linea):
                fallo(p, i, msg)
        if re.search(r"\btable\.unpack\b", linea) and not re.search(r"\bunpack\s+or\s+table\.unpack\b|\btable\.unpack\s+or\s+unpack\b", linea):
            fallo(p, i, "table.unpack sin caida a unpack global (en LuaJIT table.unpack es nil)")
    for m in re.finditer(r"string\.format\s*\(\s*[\"'][^\"']*%[-+ #0-9.*]*[aA]", texto):
        fallo(p, texto.count("\n", 0, m.start()) + 1, "string.format %a (Lua 5.2+; usa %.17g, exacto para doubles)")
    for m in re.finditer(r"\\z|\\u\{", texto):
        fallo(p, texto.count("\n", 0, m.start()) + 1, "escape \\z o \\u{} en cadena (Lua 5.2+/5.3+)")
    # require: punteado duro tiene que existir, caso exacto (el .love
    # y Android distinguen mayusculas aunque el disco del Mac no).
    for m in re.finditer(r"(V\.require|require)\s*\(?\s*[\"']([^\"']+)[\"']", texto):
        nombre, linea = m.group(2), texto.count("\n", 0, m.start()) + 1
        if not re.fullmatch(r"[\w./-]+", nombre) or not codigo[m.start():m.start()+3].strip():
            continue  # require dentro de comentario/cadena, no codigo
        contexto = texto[max(0, m.start() - 80):m.start()]
        opcional = "pcall" in contexto
        if re.match(r"(src|data)\.", nombre):
            ruta = RAIZ / (nombre.replace(".", "/") + ".lua")
            if not ruta.exists() and not (RAIZ / nombre.replace(".", "/") / "init.lua").exists():
                (aviso if opcional else fallo)(p, linea, f"require {nombre!r} sin fichero {rel(ruta) if ruta.is_relative_to(RAIZ) else ruta} (caso exacto)")
        elif nombre.startswith("mods."):
            resto = nombre[5:].replace(".", "/") + ".lua"
            if not (RAIZ / "mod_overrides" / resto).exists() and not opcional:
                fallo(p, linea, f"require {nombre!r} sin fichero mod_overrides/{resto} (caso exacto)")
        elif "/" not in nombre and "." not in nombre and nombre not in ("ffi", "bit", "io", "os", "string", "table", "math", "coroutine", "debug", "package", "love"):
            if nombre not in indice_bases:
                (aviso if opcional else fallo)(p, linea, f"V.require {nombre!r} sin ningun {nombre}.lua en el repo")
            elif len(indice_bases[nombre]) > 1 and not opcional:
                aviso(p, linea, f"V.require {nombre!r} ambiguo: {len(indice_bases[nombre])} ficheros con ese nombre")

def main():
    todos = list(ficheros())
    scripts = [p for p in todos if p.suffix in (".sh", ".command")
               or (p.suffix == "" and p.stat().st_size < 200000 and p.read_bytes()[:2] == b"#!"
                   and re.search(rb"(bash|/sh|zsh)", p.read_bytes()[:60]))]
    luas = [p for p in todos if p.suffix == ".lua"]
    indice = {}
    for p in luas:
        if "tests" not in p.parts:
            indice.setdefault(p.stem, []).append(p)
    n = 0
    if MODO in ("--todo", "--scripts"):
        for p in scripts:
            if p.name in ("auditoria_sintaxis.py",):
                continue
            revisar_script(p); n += 1
        if n == 0: fallos.append("FALLO: ningun script comprobado; OK sin mirar nada no vale")
        print(f"scripts comprobados: {n} (bash -n con {'/bin/bash' if Path('/bin/bash').exists() else 'bash'})")
    if MODO in ("--todo", "--lua"):
        for p in luas:
            revisar_lua(p, indice)
        if not luas: fallos.append("FALLO: ningun .lua comprobado")
        print(f"lua comprobados: {len(luas)}")
    for a in avisos: print(a)
    for f in fallos: print(f)
    if fallos:
        print(f"auditoria_sintaxis: {len(fallos)} fallo(s), {len(avisos)} aviso(s)")
        return 1
    print(f"auditoria_sintaxis: OK ({len(avisos)} aviso(s))")
    return 0

if __name__ == "__main__":
    sys.exit(main())
