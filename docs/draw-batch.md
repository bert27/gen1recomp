# Lotes de dibujo (`mod.mesher:submitDrawBatch` y `drawBatch*`)

Contrato para el frente mod. El fork registra una vez mallas,
texturas y shader con su lista de draws; por fotograma el mod
hace **una** llamada y el motor envía los draws en bloque sin
volver al mod por draw. Requiere el permiso `mesh` del manifiesto,
igual que el resto de `mod.mesher`.

## Qué es y qué no es

- La compactación (descartar ocultas, fusionar rangos contiguos,
  agrupar si el orden no importa, decidir binds y envíos de
  modelo) la hace Rust (`tm_draw_batch_compact` en
  `libterrarium_mesher`) cuando la dylib trae el símbolo, y si no
  el fork en Lua con **idéntica semántica**. La vía real viaja en
  `stats.via` (`"nativo"` o `"lua"`) y el motivo en
  `stats.motivo`. Nunca se vende como nativo si no lo es.
- **No es GL/Metal crudo desde Rust.** LÖVE no expone el VBO/VAO
  de un `Mesh`, el id GL de una textura, el programa de un
  `Shader` ni el FBO de un `Canvas`, y cambiar el pipeline por
  detrás desincronizaría su estado cacheado. Los draws los sigue
  enviando `love.graphics` en el hilo principal. Lo que
  desaparece es el Lua del mod draw a draw y los binds/envíos
  repetidos. El número de `love.graphics.draw` solo baja cuando
  hay rangos contiguos fusionables o agrupado; la geometría ya
  fusionada no se fusiona más.

## Dos vías, mismo motor

- `submitDrawBatch(pase, lote)`: envío inmediato de la lista ya
  decidida, para pases cuyas entradas se recrean cada fotograma
  (terreno, árboles) y para el horneado de sombras estáticas.
  Es el contrato que los frentes mod ya traen preparado.
- `drawBatchRegister/Execute`: registro único y máscara de
  visibilidad por fotograma, para conjuntos estables.

### submitDrawBatch (inmediato)

```lua
local ok, res = mod.mesher:submitDrawBatch(pase, lote)
-- pase = "terreno" | "arboles" | "sombras-estatica"
-- true, { draws = N, vertices = V [, cambiosShader = C] }
-- false, "motivo"  -- validación: sin haber dibujado nada
```

Terreno/árboles: `lote = { version = 1, pase = pase, items = {
{ tipo = "rango"|"simple", mesh =, texture =, first =, count =,
vertices = }, ... } }`. El mod deja shader/uniformes/canvas
puestos; el motor no los toca, asigna la textura solo si difiere
y restaura la anterior, pone el rango, dibuja y limpia el rango.
Sin fusionar: `draws = #items`.

Sombras estáticas: `lote = { version = 1, pase =
"sombras-estatica", lightVP = mat16, shaders = { descarte =,
opaco =, instanciado =, opacoInstanciado = }, items = { ... } }`
con items `simple` (`mesh, texture, model, opaque, vertices`) o
`instanciado` (`mesh, texture, modelos, n, opaque, vertices`).
El motor elige variante por item, envía `lightVP` una vez por
variante usada y `model` solo cuando cambia (por valor), no
asigna textura en opacos, restaura la textura previa en
descarte y suelta los atributos por instancia. El shader queda
en la última variante usada: el mod cierra el pase como hoy. Si
fallara a mitad, el mod puede repetir el lote entero por Lua: el
lienzo guarda la profundidad mínima y es idempotente.

## API registrada

```lua
local ok, via, motivo = mod.mesher:drawBatchAvailable()
-- ok=false: no usar; motivo nombra la causa exacta.
-- via="nativo"|"lua": quién compacta. Con "lua" el resultado
-- dibujado es el mismo; solo cambia quién compacta.

local batchId, err = mod.mesher:drawBatchRegister({
  name = "terreno-fusionado",   -- [%w_%-]+, máx. 48, para logs
  shader = shaderOrNil,         -- nil = shader vigente al ejecutar
  orderIndependent = false,     -- true solo si el orden no
                                -- cambia el resultado (sombras)
  entries = {
    { mesh = mesh,              -- Mesh de LÖVE (obligatorio)
      texture = texOrNil,       -- nil = dejar la de la malla
      first = 1,                -- primer índice, 1-based
      count = 0,                -- índices; 0 = malla entera
      instances = 0,            -- >0 = drawInstanced
      model = mat16OrNil },     -- todas las entradas o ninguna
    -- 1..8192 entradas
  },
})
-- nil, err si algo no valida: no se registra nada a medias.

local ok, err = mod.mesher:drawBatchUpdate(batchId, entries)
-- Sustituye las entradas atómicamente: si la lista nueva falla,
-- el lote anterior sigue intacto. Mismo shader/nombre/orden.

local drawn, statsOrErr, statsParcial =
  mod.mesher:drawBatchExecute(batchId, {
    visible = nil,        -- nil=todas; cadena de bytes, tabla
                          -- 1/0 o ByteData, 1 por entrada
    uniforms = {          -- lista ordenada, opcional; reutilizar
      { name = "pull", value = 0 },          -- número/vec/mat
      { name = "model", row = mat16 },       -- matriz row-major
      { name = "snowMap", texture = tex },   -- textura
    },
    textureOverride = nil, -- textura efectiva para todas
    modelUniform = "model",-- uniform del modelo por entrada
  })

mod.mesher:drawBatchRelease(batchId)            -- idempotente
mod.mesher:drawBatchInvalidateTextures()        -- ver abajo
local st = mod.mesher:drawBatchStats()
```

## Semántica de errores (exacta)

- `nil, err` en register/update/execute = **no se ha dibujado
  nada**. El mod va por su camino exacto de siempre y loguea el
  motivo una vez por causa. Nunca un pase a medias disfrazado.
- Execute valida todo antes del primer draw: lote y dueño,
  longitud de visibilidad, shader/mallas/texturas liberados,
  uniformes presentes en el shader. Un fallo ahí es `nil, err`.
- Si un draw falla a mitad pese a la prevalidación, devuelve
  `drawn > 0, err, stats`. El mod **no debe redibujar el pase
  entero** (duplicaría lo ya dibujado); loguea y sigue.
- Sin permiso `mesh`: las sondas responden `false` con motivo y
  las demás funciones lanzan el refuse que nombra el permiso,
  como el resto de la fachada. En un fork viejo las funciones
  son `nil`: sondar con `type(mod.mesher.drawBatchExecute) ==
  "function"` antes de usar, como ya se hace con el mesher.
- `POKEPORT_NO_DRAW_BATCH=1` apaga el sistema entero para
  bisectar; la sonda lo nombra.

## Estado que toca y qué debe hacer el mod

- Shader: si el lote trae shader, el motor lo activa, envía
  uniformes y modelos, dibuja y **restaura el shader anterior**.
  Canvas, profundidad, blend, scissor y transformada son del
  mod: el lote dibuja con el estado vigente, como hoy.
- Textura y rango quedan asignados en la malla (como hoy con
  `setTexture`/`setDrawRange`). El motor recuerda lo último que
  asignó por malla y no reasigna si no cambia. Si el mod hace
  `setTexture`/`setDrawRange` sobre una malla registrada fuera
  del lote, debe llamar `drawBatchInvalidateTextures()` o usar
  otra malla (el patrón `shadowMesh` ya hace esto).
- Uniformes: el bloque lo manda solo el lote, con deduplicado
  del motor. Si el mod manda esos mismos uniformes por su
  cuenta entre lotes, su caché (p. ej. la de `VoxelDraw`) y la
  del motor pueden divergir: o el uniform va siempre en el
  bloque, o el mod invalida su caché tras execute. El modelo
  por entrada invalida el `modelUniform` del bloque.
- Referencias: el lote retiene mallas/texturas/shader/modelos
  con referencia fuerte hasta `drawBatchRelease` o update. No
  liberar objetos registrados; para soltarlos, release primero.
- Hilo principal solamente, como todo `love.graphics`.

## Adopción recomendada por pase

1. **Terreno fusionado** (`merged_terrain_pass`): un lote por
   grupo atlas+shader, entradas = runs ya coalescidos o
   secciones con visibilidad por fotograma; `textureOverride`
   con el atlas vigente; uniformes del `beginTerrainBatch`
   actual en el bloque. Orden dependiente.
2. **Árboles fusionados** (`TreeMergedPass`): lote por conjunto
   fusionado, entradas = secciones, visibilidad por caja;
   uniformes de `beginBatch` (modelo identidad, pull, snug,
   sway) en el bloque. Orden dependiente.
3. **Sombras estáticas** (`ShadowMap` cola estática): lote
   `orderIndependent = true` por variante de shader, modelo por
   caster, `lightVP` en el bloque. El agrupado por
   textura/malla/modelo y el envío de modelo solo al cambiar
   sustituyen la cola y su vaciado en Lua. La capa dinámica
   instanciada ya va en pocos draws: no tocarla en la primera
   pasada.

En los tres casos el camino exacto actual queda como fallback
ante `nil, err`, sin borrarlo en esta fase.

## Logs

`stats` por ejecución: `name, generation, entries` (vía
`drawBatchStats`), `visible, draws, drawn, coalesced, binds`
(setTexture reales), `modelSends, via, motivo`. El motor expone
además la línea `[lotes-dibujo] via=… lotes=… entradas=…
ejecuciones=… draws=… fusionados=… binds=… modelos=…
fallbacks=…` para `ritmo.log` junto a `[gpu]`. La ganancia se
mide en la sesión del Mac con esa línea y el span de dibujo de
`[gpu]`, no se promete de antemano.

## Personajes (segunda fase)

Dos pases nuevos del mismo `submitDrawBatch`:

- `personajes-sprite`: grupos de cartas sprite ya fusionados
  en una malla, un item `rango` por grupo/textura con el
  estado del pase ya puesto por el mod. Misma semántica
  simple que terreno/árboles (restaura textura/rango por
  item, `draws = #items`). Solo entra con coat/wet a cero en
  todos los grupos; con nieve/lluvia el mod dibuja por grupo
  en Lua como hoy y el log lo nombra (`motivoNativo=coat-wet-por-grupo`).
- `personajes`: secuencia ordenada de items
  `uniforme|textura|estado|dibujo` de un personaje Stadium,
  ejecutada en bloque en ese orden exacto (la profundidad
  depende de él: no se reordena ni se fusiona).
  `lote = { version = 1, pase = "personajes", shader =,
  instancias = nil|N, items = { ... } }`; `instancias`
  aplica a todo `dibujo` sin el suyo (bandada instanciada).
  Validación completa antes del primer item; uniforme que el
  shader no tiene se omite y se cuenta en `omitidos`, como el
  `sendUniform` del mod. Fallo a mitad: `false, motivo,
  { drawn =, aplicados = }`; con `drawn = 0` el mod puede
  repetir la secuencia por Lua (reenviar uniformes/estado es
  idempotente), con `drawn > 0` no debe repetir el segmento.
  La textura no se restaura: el mod anota en su caché las de
  los items aplicados.

Lo que no entra en el lote (barreras que el mod ejecuta en su
sitio exacto entre segmentos): huesos/pose, combinador N64,
especie/billboard y envoltura de textura, por sus cachés
propias. La puerta sigue siendo la de la grabación del lote
maestro/cola persistente: batalla, arena, ataques
(battleFx), retrato y fuego de cola nunca graban ni
reproducen, así que nunca llegan a este pase; los singles
sin grabación siguen por el Lua exacto. Logs:
`[lote-personajes] pase=… via=nativo|lua drawsNativo=…
drawsLua=… segmentos=… barreras=… motivo=…` y
`[lote-nativo] pase=personajes-sprite …`, más
`drawsNativo/drawsLua/motivoNativo` en `[sprites-lote]`.

## Casters Stadium sueltos (tercera fase)

- `sombras-dinamica-stadium`: secuencia exacta de los casters
  sueltos del pase dinámico de sombras del overworld (jugador,
  seguidor, NPC y salvajes de especie única) como items de datos
  (uniformes `modelMatrix`/huesos/`gait`/`skinEnabled` y dibujos
  con textura), ejecutada en bloque por
  `DrawBatchSubmitShadowDynamic.lua`. Validación completa antes
  del primer draw; shader solo al cambiar, `lightVP` una vez por
  shader, uniformes repetidos omitidos, textura restaurada tras
  cada draw. Fallo a mitad devuelve `drawn>0` y el mod redibuja
  exacto (el lienzo dinámico lequal+replace es idempotente).
  Draws GPU los mismos que sueltos; baja el Lua→motor. Log del
  mod: `[sombras-casters-lote] … drawsAntes=drawsDespues …`.
