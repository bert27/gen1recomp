#!/usr/bin/env python3
"""Vectores de compactacion de lotes: espejo ejecutable.

La VM no tiene Lua ni cargo, asi que este espejo en Python
verifica el algoritmo y los vectores esperados que deben
cumplir las tres implementaciones: DrawBatchCompact.lua,
draw_batch.rs (compact_core) y este fichero. Si un vector
cambia, cambian las tres o ninguna. El harness Lua real es
tests/draw_batch_test.lua (raiz del fork, en Mac/CI).
"""
import sys

FLAG_SEND_MODEL = 1
FLAG_BIND_TEXTURE = 2


def compact(entries, visible=None, order_independent=False,
            override_tex=0):
    """entries: (mesh, tex, first, count, instances, model)."""
    def vis(i):
        return visible is None or visible[i] != 0

    def tex(e):
        return override_tex or e[1]

    if not order_independent:
        order = [i for i in range(len(entries)) if vis(i)]
    else:
        groups, seen = [], {}
        for i, e in enumerate(entries):
            if not vis(i):
                continue
            key = (tex(e), e[0], e[5])
            if key not in seen:
                seen[key] = []
                groups.append(seen[key])
            seen[key].append(i)
        order = [i for g in groups for i in g]
    draws, coalesced, binds, model_sends = [], 0, 0, 0
    prev_tex = prev_model = 0
    for i in order:
        e = entries[i]
        t = tex(e)
        if (draws and e[4] == 0 and draws[-1][3] == 0
                and entries[draws[-1][0] - 1][0] == e[0]
                and draws[-1][5] == t
                and draws[-1][6] == e[5]
                and e[3] > 0 and draws[-1][2] > 0
                and draws[-1][1] + draws[-1][2] == e[2]):
            last = list(draws[-1])
            last[2] += e[3]
            last[7] += 1
            draws[-1] = tuple(last)
            coalesced += 1
            continue
        flags = 0
        if t != 0 and t != prev_tex:
            flags |= FLAG_BIND_TEXTURE
            binds += 1
        if e[5] != 0 and e[5] != prev_model:
            flags |= FLAG_SEND_MODEL
            model_sends += 1
        if t != 0:
            prev_tex = t
        if e[5] != 0:
            prev_model = e[5]
        draws.append((i + 1, e[2], e[3], e[4], flags, t, e[5], 0))
    return draws, len(order), coalesced, binds, model_sends


VECTORS = [
    # (nombre, entradas, visible, order_ind, override, esperado)
    ("fusiona contiguos, oculta fuera",
     [(1, 1, 1, 6, 0, 0), (1, 1, 7, 6, 0, 0),
      (1, 1, 13, 6, 0, 0), (2, 1, 1, 6, 0, 0)],
     [1, 1, 0, 1], False, 0,
     ([(1, 1, 12, 0, 2, 1, 0, 1), (4, 1, 6, 0, 0, 1, 0, 0)],
      3, 1, 1, 0)),
    ("sin orden independiente no agrupa",
     [(1, 1, 1, 6, 0, 0), (2, 2, 1, 6, 0, 0),
      (1, 1, 7, 6, 0, 0)],
     None, False, 0,
     ([(1, 1, 6, 0, 2, 1, 0, 0), (2, 1, 6, 0, 2, 2, 0, 0),
       (3, 7, 6, 0, 2, 1, 0, 0)], 3, 0, 3, 0)),
    ("orden independiente agrupa y fusiona",
     [(1, 1, 1, 6, 0, 0), (2, 2, 1, 6, 0, 0),
      (1, 1, 7, 6, 0, 0)],
     None, True, 0,
     ([(1, 1, 12, 0, 2, 1, 0, 1), (2, 1, 6, 0, 2, 2, 0, 0)],
      3, 1, 2, 0)),
    ("modelos: envio solo al cambiar",
     [(1, 1, 1, 6, 0, 1), (2, 1, 1, 6, 0, 1),
      (3, 1, 1, 6, 0, 2), (4, 1, 1, 6, 0, 2)],
     None, False, 0,
     ([(1, 1, 6, 0, 3, 1, 1, 0), (2, 1, 6, 0, 0, 1, 1, 0),
       (3, 1, 6, 0, 1, 1, 2, 0), (4, 1, 6, 0, 0, 1, 2, 0)],
      4, 0, 1, 2)),
    ("override de textura sustituye a todas",
     [(1, 1, 1, 6, 0, 0), (1, 2, 7, 6, 0, 0)],
     None, False, 9,
     ([(1, 1, 12, 0, 2, 9, 0, 1)], 2, 1, 1, 0)),
    ("instancias no fusionan",
     [(1, 1, 1, 6, 4, 0), (1, 1, 7, 6, 4, 0)],
     None, False, 0,
     ([(1, 1, 6, 4, 2, 1, 0, 0), (2, 7, 6, 4, 0, 1, 0, 0)],
      2, 0, 1, 0)),
    ("count 0 (malla entera) no fusiona",
     [(1, 1, 1, 0, 0, 0), (1, 1, 1, 6, 0, 0)],
     None, False, 0,
     ([(1, 1, 0, 0, 2, 1, 0, 0), (2, 1, 6, 0, 0, 1, 0, 0)],
      2, 0, 1, 0)),
    ("todas ocultas: cero draws",
     [(1, 1, 1, 6, 0, 0)], [0], False, 0,
     ([], 0, 0, 0, 0)),
]


def main():
    failures = 0
    for name, entries, visible, oi, override, expected in VECTORS:
        got = compact(entries, visible, oi, override)
        ok = got == expected
        print(("ok - " if ok else "FAIL - ") + name)
        if not ok:
            failures += 1
            print("  esperado:", expected)
            print("  obtenido:", got)
    print(f"{len(VECTORS) - failures}/{len(VECTORS)} ok")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
