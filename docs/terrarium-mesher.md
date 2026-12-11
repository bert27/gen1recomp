# TERRARIUM native mesher (engine side)

First-party engine code, not a mod. The engine loads the TERRARIUM Rust
mesher (`terrarium_mesher`, v0.2.0) with `ffi.load` and exposes it to
permissioned mods as the curated, data-only facade `mod.mesher` -- the same
pattern as `Gen1Tls` (`src/net/Gen1Tls.lua`) and the ShaderFX bridge
(`src/render/ShaderFX.lua`, `tools/shaderfx-bridge/`). Upstream will not
accept `native` in mods (`docs/shaderfx.md:18-19`); this lives in the
`bert27/gen1recomp` fork, behind the opt-in `mesh` permission.

## Why A1-bis (engine Lua + FFI) and not a Rust `luaopen_*`

The binding is engine Lua that reuses the tested mod-side loader
(`native/terrarium_mesher/lua/terrarium_mesher.lua` in `bert27/pokemon3d`).
No new compiled code, no Lua C API dependency in the crate, no new build
step: the `tm_*` core is untouched. A Rust `luaopen_terrarium_mesher`
remains possible later without changing the facade. The engine already
uses FFI in its own code (`conf.lua`, `Gen1Tls`, `ShaderFX`, `ChipSynth`);
only mods are denied it (`src/mods/Sandbox.lua`).

## Files

| File | What it does |
|---|---|
| `src/mods/NativeMesher.lua` | Loader + binding. `install()` at boot, `available()` / `version()` / `loadError()`, the `api` table the Loader binds. Never leaks `ffi`, cdata, pointers or paths. |
| `src/mods/Manifest.lua` | `mesh` added to `Manifest.PERMISSIONS` (one line; validation is automatic). |
| `src/mods/Loader.lua` | Binds `mod.mesher` in `_api`, next to `mod.steps` / `mod.job`. Without the permission: `available() == false`, calls refuse naming `"mesh"`. |
| `main.lua` | `pcall(require("src.mods.NativeMesher").install())` next to `Gen1Tls.install()` in `love.load`, before any mod boots. |
| `scripts/build.sh` | `bundle_terrarium_mesher()` + call in `build_mac()` (`.dylib` into `Contents/MacOS`). Non-fatal: a build without it runs the Lua mesher. |
| `tests/mod_mesher_tests.lua` | Manifest + loader wiring + negative controls; native smoke test when `TERRARIUM_MESHER_LIB` points at a built library. |

## Facade contract (`mod.mesher`, permission `mesh`)

Call style is colon, like `mod.fetch:get(...)` / `mod.job:run(...)`:
`mod.mesher:terrainInto(...)`. Every pass returns `nQuads[, nSkipped]` or
`nil, err`. A missing library is never a crash: `available()` is `false`
and the mod keeps its Lua mesher.

| Function | Notes |
|---|---|
| `available()` | Library loaded and version-checked (`0.2.0`). |
| `version()` | `"0.2.0"` or `nil`. |
| `loadError()` | Short failure reason, or `nil`. Never names filesystem paths (the full detail stays engine-side in `NativeMesher.loadDetail()`). |
| `terrainInto(tiles, heights, skip, w, h, opts, vertsOut, idxOut, topH)` | `tiles` u16, `heights` f32, `skip` u8 or `nil`, `topH` f32 or `nil`. Argument order mirrors the mod-side loader. Returns `nQuads, nSkipped[, vertsOut, idxOut]`. |
| `wallsInto(inp, w, h, vertsOut, idxOut)` | `inp` table: `heights, topH, tiles, tileMap, hasRun, runH, runFront, runNorth, upright, shapeClass, skipSideWall` + `outdoor/isUrban/isBeach` + `opts` fields. Returns `nQuads, nSkipped[, vertsOut, idxOut]`. |
| `waterInto(inp, w, h, opts, bedVerts, bedIdx, surfVerts, surfIdx)` | `inp` table: `water, bed, bedH, bedTile, bedShade, heights, shore, clear, surfTile, deep, waterBase`. Returns `nBed, nSurf[, ...]`. |
| `roofsInto(inp, w, h, opts, vertsOut, idxOut)` | `inp` table: `hasRun, runH, rise, extent, front, north, roofRows, tileMap, tiles, heights`. Returns `nQuads[, vertsOut, idxOut]`. |
| `quadsInto(quads, groundAO, vertsOut, idxOut)` | `quads`: list of `{ c = {{x,y,z} x4}, uv = {{u,v} x4}, shade = number or {x4}, sky = nil/true/false }`. Returns `nQuads[, vertsOut, idxOut]`. |
| `fillQuadIndices(nQuads, idxOut)` | Writes `0,1,2,0,2,3` per quad. Returns the index buffer. |
| `resolveChunk(spec)` | **Whole-map resolution, engine side (opcion 2).** Runs the same cell-resolution loop as the mod's `MeshNativePass` (PR #57) HERE, in engine Lua with FFI, and returns the finished geometry as a list of blocks `{ target = 1\|2, verts, idx, n }` (`target` 1 = main sink, 2 = water sink; `verts`/`idx` are `ByteData` in the game, cdata in tests without `love.data`). `spec = { map, S, tw, th, r, isUrban, isBeach, waterShore, grassBaseShade, waterBase, tick, masks }` — the same context `MeshNativePass.tryRun` builds, minus the sinks; `S`/`waterShore`/`map` are passed by reference, never copied. Returns `nil, err` on a bad spec or a failed pass (never a crash; the mod falls back to Lua). |
| `maxQuads(w, h)` / `maxWallQuads(w, h, maxBands)` / `maxRoofQuads(w, h)` / `maxWaterQuads(w, h)` | Output sizing queries. |
| `setThreads(n)` / `numThreads()` | Rayon pool. `0` = auto. Serial passes are the default; `_par` is intentionally not exposed (the measured win is the serial core). |

Inputs are **LÖVE `ByteData` (zero-copy via `Data:getFFIPointer`) or plain
Lua tables** (copied to cdata inside the engine). Outputs are **`ByteData`
the caller preallocates and reuses**, or `nil` to auto-allocate: terrain
allocates the `maxQuads` bound; walls/water/roofs first do a counting call
and allocate the exact size. A `ByteData` output feeds the mesh directly
with the project's existing sink code (`Mesh:setVertices(data)` /
`Mesh:setVertexMap(data, "uint32", n)`, as in TERRARIUM's `MeshSink.lua`).

Validation: `w`/`h` are positive integers with `w*h <= MAX_CELLS`
(16M); every `ByteData` is size-checked against the grid before any
pointer is dereferenced; the Rust side re-checks dims and caps
(`TM_ERR_DIMS` / `TM_ERR_SMALL_BUFFER`). The mesh itself (`newMesh` /
`setVertices` / `setVertexMap` / draw) stays in the main thread, in the
mod; Rust only produces vertices. No `love.thread` worker sees this
binding (a `mod.job` worker is a fresh state with the same sandbox);
registering it in `job_worker.lua` is the later B2 phase.

### `resolveChunk`: lifetime contract and sizing

The output buffers are **reused by grid size** (one cached set per
`W x H`, like the FFI hook reuses its cdata): a fresh `ByteData` per call
would cost ~17 ms (25 MB per chunk, mostly walls at the `W*H*4*bands`
bound). The returned blocks are therefore **only valid until the next
`resolveChunk` call**; the mod must finish the mesh (`finish()`) before
the next chunk, which `ChunkMesher.build` already guarantees. The
`idx` buffers follow the standard per-quad pattern (`0,1,2,0,2,3`,
verified in the crate); a sink that regenerates indices may ignore
them. Measured in the VM harness (LuaJIT, synthetic maps at real
scale): the resolver equals the FFI hook on identical data
(R24 2.25 ms vs 2.33 ms; Celeste 3.75 ms vs 3.65 ms, median of 3 runs),
and beats the table-passing path (1.87/2.75 ms on flat grids); see
`capa2/opcion2/harness/bench_resolve.lua`. The absolute in-game number
(R24 -> Celeste load) still has to be measured on the Mac.

## Library resolution (Mac first)

`NativeMesher` tries, in order: `$TERRARIUM_MESHER_LIB`, then per-OS
names under each source dir (`love.filesystem.getSource()`,
`getSourceBaseDirectory()`, `getWorkingDirectory()`, `arg[0]`'s dir),
plus `../MacOS/` next to each (fused `.app`: the base dir is
`Contents/Resources`, the library ships in `Contents/MacOS`), then the
save dir, then the bare name (system loader / Android `jniLibs`). Names:

| OS | File |
|---|---|
| macOS | `libterrarium_mesher.dylib` |
| Windows | `terrarium_mesher.dll` |
| Linux | `libterrarium_mesher.so` |
| Android | `libterrarium_mesher.so` (bare name via `jniLibs/<abi>/`) |

The library lives **next to the executable / in the `.app` / in the APK /
in the port, never inside the `.love`** (`ffi.load` cannot load from
inside the zip). The crate's source of truth stays in `bert27/pokemon3d`
(`native/terrarium_mesher/`); it is not vendored here in Fase 1, so the
fork never drifts from the mod's crate. `scripts/build.sh` bundles a
prebuilt library when `TERRARIUM_MESHER_<PLAT>`, `dist/native/<plat>/`
or `TERRARIUM_MESHER` points at one (`TERRARIUM_MESHER_REQUIRED=1` turns
the warning into an error).

## Mac dev build (hito Fase 1)

On the Mac that already builds the game (Yols's):

```sh
# 1. The engine: this fork, branch feat/terrarium-mesher-native
git clone https://github.com/bert27/gen1recomp.git
cd gen1recomp && git checkout feat/terrarium-mesher-native

# 2. The library, from the pokemon3d crate (arm64)
cd /path/to/pokemon3d/native/terrarium_mesher
cargo build --release --target aarch64-apple-darwin
# -> target/aarch64-apple-darwin/release/libterrarium_mesher.dylib

# 3. Dev run: drop the .dylib next to the engine executable (or set the
#    override) and boot the game from the fork with TERRARIUM installed
cp target/aarch64-apple-darwin/release/libterrarium_mesher.dylib \
   /path/to/gen1recomp/
#    ... or: TERRARIUM_MESHER_LIB=/path/to/libterrarium_mesher.dylib
```

The game log must show the mod-side line `[NATIVE] mesher del motor
activo (0.2.0)` (logged by TERRARIUM's `NativeMesher.lua` when
`mod.mesher:available()` is true). If it shows the Lua fallback instead,
`mod.mesher:loadError()` in the same log names the reason.

## In-game measurement (the gate before Windows/Anbernic)

Same route as the Fase 0 benchmark, dev build, Mac: Ruta 24 ->
Ciudad Celeste, watching the map-load time (mesher slice) with the native
mesher active vs the Lua fallback. **If the in-game load time does not
confirm >= 2x, stop before Windows/Anbernic and bring the number.**
The native mesher only attacks construction stutter; it does not fix
sustained 15-30 fps in cities (draw calls / GPU / update).

## Fase 2 (not this branch)

- Windows: `terrarium_mesher.dll` next to the exe
  (`TERRARIUM_MESHER_WIN_X64` / `dist/native/win-x64/`; `build.sh`
  call in `build_win`, mirroring the Mac one).
- Anbernic RG35XXSP/RG34XXSP: `libterrarium_mesher.so` (aarch64) in the
  port with `LD_LIBRARY_PATH` (`build-rg34xxsp.sh`, `libs.aarch64/`,
  same as the ShaderFX bridge).
- Android: `.so` in `jniLibs/arm64-v8a/` (bare-name resolution is the
  same mechanism the ShaderFX bridge already uses; needs one real APK
  test).
- iOS: no `.so` at runtime; static link + `ffi.C` only (like ShaderFX),
  or stay on Lua. Deferred (highest cost).
- B2: register the binding inside `job_worker.lua` so `mod.job` workers
  can mesh off the main thread.

## Security notes

- The facade never returns `ffi`, cdata, pointers, handles or paths.
  `loadError()` is truncated before the `"; looked in ..."` tail.
- `mod.mesher` functions validate every size before dereferencing; a
  hostile mod can at worst make a call fail with `nil, err` -- it cannot
  aim a write outside the `ByteData` it supplied (bounds-checked here
  and again in Rust).
- A Rust panic aborts the process (`panic = "abort"` in the crate):
  same trust level as the ShaderFX bridge. A crash inside `dlopen`
  has no quarantine file (Gen1Tls-simple); add one if it ever bites.
- The Lua mesher fallback stays forever until the native path covers
  every pass and is proven on every target platform. The voxel angle is
  untouched: this changes how vertices are produced, never how they look.
