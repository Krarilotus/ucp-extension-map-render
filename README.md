# Map Render

A UCP3 module for Stronghold Crusader and Crusader Extreme 1.41. It gives other modules the
game's map picture: one binding, resolved on first use, and a drawing phase for layers on it. It
does nothing by itself; without a layer it patches nothing.

## API (for modules)

```lua
local render = modules["map-render"]
local view = render:binding()      -- raises an error when the game code was not found
render:addLayer(routine)           -- a code address, entered with `call`
render:addScreenLayer(routine)     -- the same, on the screen after a zoom module's resampling
render:removeScreenLayer(routine)  -- takes that screen layer out again (between frames)
local run = render:layerPhase()    -- for a zoom module, see below
local screen = render:screenPhase() -- for a zoom module, see below
```

`binding()` returns addresses (and one function):

| Field | What |
|---|---|
| `marker` | renderMap's marker pixel code (`mov ecx, [surface] / ...`), for modules that patch its mouse operands |
| `surface` | the map surface pointer |
| `pitch` | bytes per surface row (0x1FB0) |
| `camX`, `camY` | the map picture's offset on the surface |
| `viewX`, `viewY` | the view's scroll position on the map, in pixels of the game's normal view (the world position of the picture's top left corner) |
| `zoomedOut` | not 0 in the game's zoomed-out view, where one map picture pixel is two pixels of the normal view |
| `resX`, `resY` | the screen size |
| `menuBar` | 2 when the menu bar is hidden |
| `colorMode` | 0x565 or 0x555 |
| `timeGetTime` | the import slot of timeGetTime |
| `scale` | a dword: map picture pixels per screen pixel (16.16, 0x10000 = 1) |
| `zoom` | a dword: screen pixels per map pixel of the game's normal view (16.16; 0.5 in the zoomed-out view at 1:1) |
| `smooth` | a dword: 1 when the picture is resampled by blending neighbouring pixels, 0 when by taking one |
| `anchorX`, `anchorY` | dwords: the screen point a zoom keeps in place, in pixels from the map area's top-left (-1 = the map area's middle) |
| `mapArea()` | width and height of the map on the screen |

A zoom module that draws the picture at another size and resamples it to the screen writes
`scale`, `zoom` and `smooth`, and when it starts a zoom, `anchorX` and `anchorY`. Without one they
stay 1, 1, 0 and -1, also in the game's own
zoomed-out view. When the picture is shrunk by taking pixels (`smooth` 0), screen column j shows
one picture column from `j * scale` up to (not including) `(j + 1) * scale`, and the same for rows.

The map picture starts at `[surface] + [camY] * pitch + [camX] * 2` and is `mapArea()` times
`scale` big.

## Layers

A layer routine draws on the map picture after the map and before what is drawn after it: the
grid overlays, the screen texts and chat, the menus and the HUD. It may change every register but
esp. The phase runs in `renderDisplayElements`, after its `timeGetTime` call (the first call after
`renderMap`).

A module that holds `renderDisplayElements` back calls the routine from `layerPhase()` at that
point instead. The layers then run on the picture as the game drew it, and
`renderDisplayElements` does not run them again that frame. Smooth Zoom does this at every zoom,
so the screen texts and chat come after the overlays and its enlargement.

A screen layer routine draws on the map area of the screen as it will be shown: from
`[surface] + [camY] * pitch + [camX] * 2`, `mapArea()` big, one pixel per screen pixel, where
one pixel is 1 / `zoom` map pixels of the game's normal view. Its cost does not grow with a zoom
module's picture size. Screen layers run after the layers, with the same register rules.

A zoom module that resamples the picture calls the routine from `screenPhase()` each frame after
the resampling (also when it draws at 1:1). From the first call of `screenPhase()` on, the layer
phase no longer runs the screen layers; without such a module they run right after the layers.

## Game sites

Found with `core.AOBScan`; each matches once in both 1.41 executables (Crusader
`Stronghold Crusader.exe`, Extreme `Stronghold_Crusader_Extreme.exe`). A miss raises one ERROR
naming Map Render, and the modules that use it stay off.

| Name | Where (Crusader / Extreme) | Use |
|---|---|---|
| `picture` | renderMap, the marker pixel under the mouse (0x4E8FA7 / 0x4E9337) | Read: surface pointer (+2), row size from `imul` (+43). |
| `res` | the camera and screen size reader (0x470610 / 0x470830) | Read: camera x/y, screen width/height; menu bar and colour mode are fields of the same struct, the view's scroll position and zoomed-out flag fields of the camera's struct. |
| `rde` | renderDisplayElements (0x4AF700 / 0x4AF870) | Read: the timeGetTime import (+4). Patched with the first layer: the 6-byte `je` at +0x16 becomes a jump to the phase, which runs the layers and takes the same branch. |
