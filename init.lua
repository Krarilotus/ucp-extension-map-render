-- Map Render
--
-- The game's map picture for other modules, resolved once on first use:
--
--   * binding(): where the map picture is, its size and pixel format, and a scale a zoom module
--     sets while it draws the picture at another size.
--   * addLayer(routine): a drawing phase on the map picture, after the map and before the
--     overlays drawn after it, the screen texts and chat, the menus and the HUD. It runs in
--     renderDisplayElements after its timeGetTime call, which is the first call after renderMap.
--   * layerPhase(): for a module that holds renderDisplayElements back (Smooth Zoom does, so the
--     screen texts come after the overlays and its enlargement). Calling this routine there runs
--     the layers on the picture as the game drew it; renderDisplayElements then does not run them
--     again that frame.
--   * addScreenLayer(routine): a drawing phase on the map area of the screen as it will be shown:
--     after the layers, and after a zoom module resampled the picture to the screen. Without a
--     zoom module it runs right after the layers.
--   * removeScreenLayer(routine): takes a screen layer out again.
--   * screenPhase(): for a zoom module that resamples the picture: calling this routine after the
--     resampling runs the screen layers; from the first call of screenPhase() on, the layer phase
--     no longer runs them.
--
-- Without a layer, nothing is patched.

local M = {}

local AOB = {
  -- renderMap: the marker pixel under the mouse (surface, camera + mouse), then the row size
  picture = "8B 0D ? ? ? ? 8B 93 80 00 00 00 89 4B 74 03 15 ? ? ? ? 8B 8B 84 00 00 00 03 D2 01 53 74 "
    .. "03 0D ? ? ? ? 8B 43 74 69 C9 ? ? ? ?",
  -- the camera and the screen size
  res = "83 EC 20 A1 ? ? ? ? 8B 15 ? ? ? ? 89 04 24 03 C2 56 8B F1 8B 0D ? ? ? ? 89 44 24 0C A1 ? ? ? ?",
  -- renderDisplayElements: push ecx / push esi / call [timeGetTime] / mov esi,[elements] /
  -- xor ecx,ecx / cmp esi,ecx / mov [esp+4],eax / je end
  rde = "51 56 FF 15 ? ? ? ? 8B 35 ? ? ? ? 33 C9 3B F1 89 44 24 04 0F 84",
}

local MAX_LAYERS = 8
-- the phase's data: +0 done this frame, +4 the layer routines (0 ends the list), then 1 when a
-- zoom module runs the screen layers, then the screen layer routines (0 ends the list)
local DONE, LIST = 0x00, 0x04
local CLAIMED = LIST + 4 * (MAX_LAYERS + 1)
local SLIST = CLAIMED + 4
local DATA_SIZE = SLIST + 4 * (MAX_LAYERS + 1)

local RUN = [[
  mov dword [DONE], 1
  pushad
  mov esi, LIST
mr_loop:
  mov eax, [esi]
  test eax, eax
  jz mr_end
  push esi
  call eax
  pop esi
  add esi, 4
  jmp mr_loop
mr_end:
  cmp dword [CLAIMED], 0
  jne mr_done
  call SRUN
mr_done:
  popad
  ret
]]

-- Runs the screen layers (keeps every register).
local SCREEN = [[
  pushad
  mov esi, SLIST
ms_loop:
  mov eax, [esi]
  test eax, eax
  jz ms_end
  push esi
  call eax
  pop esi
  add esi, 4
  jmp ms_loop
ms_end:
  popad
  ret
]]

-- Replaces `je end` (after `cmp esi, ecx`) in renderDisplayElements.
local HOOK = [[
  pushfd
  cmp dword [DONE], 0
  jne mr_skip
  call RUN
mr_skip:
  mov dword [DONE], 0
  popfd
  je RDE_EMPTY
  jmp RDE_BACK
]]

local function fail(msg) error(msg, 0) end

local function scan(name)
  local ok, address = pcall(core.AOBScan, AOB[name])
  if not ok or address == nil or address == 0 then fail("could not find " .. name) end
  return address
end

local function u32(address) return core.readInteger(address) & 0xFFFFFFFF end

local function s32(address)
  local v = u32(address)
  if v >= 0x80000000 then v = v - 0x100000000 end
  return v
end

local B                 -- the binding
local resolveError
local rde
local P                 -- phase data
local run               -- address of the layer routine runner
local srun              -- address of the screen layer routine runner
local screenCount = 0
local hooked = false
local count = 0

local function resolve()
  local picture = scan("picture")
  local res = scan("res")
  rde = scan("rde")
  local b = {
    marker = picture,
    surface = u32(picture + 2),
    pitch = u32(picture + 43),
    camX = u32(res + 4),
    resX = u32(res + 10),
    camY = u32(res + 24),
    resY = u32(res + 33),
    timeGetTime = u32(rde + 4),
  }
  -- window struct: resX is +0x38, the menu bar flag +0xD0 (2 = no menu bar), the colour mode
  -- +0x54 (0x565 or 0x555), the map surface pointer +0xD8
  b.menuBar = b.resX + 0x98
  b.colorMode = b.resX + 0x1C
  -- viewport struct: camX is +0x80; the view's scroll position in pixels of the game's normal
  -- view is +0x78 (x) and +0x7C (y), the zoomed-out flag +0x90
  b.viewX, b.viewY, b.zoomedOut = b.camX - 8, b.camX - 4, b.camX + 0x10
  if b.camY ~= b.camX + 4 or b.resY ~= b.resX + 4 then fail("the camera or screen size is not where expected") end
  if b.surface ~= b.resX + 0xA0 then fail("the window struct does not line up") end
  if b.pitch ~= 0x1FB0 then fail("the map surface has an unknown row size") end
  -- a zoom module's state, 1 / 1 / 0 without one: map picture pixels per screen pixel (16.16),
  -- screen pixels per map pixel of the game's normal view (16.16) and whether the picture is
  -- resampled by blending neighbouring pixels (1) or by taking one (0), then the point a zoom
  -- keeps in place (screen pixels from the map area's top-left; -1 = its middle)
  local state = core.allocate(20, true)
  b.scale, b.zoom, b.smooth = state, state + 4, state + 8
  b.anchorX, b.anchorY = state + 12, state + 16
  core.writeInteger(b.scale, 0x10000)
  core.writeInteger(b.zoom, 0x10000)
  core.writeInteger(b.smooth, 0)
  core.writeInteger(b.anchorX, -1)
  core.writeInteger(b.anchorY, -1)
  -- the map area on the screen: the screen without the menu bar
  b.mapArea = function()
    local w, h = s32(b.resX), s32(b.resY)
    if s32(b.menuBar) ~= 2 then h = h - 128 end
    return w, h
  end
  return b
end

---The map picture's binding, resolved on the first call. Raises an error when the game code was
---not found. Fields: `marker` (renderMap's marker pixel code), `surface` (address of the map
---surface pointer), `pitch` (bytes per surface row), `camX`, `camY` (addresses of the picture's
---offset on the surface), `viewX`, `viewY` (addresses of the view's scroll position in pixels of
---the game's normal view), `zoomedOut` (address, not 0 in the game's zoomed-out view, where one
---picture pixel is two of those), `resX`, `resY` (addresses of the screen size), `menuBar` (address, 2 =
---no menu bar), `colorMode` (address, 0x565 or 0x555), `timeGetTime` (address of its import),
---`scale` (address of a dword: map picture pixels per screen pixel, 16.16), `zoom` (address of a
---dword: screen pixels per map pixel of the game's normal view, 16.16), `smooth` (address of a
---dword: 1 when the picture is resampled by blending), `anchorX`, `anchorY` (addresses of
---dwords: the screen point a zoom keeps in place, in pixels from the map area's top-left; -1 =
---the map area's middle) and `mapArea()` (width and height of the map on the screen).
function M:binding()
  if B then return B end
  if resolveError then error(resolveError, 0) end
  local ok, result = pcall(resolve)
  if not ok then
    resolveError = "Map Render: " .. tostring(result)
    log(ERROR, resolveError)
    error(resolveError, 0)
  end
  B = result
  return B
end

local function phase()
  if run then return end
  M:binding()
  P = core.allocate(DATA_SIZE, true)
  srun = core.allocateAssembly(SCREEN, { SLIST = P + SLIST })
  run = core.allocateAssembly(RUN, { DONE = P + DONE, LIST = P + LIST, CLAIMED = P + CLAIMED, SRUN = srun })
end

---Address of the routine that runs the layers now and marks them done for this frame.
function M:layerPhase()
  phase()
  return run
end

---Address of the routine that runs the screen layers now. A zoom module calls it each frame after
---it resampled the picture to the screen; from the first call of screenPhase() on, the layer
---phase no longer runs the screen layers.
function M:screenPhase()
  phase()
  core.writeInteger(P + CLAIMED, 1)
  return srun
end

-- The first layer of either kind puts the phase into renderDisplayElements.
local function installPhase()
  phase()
  if not hooked then
    local site = rde + 0x16
    if core.readByte(site) & 0xFF ~= 0x0F or core.readByte(site + 1) & 0xFF ~= 0x84 then
      error("Map Render: renderDisplayElements has been changed by another module", 0)
    end
    local hook = core.allocateAssembly(HOOK, {
      DONE = P + DONE, RUN = run,
      RDE_EMPTY = (site + 6 + s32(site + 2)) & 0xFFFFFFFF, RDE_BACK = site + 6,
    })
    core.writeCode(site, { core.jmpTo(hook), 0x90 })
    hooked = true
  end
end

---Adds a layer: `routine` is entered with `call`, may change every register but esp, and
---returns with `ret`.
function M:addLayer(routine)
  if type(routine) ~= "number" then error("Map Render: addLayer needs a code address", 0) end
  if count >= MAX_LAYERS then error("Map Render: at most " .. MAX_LAYERS .. " layers", 0) end
  installPhase()
  core.writeInteger(P + LIST + 4 * count, routine)
  count = count + 1
end

---Adds a screen layer: `routine` draws on the map area of the screen (from `[surface] + [camY] *
---pitch + [camX] * 2`, `mapArea()` big, one pixel per screen pixel) after the layers and after a
---zoom module's resampling. It is entered with `call`, may change every register but esp, and
---returns with `ret`.
function M:addScreenLayer(routine)
  if type(routine) ~= "number" then error("Map Render: addScreenLayer needs a code address", 0) end
  if screenCount >= MAX_LAYERS then error("Map Render: at most " .. MAX_LAYERS .. " screen layers", 0) end
  installPhase()
  core.writeInteger(P + SLIST + 4 * screenCount, routine)
  screenCount = screenCount + 1
end

---Takes out a screen layer added with addScreenLayer; true when it was there. Call it between frames.
function M:removeScreenLayer(routine)
  for k = 0, screenCount - 1 do
    if core.readInteger(P + SLIST + 4 * k) & 0xFFFFFFFF == routine & 0xFFFFFFFF then
      -- the later ones move up, the list's closing zero with them
      for j = k, screenCount - 1 do
        core.writeInteger(P + SLIST + 4 * j, core.readInteger(P + SLIST + 4 * (j + 1)))
      end
      screenCount = screenCount - 1
      return true
    end
  end
  return false
end

function M:enable(config) end

function M:disable(config) end

return M
