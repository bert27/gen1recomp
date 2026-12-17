#!/usr/bin/env python3
"""Corre tests/test_diagonal_motor.lua con lua del sistema o lupa."""
import os, shutil, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
TEST = os.path.join(HERE, "test_diagonal_motor.lua")
for lua in ("lua", "lua5.4", "lua5.3", "luajit", "lua5.1"):
    exe = shutil.which(lua)
    if exe:
        sys.exit(subprocess.call([exe, TEST, ROOT]))
try:
    from lupa import LuaRuntime
except ImportError:
    print("Sin lua ni lupa: instala lua o `pip install lupa`.")
    sys.exit(2)
lua = LuaRuntime(unpack_returned_tuples=True)
lua.execute("arg = {[0]=%r, %r}" % (TEST, ROOT))
lua.execute("local e=os.exit; os.exit=function(c) error('__exit__'..(c or 0)) end")
try:
    lua.execute(open(TEST, encoding="utf-8").read())
except Exception as exc:
    msg = str(exc)
    if "__exit__" in msg:
        sys.exit(int(msg.rsplit("__exit__", 1)[1].strip().split()[0]))
    print("ERROR", msg); sys.exit(1)
