# Subida GPU de mallas (cola del motor, permiso `mesh`)

Los workers de `MeshWorker` construyen la geometría fuera del hilo
principal y la entregan como `ByteData`, pero `love.graphics` solo existe
en el hilo principal (restricción de LÖVE): `newMesh` / `setVertices` /
`setVertexMap` caen siempre en el hilo que dibuja. Esta cola
(`src/mods/GpuUpload.lua`) es el batch del motor para esa subida: el mod
envía bloques terminados y recoge el `Mesh` listo, y el motor bombea el
trabajo troceado en la holgura del cap (tras `present()`, sin tocar
`love.run`/shell 4) o cuando el mod llama `uploadPump` con su presupuesto.

No es un contexto GL compartido ni un VBO adoptable: LÖVE no expone el VBO
de un `Mesh`, no permite crear objetos gráficos en un worker y un dibujo
GL crudo obligaría a replicar shader/estado/canvas por plataforma
(OpenGL en escritorio, GLES en Android/Anbernic, sin GL en iOS/LÖVE 12).
Mismos vértices, mismos índices, mismo `usage`: no se recorta nada.

## Fachada (`mod.mesher`, permiso `mesh`)

```lua
if mod.mesher:uploadAvailable() then
  local handle, err = mod.mesher:uploadSubmit(clave, {
    format = Voxel3D.FORMAT,          -- el mismo de newMesh
    blocks = {                        -- ByteData o string, ya terminados
      { data = vertsByteData, byteOffset = 0, nVerts = nQuads * 4 },
    },
    quadIndices = true,               -- patrón 0,1,2,0,2,3 cacheado
    usage = "static",
    pool = false,                     -- opt-in: reutilizar mallas
  }, { class = "visible", priority = distancia })
  -- cada fotograma (o dejar que la holgura del cap lo bombee):
  local res = mod.mesher:uploadPoll(handle)
  if res.status == "ok" then mesh = res.mesh
  elseif res.status == "error" then -- fallback: finish() síncrono del mod
  end
end
```

- `uploadAvailable()` — `false` sin permiso, sin gráficos o con
  `POKEPORT_NO_GPU_UPLOAD=1` (apagado para bisectar en campo).
- `uploadSubmit(clave, spec, opts)` — dedupe por clave; `opts.class` es
  `visible`/`neighbor`/`prefetch` (lo cercano al personaje manda) y
  `opts.priority` desempata (menor primero). Devuelve `nil, err` ante
  cualquier especificación inválida: nunca crashea.
- `uploadPoll(handle)` — `pending` / `ok` (con `mesh`, consumo único) /
  `error` / `cancelled`.
- `uploadPump(presupuestoMs)` — bombeo explícito del mod; siempre avanza
  al menos un trozo si hay trabajo.
- `uploadNow(spec)` — batch síncrono, para pantallas de carga.
- `uploadCancel(handle)` / `uploadBumpEpoch()` — cambio de mapa: lo
  encolado se tira y lo en curso se aborta en el siguiente trozo.
- `uploadRelease(mesh, format, usage)` — devuelve la malla al pool (solo
  si se creó con `pool = true`); si no entra, la libera de verdad.
- `uploadStats()` — cola, bytes, ms totales/de holgura, peor trozo, pool.

## Cómo bombea

- Tras `present()` en `main.lua` (wrapper existente, `love.run` intacto):
  fracción acotada (35 %, techo 4 ms) de la holgura estimada por
  `FramePacing.slack`, porque el slice de GC gasta de la misma holgura.
  El plan de pacing se calcula después con el reloj avanzado, así que el
  sleep se acorta solo. Sin trabajos, el coste es una comprobación.
- Trozo adaptativo de `setVertices`: 64 KiB inicial, crece hasta 512 KiB
  si el trozo sale barato y se encoge si duele. El exceso sobre el
  presupuesto queda acotado a un trozo.
- Índices quad cacheados en el motor (uint16 y uint32, buffer creciente
  rellenado por FFI si está, `love.data.pack` si no): no se regeneran
  por malla.
- Pool opcional por cubeta potencia de dos con `setDrawRange` y techo de
  VRAM retenida (`POKEPORT_GPU_POOL_MB`, 24 MB por defecto). Apagado por
  defecto: sobrescribir un `Mesh` `static` puede salir más caro que crear
  uno nuevo según el driver; se activa y se mide, no se impone.

## Fallback

Sin permiso, sin cola o con error de un trabajo, el mod sigue con su
`finish()` síncrono de siempre. La cola no cambia la geometría: si el
resultado difiriera, es un bug de la cola, no un modo de calidad.
