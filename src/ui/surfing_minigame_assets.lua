-- src/ui/surfing_minigame_assets.lua
-- Resolución de las hojas gráficas del minijuego Pikachu Surf.
--
-- Fuente canónica de las hojas en una instalación solo Azul: el mod
-- morebuildings las trae en
--   mods/morebuildings/expansion/pikachu_house_beach/assets/minigame/
-- y esa es la única copia; aquí no se duplican assets, solo se resuelve
-- la ruta. Antes el fork solo buscaba en las rutas generadas de Amarilla
-- (yellow/assets/generated/minigame/ y assets/generated/minigame/), así
-- que la puerta de la casa dejaba abrir con las hojas del mod pero el
-- minijuego abría sin fondo ni sprites.
--
-- Orden de búsqueda: primero la caché generada de la versión activa
-- (Amarilla extrae las suyas de su ROM), después la ruta generada sin
-- prefijo y por último la copia del mod Azul. Si una hoja no aparece en
-- ninguna ruta se registra el motivo en el log, nunca en silencio.

local Assets = {}

-- Hojas que exige el minijuego, con el campo que ocupan en la instancia.
Assets.SHEETS = {
  { field = "bg",      filename = "surf_1a.png" },
  { field = "ob",      filename = "surf_1b.png" },
  { field = "intro",   filename = "surf_1c.png" },
  { field = "titleBg", filename = "title_bg.png" },
}

-- Ruta canónica de las hojas dentro del mod Azul instalado.
Assets.MOD_DIR = "mods/morebuildings/expansion/pikachu_house_beach/assets/minigame/"

-- Rutas candidatas para una hoja, en orden de preferencia.
function Assets.candidatePaths(filename, prefix)
  return {
    (prefix or "yellow/") .. "assets/generated/minigame/" .. filename,
    "assets/generated/minigame/" .. filename,
    "yellow/assets/generated/minigame/" .. filename,
    Assets.MOD_DIR .. filename,
  }
end

-- Carga las cuatro hojas. Devuelve una tabla campo -> imagen (o nil) y
-- la lista de hojas que faltan, para que quien llama decida la caída.
function Assets.load(game)
  local images = {}
  local missing = {}
  if not (love and love.graphics and love.graphics.newImage) then
    for _, sheet in ipairs(Assets.SHEETS) do
      missing[#missing + 1] = sheet.filename
    end
    print("[pikachu-surf] sin love.graphics: no se pueden cargar las hojas del minijuego")
    return images, missing
  end

  local prefix = "yellow/"
  local okVersion, GameVersion = pcall(require, "src.core.GameVersion")
  if okVersion and GameVersion and GameVersion.cachePrefix then
    prefix = GameVersion.cachePrefix(game and game.version) or prefix
  end

  for _, sheet in ipairs(Assets.SHEETS) do
    local found = nil
    local foundPath = nil
    for _, path in ipairs(Assets.candidatePaths(sheet.filename, prefix)) do
      local ok, img = pcall(love.graphics.newImage, path)
      if ok and img then
        found, foundPath = img, path
        break
      end
    end
    images[sheet.field] = found
    if found then
      print(("[pikachu-surf] hoja %s cargada desde %s"):format(sheet.filename, foundPath))
    else
      missing[#missing + 1] = sheet.filename
      print(("[pikachu-surf] falta la hoja %s: no está en la caché de Amarilla ni en %s")
        :format(sheet.filename, Assets.MOD_DIR))
    end
  end
  return images, missing
end

return Assets
