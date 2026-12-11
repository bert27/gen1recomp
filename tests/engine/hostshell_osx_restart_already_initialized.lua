-- macOS restart must re-exec the binary instead of love.event.quit("restart").
--
-- quit("restart") re-runs love.boot in the same process and LÖVE 11.5 dies
-- in love.filesystem.init ("already initialized"): closing the game window
-- (or any return-to-launcher) while a game runs crashed the 2026-12-11
-- developer run with exactly that error, after the game had been playing
-- in CERULEAN_CITY. The Linux branch already works around the same failure
-- with execv (AppImage); macOS had no branch and fell through to the
-- in-process restart. See HostShell.restart().
--
--   lua tests/engine/hostshell_osx_restart_already_initialized.lua

package.path = "./?.lua;./?/init.lua;" .. package.path

local T = require("tests.harness")
local check, eq = T.check, T.eq

local EXE = "/Users/albertb/Library/Caches/pokemon3d-mac-developer/love.app/Contents/MacOS/love"
local FORK_DIR = "/Volumes/externo1tb/pokemon-decomp/build/mac-developer/gen1recomp"
local ARGV = { "--fused", FORK_DIR }

-- A real execv never returns on success, so the fake throws a sentinel to
-- prove control never reaches the quit("restart") fallthrough.
local EXECV_OK = {}
local execCalls = {}
local execMode = "ok"
local cdefs = {}

local fakeFfi = { os = "OSX" }
function fakeFfi.cdef(s) cdefs[#cdefs + 1] = s end
function fakeFfi.new(ct)
  local t = { _ctype = ct }
  return t
end
function fakeFfi.cast(_, v) return v end
fakeFfi.C = {
  execv = function(path, argv)
    local args = {}
    local i = 0
    while argv[i] ~= nil do
      args[#args + 1] = argv[i]
      i = i + 1
    end
    execCalls[#execCalls + 1] = { path = path, args = args }
    if execMode == "ok" then error(EXECV_OK) end
    return -1
  end,
}
package.loaded.ffi = fakeFfi

local quits = {}
love = {
  system = { getOS = function() return "OS X" end },
  filesystem = {
    getExecutablePath = function() return EXE end,
    isFused = function() return true end,
    getSource = function() return FORK_DIR end,
  },
  event = {
    quit = function(...)
      quits[#quits + 1] = { n = select("#", ...), arg = (...) }
    end,
  },
}

local savedArg = arg
arg = { [0] = EXE, "--fused", FORK_DIR }

local HostShell = require("src.core.HostShell")

local function reset()
  for i = #execCalls, 1, -1 do execCalls[i] = nil end
  for i = #quits, 1, -1 do quits[i] = nil end
  for i = #cdefs, 1, -1 do cdefs[i] = nil end
  execMode = "ok"
  HostShell.restarting = false
end

-- 1. Happy path: the new process takes over, the old one never quits
--    in-process (a successful execv never returns).
reset()
local ok, err = pcall(HostShell.restart)
check(ok == false and err == EXECV_OK, "successful execv never returns from restart")
check(HostShell.restarting == true, "restarting flag set before the exec")
eq(#execCalls, 1, "restart execs exactly once")
eq(execCalls[1] and execCalls[1].path, EXE, "execv gets the defused love binary")
eq(#(execCalls[1] and execCalls[1].args or {}), 3, "argv is exe + the original args")
eq(execCalls[1] and execCalls[1].args[1], EXE, "argv[0] is the exe")
eq(execCalls[1] and execCalls[1].args[2], "--fused", "argv keeps --fused")
eq(execCalls[1] and execCalls[1].args[3], FORK_DIR, "argv keeps the fork dir")
eq(#quits, 0, "no in-process quit after a successful exec")
check(#cdefs == 1 and cdefs[1]:find("execv", 1, true) ~= nil, "execv declared via cdef")

-- 2. execv fails (returns -1): fall back to the old in-process restart,
--    no worse than before.
reset()
execMode = "fail"
HostShell.restart()
eq(#execCalls, 1, "failed exec still attempted once")
eq(#quits, 1, "failed exec falls back to one quit")
eq(quits[1] and quits[1].arg, "restart", "fallback is the in-process restart")

-- 3. No FFI at all: same fallback, no exec attempted.
reset()
package.loaded.ffi = nil
local realRequire = require
_G.require = function(name)
  if name == "ffi" then error("module 'ffi' not found") end
  return realRequire(name)
end
HostShell.restart()
_G.require = realRequire
eq(#execCalls, 0, "without FFI nothing is execed")
eq(#quits, 1, "without FFI falls back to one quit")
eq(quits[1] and quits[1].arg, "restart", "fallback is the in-process restart")
package.loaded.ffi = fakeFfi

-- 4. No command line recorded (arg missing): never exec with a guessed
--    argv; fall back instead.
reset()
arg = nil
HostShell.restart()
eq(#execCalls, 0, "without arg nothing is execed")
eq(#quits, 1, "without arg falls back to one quit")
eq(quits[1] and quits[1].arg, "restart", "fallback is the in-process restart")
arg = { [0] = EXE, "--fused", FORK_DIR }

-- 5. No executable path anywhere: fall back instead of execing "".
reset()
love.filesystem.getExecutablePath = function() return nil end
arg = { "--fused", FORK_DIR }
HostShell.restart()
eq(#execCalls, 0, "without an exe path nothing is execed")
eq(#quits, 1, "without an exe path falls back to one quit")
eq(quits[1] and quits[1].arg, "restart", "fallback is the in-process restart")

arg = savedArg

T.finish("hostshell_osx_restart_already_initialized")
