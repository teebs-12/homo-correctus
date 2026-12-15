-- Homo Correctus: the space bar and the Return key do in the Homo Correctus window what they do in REAPER.
-- (Adapted from Throw Editor's hostkeys.lua.)
--
-- A ReaImGui window keeps the keys typed while it has focus, so REAPER never sees them there. The actions REAPER has
-- on Space and on Return (main section of the action list, with or without modifiers) are read from REAPER
-- (kbd_enumerateActions / CountActionShortcuts / GetActionShortcutDesc) and run from here, so a change made in
-- REAPER's action list is followed. Measured on REAPER 7.61 / macOS (default key map):
--   "Space" = 40044 Transport: Play/stop, "Cmd+Space" and "Control+Space" = 40073 Transport: Play/pause,
--   "Opt+Space" = 40317 Transport: Play (skip time selection),
--   "Return" = 40073 Transport: Play/pause (stops with the cursor where playback was), "Opt+Return" = 40021
--   File: Project settings...
-- REAPER on Windows names the Return key "Enter".
-- The script's own shortcut (M.own) is read the same way, so pressing it in the window closes the window, as it does
-- anywhere else in REAPER.

local M = {}

-- Modifier names as in wheel.lua: "primary" (Cmd on macOS, Ctrl elsewhere), "alt", "shift", "secondary" (Control on
-- macOS, Win elsewhere); a set is a sorted "+"-joined string.
local function norm(list)
  table.sort(list)
  return table.concat(list, "+")
end

local KEYS = { space = "space", ["return"] = "return", enter = "return" }

-- A key's name: "space" / "return", and with any = true also a letter, a digit or an F-key ("t", "7", "f5").
local function key_name(t, any)
  if KEYS[t] then return KEYS[t] end
  if any and (t:match("^[a-z0-9]$") or t:match("^f%d%d?$")) then return t end
  return nil
end

local function parse(desc, is_mac, any)
  if type(desc) ~= "string" then return nil end
  local mods, key = {}, nil
  for tok in desc:gmatch("[^+]+") do
    local t = tok:lower():gsub("^%s+", ""):gsub("%s+$", "")
    local k = key_name(t, any)
    if k and not key then key = k
    elseif t == "cmd" then mods[#mods + 1] = "primary"
    elseif t == "opt" or t == "alt" or t == "option" then mods[#mods + 1] = "alt"
    elseif t == "shift" then mods[#mods + 1] = "shift"
    elseif t == "ctrl" or t == "control" then mods[#mods + 1] = is_mac and "secondary" or "primary"
    elseif t == "win" or t == "super" then mods[#mods + 1] = "secondary"
    else return nil end
  end
  if not key then return nil end
  return norm(mods), key
end

-- "Opt+Space" -> "alt", "space"; "Return" -> "", "return"; nil for any other shortcut (e.g. "Backspace").
function M.parse(desc, is_mac) return parse(desc, is_mac, false) end

-- As parse, also for letters, digits and F-keys: "Control+Opt+T" on macOS -> "alt+secondary", "t".
function M.parse_any(desc, is_mac) return parse(desc, is_mac, true) end

-- The shortcuts of one action (cmd in the main section), as { {key=, mods=}, ... } (the ones a ReaImGui window can
-- catch: letters, digits, F-keys, Space, Return); {} if it has none or REAPER cannot list them.
function M.own(cmd, is_mac)
  local out = {}
  local sec = reaper.SectionFromUniqueID and reaper.SectionFromUniqueID(0)
  if not (cmd and cmd > 0 and sec and reaper.CountActionShortcuts and reaper.GetActionShortcutDesc) then return out end
  for k = 0, reaper.CountActionShortcuts(sec, cmd) - 1 do
    local ok, desc = reaper.GetActionShortcutDesc(sec, cmd, k)
    local mods, key = M.parse_any(ok and desc, is_mac)
    if mods then out[#out + 1] = { key = key, mods = mods } end
  end
  return out
end

local map -- list of { key = "space" | "return", mods = set string, cmd = command id }

-- REAPER's actions on Space and Return (read once per run of the script). nil when REAPER cannot list them (older
-- REAPER): the caller falls back to Space = play / stop.
function M.map(is_mac)
  if map ~= nil then return map or nil end
  map = false
  local sec = reaper.SectionFromUniqueID and reaper.SectionFromUniqueID(0)
  if not (sec and reaper.kbd_enumerateActions and reaper.CountActionShortcuts and reaper.GetActionShortcutDesc) then
    return nil
  end
  local list, seen = {}, {}
  local i = 0
  while true do
    local cmd = reaper.kbd_enumerateActions(sec, i)
    if not cmd or cmd == 0 then break end
    for k = 0, reaper.CountActionShortcuts(sec, cmd) - 1 do
      local ok, desc = reaper.GetActionShortcutDesc(sec, cmd, k)
      local mods, key = M.parse(ok and desc, is_mac)
      if mods and not seen[key .. "|" .. mods] then
        seen[key .. "|" .. mods] = true
        list[#list + 1] = { key = key, mods = mods, cmd = cmd }
      end
    end
    i = i + 1
  end
  map = list
  return map
end

-- ImGui key chord for a key and modifier set ("return", "alt" -> Key_Enter | Mod_Alt; "t" -> Key_T, "f5" -> Key_F5).
-- ImGui's Mod_Ctrl is Cmd on macOS, Mod_Super Control. nil if ImGui has no such key.
function M.chord(ImGui, key, mods)
  local c
  if key == "return" then c = ImGui.Key_Enter
  elseif key == "space" then c = ImGui.Key_Space
  else c = ImGui["Key_" .. key:upper()] end
  if not c then return nil end
  for m in mods:gmatch("[^+]+") do
    if m == "primary" then c = c | ImGui.Mod_Ctrl
    elseif m == "alt" then c = c | ImGui.Mod_Alt
    elseif m == "shift" then c = c | ImGui.Mod_Shift
    elseif m == "secondary" then c = c | ImGui.Mod_Super end
  end
  return c
end

return M
