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
# Falla cerrado tambien con el modo: un --script mal escrito no puede
# salir OK sin comprobar nada (antes: ni scripts ni lua, 0 fallos).
if MODO not in ("--todo", "--scripts", "--lua"):
    print(f"FALLO: modo desconocido {MODO!r}; usa --scripts, --lua o ninguno")
    sys.exit(2)
EXCLUIR = {".git", "target", "versiones", "node_modules", "__pycache__"}
fallos, avisos = [], []

def rel(p): return str(p.relative_to(RAIZ))
def fallo(p, linea, msg): fallos.append(f"FALLO {rel(p)}:{linea}: {msg}")
def aviso(p, linea, msg): avisos.append(f"AVISO {rel(p)}:{linea}: {msg}")

def ficheros():
    for dirpath, dirs, nombres in os.walk(RAIZ):
        # Los .app de build/ son lanzadores fuente de doble clic
        # (Mac-Developer.app/Contents/MacOS/Mac-Developer): se auditan.
        # El resto de .app (gen1recomp.app, love.app empaquetado) es
        # binario de terceros y queda fuera.
        en_build = Path(dirpath).relative_to(RAIZ).parts[:1] == ("build",)
        dirs[:] = [d for d in dirs if d not in EXCLUIR
                   and not (d.endswith(".app") and not en_build)]
        for n in nombres:
            yield Path(dirpath) / n

# ---------- shell ----------
BASH4 = [
    (r"\b(declare|local|typeset|readonly)\s+-[A-Za-z]*[Alung]\b", "declare/local -A/-l/-u/-n/-g (bash 4+)"),
    (r"\b(mapfile|readarray|coproc)\b", "mapfile/readarray/coproc (bash 4+)"),
    (r"\$\{[^}]*(\^\^|,,|@[QEPAKa][}])", "${var^^}/${var,,}/${var@Q} (bash 4+)"),
    (r"&>>|\|&|(?<![0-9&])&>(?![>&])", "&> / &>> / |& (bash 4+; usa >fichero 2>&1)"),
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
]
GNU = [
    (r"\bgrep\b[^|;]*\s-[A-Za-z]*P\b|--perl-regexp", "grep -P (GNU; el de macOS no lo trae)"),
    (r"\bsed\b[^|;]*\s-i(?!\s*['\"])", "sed -i sin '' (GNU; BSD exige argumento)"),
    (r"\bsed\b[^|;]*\s-[A-Za-z]*r\b", "sed -r (GNU; BSD usa -E)"),
    (r"\bdate\b[^|;]*\s-d\b|\bdate\b[^|;]*%N", "date -d / %N (GNU; BSD no)"),
    (r"\breadlink\s+-f|\bfind\b[^|;]*-printf|\bsort\b[^|;]*\s-V\b|\bhead\s+-n\s+-|\bmktemp\b[^|;]*--|\bbase64\s+-w|\bdu\s+-b|\bxargs\b[^|;]*\s-[A-Za-z]*r\b", "opcion GNU que BSD/macOS no trae"),
    (r"(?<![\w/.-])(timeout|flock|realpath|nproc|md5sum|sha256sum)\b", "comando ausente en macOS de serie"),
]
# local no es bashismo aqui: lo traen sh de macOS (bash POSIX), dash y zsh.
BASHISMOS = r"<\(|>\(|\[\[|\bpipefail\b|<<<|\$\{[^}]*//|PIPESTATUS|\bsource\s"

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
        # $((a<<b)) es desplazamiento aritmetico, no heredoc: sin esto
        # las lineas siguientes se blanqueaban y no se auditaban.
        sin_aritmetica = re.sub(r"\$\(\([^)]*\)\)", "", linea)
        if "<<" in sin_aritmetica and "<<<" not in sin_aritmetica and not linea.lstrip().startswith("#"):
            # << dentro de una cadena de grep no abre heredoc, pero
            # una ruta entrecomillada antes si: cat > "$f" <<'EOF'
            # (ayudante de run.sh, wrapper zig) quedaba sin blanquear
            # y el cuerpo se auditaba como codigo del script padre.
            sin_cadenas = re.sub(r"'[^']*'|\"[^\"]*\"", "", sin_aritmetica)
            for m in re.finditer(r"<<-?\s*(['\"]?)([A-Za-z_]\w*)\1", linea):
                if "<<" not in sin_cadenas:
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
    es_sh = bool(re.search(r"/(sh|dash|ksh)\b|env (sh|dash|ksh)\b", shebang)) and "bash" not in shebang
    es_zsh = "zsh" in shebang
    # Comandos GNU sondeados con command -v en el propio script: su
    # uso posterior tiene caida (prepare_content_editor.sh elige
    # shasum o sha256sum); avisar, no fallar en rojo permanente.
    sondeados = set(re.findall(r"command -v ([A-Za-z0-9_-]+)", texto))
    bash = "/bin/bash" if Path("/bin/bash").exists() else "bash"
    r = subprocess.run([bash, "-n", str(p)], capture_output=True, text=True)
    if r.returncode != 0:
        fallo(p, 1, f"bash -n ({bash}): {r.stderr.strip()[:200]}")
    limpias = sin_heredocs(lineas)
    # Cuerpos de heredoc que son scripts generados (ayudante de
    # cierre): se ejecutan con el mismo bash 3.2, asi que un
    # heredoc dentro de $(...) ahi dentro tambien cuenta.
    for i, (cruda, limpia) in enumerate(zip(lineas, limpias), 1):
        if not limpia and re.search(r"\$\([^)]*<<-?\s*['\"]?[A-Za-z_]", cruda):
            fallo(p, i, "heredoc dentro de $(...) en script generado por heredoc (bash 3.2)")
    for i, linea in enumerate(limpias, 1):
        if linea.lstrip().startswith("#"):
            continue
        # Familia heredoc en sustitucion: nada tras el delimitador en
        # la linea de apertura dentro de $(...) o backticks, y ningun
        # operador en la linea del delimitador de cierre.
        if ("$(" in linea or "`" in linea) and "<<" in linea and "<<<" not in linea:
            # Regla del repo: heredoc dentro de $(...) prohibido entero.
            # Con algo tras el delimitador es el syntax error de run.sh
            # 1671; sin nada, el cuerpo con ) o comillas tambien rompe
            # el parseo de bash 3.2. Antes solo se cazaba lo primero.
            fallo(p, i, "heredoc dentro de $(...) o backticks (bash 3.2 lo parsea mal; usa fichero temporal o python3 - con stdin)")
        m = re.match(r"^([A-Za-z_]\w*)\s*(\|\||&&|;|\||&)", linea)
        if m and i > 1 and any("<<"+m.group(1) in l or "<<'"+m.group(1) in l or '<<"'+m.group(1) in l for l in limpias[max(0,i-60):i-1]):
            fallo(p, i, "operador tras el delimitador de cierre de un heredoc (familia bash 3.2)")
        if "`" in linea and "<<" in linea and "<<<" not in linea:
            fallo(p, i, "heredoc dentro de backticks (bash 3.2)")
        sin_cadenas = re.sub(r"'[^']*'|\"[^\"]*\"", "''", linea)
        # Comentario al final de linea: no es codigo (echo ok # mapfile).
        sin_cadenas = re.sub(r"\s#.*$", "", sin_cadenas)
        for patron, msg in BASH4 + GNU:
            # ${arr[@]} y ${var^^} viven dentro de comillas: linea entera
            m = re.search(patron, linea if "\\$\\{" in patron else sin_cadenas)
            if m:
                if "stat -c" in linea and "stat -f" in linea:
                    continue
                # GNU con caida en la misma linea (readlink -f || realpath
                # || echo) o sondeado con command -v: aviso, no fallo.
                if patron in [g for g, _ in GNU] and (
                        "||" in sin_cadenas
                        or any(c in sondeados for c in
                               re.findall(r"[A-Za-z0-9_-]+", m.group(0)))):
                    aviso(p, i, msg + " (con guarda/caida en el script)")
                    continue
                fallo(p, i, msg)
        # ${arr[@]} con set -u y array vacio revienta en bash 3.2,
        # pero si el array nace con elementos o hay guarda de
        # longitud antes, no puede estar vacio: antes era rojo
        # permanente en build/all.sh y generar.sh (arrays siempre
        # con elementos) y el auditor dejaba de usarse.
        for m_arr in re.finditer(r"\$\{([A-Za-z_]\w*)\[@\]\}", linea):
            nombre_arr = m_arr.group(1)
            antes = "\n".join(limpias[:i - 1])
            nace_lleno = re.search(r"(?m)^\s*(?:local\s+)?" + nombre_arr + r"=\(\s*[^)\s]", antes)
            guarda = re.search(r"\$\{#" + nombre_arr + r"\[@\]\}", antes)
            if "set -u" in texto or re.search(r"set\s+-[A-Za-z]*u", texto):
                if not nace_lleno and not guarda:
                    fallo(p, i, "${" + nombre_arr + "[@]}: array que puede estar vacio con set -u revienta en bash 3.2; usa ${" + nombre_arr + "[@]:-} o guarda de longitud")
        if re.search(r"\bnm\s+-[A-Za-z]*D\b", sin_cadenas):
            aviso(p, i, "nm -D: el nm de macOS (LLVM) lo trae y lee ELF; en un nm BSD clasico no existe")
        if re.search(r"\bstat\s+-c", sin_cadenas) and "stat -f" not in linea:
            fallo(p, i, "stat -c (GNU; macOS usa stat -f) sin caida BSD en la misma linea")
        # Sin cadenas: 'source folder' dentro de un echo no es bashismo.
        if (es_sh or es_zsh) and re.search(BASHISMOS, sin_cadenas):
            fallo(p, i, f"bashismo en script con shebang {'sh' if es_sh else 'zsh'}: en macOS sh es bash 3.2 en modo POSIX y zsh no tiene PIPESTATUS/read -d")
        if "PIPESTATUS" in linea and i > 1:
            previa = limpias[i-2]
            if ";" in previa and "|" not in previa.split(";")[-1]:
                fallo(p, i, "PIPESTATUS tras un ; : mide el ultimo comando, no el anterior al ; (captura $? justo despues)")

# ---------- Windows: .bat / .ps1 del editor ----------
# El lanzador de Windows corre powershell.exe 5.1, no pwsh 7: la
# sintaxis nueva de PS7 parsea en la VM y revienta en el PC del usuario.
PS7 = [
    (r"\?\?", "?? null-coalescing (PowerShell 7+; 5.1 no lo parsea)"),
    (r"\?\.", "?. acceso nulo-condicional (PowerShell 7+)"),
    (r"\s\?\s[^:]+:", "operador ternario ? : (PowerShell 7+)"),
    (r"ForEach-Object\s+-Parallel", "ForEach-Object -Parallel (PowerShell 7+)"),
    (r"&&|\|\|", "&& / || encadenando comandos (PowerShell 7+; en 5.1 usa ; y $LASTEXITCODE)"),
    (r"^\s*clean\s*\{", "bloque clean (PowerShell 7.3+)"),
]

def revisar_windows(p):
    datos = p.read_bytes()
    texto = datos.decode("utf-8", errors="replace")
    tiene_bom = datos.startswith(b"\xef\xbb\xbf")
    if any(b > 127 for b in datos) and not tiene_bom:
        # PS 5.1 sin BOM lee ANSI y cmd.exe lee la pagina de codigos:
        # un acento en un comentario sale corrupto y en una cadena
        # puede romper el parseo. ASCII o BOM, nada intermedio.
        fallo(p, 1, "no-ASCII sin BOM: powershell 5.1/cmd lo leen en ANSI/pagina de codigos")
    if p.suffix.lower() == ".bat" and b"\n" in datos and b"\r\n" not in datos:
        # cmd.exe con LF solo puede no encontrar etiquetas goto.
        aviso(p, 1, ".bat con LF solo: necesita eol=crlf en .gitattributes (goto/etiquetas)")
    if p.suffix.lower() == ".ps1":
        for i, linea in enumerate(texto.splitlines(), 1):
            if linea.lstrip().startswith("#"):
                continue
            sin_cadenas = re.sub(r"'[^']*'|\"[^\"]*\"", "''", linea)
            sin_cadenas = re.sub(r"\s#.*$", "", sin_cadenas)
            for patron, msg in PS7:
                if re.search(patron, sin_cadenas):
                    fallo(p, i, msg)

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
    # Relativo a la raiz: si el checkout vive bajo una carpeta tests/
    # ajena, todo el repo quedaba exento de string.pack.
    es_test = "tests" in p.relative_to(RAIZ).parts
    lineas_codigo = codigo.splitlines()
    for i, linea in enumerate(lineas_codigo, 1):
        for patron, msg in LUA51:
            if es_test and "string.pack" in msg:
                continue  # los tests corren en Lua 5.4 de la VM, no en LOVE
            if "rawlen" in patron and re.search(r"\brawlen\s*=\s*rawlen\s+or\b", linea):
                continue  # caida 5.1 con guarda: rawlen nil en LuaJIT
            if re.search(patron, linea):
                fallo(p, i, msg)
        if re.search(r"\btable\.unpack\b", linea):
            # La caida puede ir en la linea anterior/siguiente
            # (local unpack = unpack or\n table.unpack).
            ventana = "\n".join(lineas_codigo[max(0, i - 2):i + 1])
            if not re.search(r"\bunpack\s+or\s+table\.unpack\b|\btable\.unpack\s+or\s+unpack\b", ventana):
                fallo(p, i, "table.unpack sin caida a unpack global (en LuaJIT table.unpack es nil)")
    for m in re.finditer(r"string\.format\s*\(\s*[\"'][^\"']*%[-+ #0-9.*]*[aA]", texto):
        fallo(p, texto.count("\n", 0, m.start()) + 1, "string.format %a (Lua 5.2+; usa %.17g, exacto para doubles)")
    for m in re.finditer(r"\\z|\\u\{", texto):
        fallo(p, texto.count("\n", 0, m.start()) + 1, "escape \\z o \\u{} en cadena (Lua 5.2+/5.3+)")
    # require: punteado duro tiene que existir, caso exacto (el .love
    # y Android distinguen mayusculas aunque el disco del Mac no).
    # Tambien la forma pcall(V.require, "X"): sin la coma, un require
    # opcional roto no se veia nunca.
    for m in re.finditer(r"(\bV\.require|\brequire)\s*(?:\(|,)?\s*[\"']([^\"']+)[\"']", texto):
        nombre, linea = m.group(2), texto.count("\n", 0, m.start()) + 1
        if not re.fullmatch(r"[\w./-]+", nombre) or not codigo[m.start():m.start()+3].strip():
            continue  # require dentro de comentario/cadena, no codigo
        contexto = texto[max(0, m.start() - 80):m.start()]
        opcional = "pcall" in contexto
        if re.match(r"(src|data)\.", nombre):
            ruta = RAIZ / (nombre.replace(".", "/") + ".lua")
            if not ruta.exists() and not (RAIZ / nombre.replace(".", "/") / "init.lua").exists():
                if not (RAIZ / nombre.split(".")[0]).exists():
                    # En el repo del mod, src.*/data.* viven en el fork:
                    # no verificable aqui, aviso en vez de rojo permanente.
                    aviso(p, linea, f"require {nombre!r}: se resuelve en el fork, no en esta raiz")
                else:
                    (aviso if opcional else fallo)(p, linea, f"require {nombre!r} sin fichero {rel(ruta) if ruta.is_relative_to(RAIZ) else ruta} (caso exacto)")
        elif nombre.startswith("mods."):
            resto = nombre[5:].replace(".", "/") + ".lua"
            if not (RAIZ / "mod_overrides" / resto).exists() and not (RAIZ / "mod_overrides" / resto[:-4] / "init.lua").exists():
                # Opcional con pcall tampoco en silencio: una via
                # muerta por nombre mal puesto es justo lo que hay
                # que ver (StadiumMon, src.core.Runtime...).
                (aviso if opcional else fallo)(p, linea, f"require {nombre!r} sin fichero mod_overrides/{resto} (caso exacto)" + (" (opcional pcall: via muerta si no es de otro mod)" if opcional else ""))
        elif "/" not in nombre and "." not in nombre and nombre not in ("ffi", "bit", "io", "os", "string", "table", "math", "coroutine", "debug", "package", "love"):
            if nombre not in indice_bases:
                (aviso if opcional else fallo)(p, linea, f"V.require {nombre!r} sin ningun {nombre}.lua en el repo")
            elif len(indice_bases[nombre]) > 1 and not opcional:
                aviso(p, linea, f"V.require {nombre!r} ambiguo: {len(indice_bases[nombre])} ficheros con ese nombre")

def main():
    todos = list(ficheros())
    scripts = [p for p in todos if p.suffix.lower() in (".sh", ".command", ".bash")
               or (p.suffix == "" and p.stat().st_size < 200000 and p.read_bytes()[:2] == b"#!"
                   and re.search(rb"(bash|/sh|zsh|dash)", p.read_bytes()[:60]))]
    windows = [p for p in todos if p.suffix.lower() in (".bat", ".ps1")]
    luas = [p for p in todos if p.suffix.lower() == ".lua"]
    indice = {}
    for p in luas:
        if "tests" not in p.relative_to(RAIZ).parts:
            indice.setdefault(p.stem, []).append(p)
    n = 0
    if MODO in ("--todo", "--scripts"):
        for p in scripts:
            if p.name in ("auditoria_sintaxis.py",):
                continue
            revisar_script(p); n += 1
        for p in windows:
            revisar_windows(p); n += 1
        if n == 0: fallos.append("FALLO: ningun script comprobado; OK sin mirar nada no vale")
        print(f"scripts comprobados: {n} ({len(windows)} bat/ps1; bash -n con {'/bin/bash' if Path('/bin/bash').exists() else 'bash'})")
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
