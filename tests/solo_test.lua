-- Homo Correctus: tests for lib/solo.lua against a fake REAPER (tracks with a solo value each).
-- Run from HomoCorrectus/: lua5.4 tests/solo_test.lua

package.path = "lib/?.lua;" .. package.path
local T = {}
reaper = {
  CountTracks = function() return #T end,
  GetTrack = function(_, i) return T[i + 1] end,
  GetTrackGUID = function(tr) return tr.g end,
  GetMediaTrackInfo_Value = function(tr, k) assert(k == "I_SOLO") return tr.solo end,
  SetMediaTrackInfo_Value = function(tr, k, v) assert(k == "I_SOLO") tr.solo = v end,
  PreventUIRefresh = function() end,
  TrackList_AdjustWindows = function() end,
}
local Solo = require("solo")

local fails = 0
local function check(ok, msg)
  if ok then print("  ok   " .. msg) else print("  FAIL " .. msg); fails = fails + 1 end
end
local function fresh()
  T = {}
  for i = 1, 6 do T[i] = { g = "{" .. i .. "}", solo = 0 } end
  return T[1], T[2], T[3], T[4], T[5], T[6]
end
local function solos() local t = {} for i, tr in ipairs(T) do t[i] = tr.solo end return table.concat(t, " ") end

print("on and off")
do
  local g, d, x, gb, db, other = fresh()
  db.solo = 1                       -- a track soloed by the user before
  local s = Solo.new()
  check(not Solo.lit({ g, d }), "dark before")
  Solo.set_on(s, { g, d })
  check(solos() == "2 2 0 0 0 0", "guide and take soloed in place, the other solo off (" .. solos() .. ")")
  check(Solo.lit({ g, d }), "lit")
  Solo.set_off(s)
  check(solos() == "0 0 0 0 1 0", "off: everything as before (" .. solos() .. ")")
  check(not Solo.lit({ g, d }), "dark after")
end

print("a track changed by hand while on is left as the user set it")
do
  local g, d, x = fresh()
  x.solo = 1
  local s = Solo.new()
  Solo.set_on(s, { g, d })
  d.solo = 1                        -- the user re-solos the take (not in place) in REAPER
  Solo.set_off(s)
  check(g.solo == 0 and d.solo == 1 and x.solo == 1, "guide back, take kept as set by hand, other back (" .. solos() .. ")")
end

print("a track soloed already stays as it is")
do
  local g, d = fresh()
  g.solo = 1
  local s = Solo.new()
  Solo.set_on(s, { g, d })
  check(g.solo == 1 and d.solo == 2, "guide kept at its own solo (" .. solos() .. ")")
  Solo.set_off(s)
  check(g.solo == 1 and d.solo == 0, "off: guide still soloed as before, take back (" .. solos() .. ")")
end

print("follows the tracks")
do
  local g, d, x, gb, db = fresh()
  local s = Solo.new()
  Solo.set_on(s, { g, d })
  Solo.tick(s, { g, d, x })         -- a track ticked
  check(solos() == "2 2 2 0 0 0", "a ticked track joins (" .. solos() .. ")")
  Solo.tick(s, { gb, db })          -- another guide
  check(solos() == "0 0 0 2 2 0", "switching guide moves the solo (" .. solos() .. ")")
  check(Solo.lit({ gb, db }), "lit on the new guide")
  Solo.set_off(s)
  check(solos() == "0 0 0 0 0 0", "off: all back (" .. solos() .. ")")
end

print("a solo added by hand is not fought; the set unchanged leaves it alone")
do
  local g, d, x = fresh()
  local s = Solo.new()
  Solo.set_on(s, { g, d })
  x.solo = 2
  Solo.tick(s, { g, d })
  check(x.solo == 2 and not Solo.lit({ g, d }), "the user's extra solo stays; the button reads dark")
end

print("unsoloed in REAPER: forgotten, nothing restored later")
do
  local g, d, x = fresh()
  x.solo = 1
  local s = Solo.new()
  Solo.set_on(s, { g, d })
  g.solo, d.solo = 0, 0             -- Unsolo all in REAPER
  Solo.tick(s, { g, d })
  check(not s.on, "the solo is over")
  Solo.set_off(s)
  check(x.solo == 0, "the old solo is not brought back behind the user's back")
end

if fails > 0 then print(fails .. " failed") os.exit(1) end
print("all passed")
