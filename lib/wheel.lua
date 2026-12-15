-- Homo Correctus: the mouse wheel over the waveform view does what it does in REAPER's arrange view.
-- (Adapted from Throw Editor's wheel.lua.)
--
-- REAPER's wheel is set up in its action list, as shortcuts of the actions
--   990 "View: Zoom horizontally (MIDI CC relative/mousewheel)"
--   988 "View: Scroll horizontally (MIDI CC relative/mousewheel)"
-- (main section; e.g. Mousewheel = zoom, Opt+Mousewheel / Shift+Mousewheel / HorizWheel = scroll on a Mac). Those
-- shortcuts are read from REAPER (CountActionShortcuts / GetActionShortcutDesc), so if they are changed in REAPER the
-- view follows. Shortcut texts as REAPER 7.61 on macOS gives them: modifiers "Cmd", "Opt", "Shift", "Ctrl"
-- joined with "+", then "Mousewheel" (vertical wheel) or "HorizWheel" (horizontal wheel / trackpad sideways).
-- Vertical wheel actions (track heights, scrolling tracks) have nothing to act on here.

local M = {}
M.ZOOM_H, M.SCROLL_H = 990, 988

local ZOOM_STEP = 1.2      -- view width changes by this factor per wheel notch
local SCROLL_STEP = 0.1    -- view moves by this part of its width per wheel notch
local MIN_W, MAX_W = 0.05, 3600

-- Modifier names, the same on every system: "primary" (Cmd on macOS, Ctrl elsewhere), "alt" (Opt / Alt), "shift",
-- "secondary" (Control on macOS, Win / Super elsewhere). A set is written as a sorted "+"-joined string.
local function norm(list)
  table.sort(list)
  return table.concat(list, "+")
end

-- "Opt+Shift+Mousewheel" -> "alt+shift", "v"   (nil for a shortcut that is not a wheel)
function M.parse(desc, is_mac)
  if type(desc) ~= "string" then return nil end
  local mods, axis = {}, nil
  for tok in desc:gmatch("[^+]+") do
    local t = tok:lower():gsub("^%s+", ""):gsub("%s+$", "")
    if t == "mousewheel" then axis = "v"
    elseif t == "horizwheel" then axis = "h"
    elseif t == "cmd" then mods[#mods + 1] = "primary"
    elseif t == "opt" or t == "alt" or t == "option" then mods[#mods + 1] = "alt"
    elseif t == "shift" then mods[#mods + 1] = "shift"
    elseif t == "ctrl" or t == "control" then mods[#mods + 1] = is_mac and "secondary" or "primary"
    elseif t == "win" or t == "super" then mods[#mods + 1] = "secondary"
    else return nil end -- anything else (a key, a MIDI control...) is not a plain wheel shortcut
  end
  if not axis then return nil end
  return norm(mods), axis
end

local map -- "mods|axis" -> "zoom" / "scroll"

-- The wheel map from REAPER's shortcuts (read once). Without them (older REAPER): the wheel zooms, a horizontal
-- wheel scrolls.
function M.map(is_mac)
  if map then return map end
  map = {}
  local sec = reaper.SectionFromUniqueID and reaper.SectionFromUniqueID(0)
  if sec and reaper.CountActionShortcuts and reaper.GetActionShortcutDesc then
    for cmd, what in pairs({ [M.ZOOM_H] = "zoom", [M.SCROLL_H] = "scroll" }) do
      for i = 0, reaper.CountActionShortcuts(sec, cmd) - 1 do
        local ok, desc = reaper.GetActionShortcutDesc(sec, cmd, i)
        local mods, axis = M.parse(ok and desc, is_mac)
        if mods then map[mods .. "|" .. axis] = what end
      end
    end
  end
  if next(map) == nil then map = { ["|v"] = "zoom", ["|h"] = "scroll" } end
  return map
end

-- The modifiers held now (ImGui.GetKeyMods), as a set string. ImGui's Mod_Ctrl is Cmd on macOS, Mod_Super Control.
function M.mods(ImGui, keymods)
  local list = {}
  if keymods & ImGui.Mod_Ctrl ~= 0 then list[#list + 1] = "primary" end
  if keymods & ImGui.Mod_Alt ~= 0 then list[#list + 1] = "alt" end
  if keymods & ImGui.Mod_Shift ~= 0 then list[#list + 1] = "shift" end
  if keymods & ImGui.Mod_Super ~= 0 then list[#list + 1] = "secondary" end
  return norm(list)
end

-- Zoom view v0..v1 by `notches` (> 0 = in), keeping the time at `at` (0..1 across the view) where it is.
function M.zoom(v0, v1, at, notches)
  local wd = v1 - v0
  local nw = math.max(MIN_W, math.min(MAX_W, wd * ZOOM_STEP ^ (-notches)))
  local t = v0 + at * wd
  local a = math.max(0, t - at * nw)
  return a, a + nw
end

-- Scroll view v0..v1 by `notches` (> 0 = towards the start, as the wheel turned up / to the left).
function M.scroll(v0, v1, notches)
  local wd = v1 - v0
  local a = math.max(0, v0 - notches * SCROLL_STEP * wd)
  return a, a + wd
end

-- What the wheel does now over the view v0..v1 with the mouse at `at` (0..1): the new view, or nil.
-- wv / wh = ImGui.GetMouseWheel (vertical > 0 = up, horizontal > 0 = left).
function M.view(ImGui, keymods, wv, wh, v0, v1, at, is_mac)
  local m = M.map(is_mac)
  local mods = M.mods(ImGui, keymods)
  for _, w in ipairs({ { "v", wv }, { "h", wh } }) do
    local axis, amount = w[1], w[2]
    if amount ~= 0 then
      local what = m[mods .. "|" .. axis]
      if what == "zoom" then return M.zoom(v0, v1, at, amount) end
      if what == "scroll" then return M.scroll(v0, v1, amount) end
    end
  end
  return nil
end

return M
