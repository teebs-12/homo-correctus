-- Homo Correctus: tests for the waveform view's pure helpers (run outside REAPER).
package.path = "lib/?.lua;" .. package.path
local WV = require("waveview")

local fails = 0
local function check(cond, msg)
  if not cond then
    fails = fails + 1
    print("FAIL " .. msg)
  end
end
local function near(a, b, eps) return math.abs(a - b) <= (eps or 1e-9) end

-- time <-> pixel round trip
for _, t in ipairs({ 52.5, 60, 61.234, 70 }) do
  local x = WV.t2x(t, 55, 10, 100, 900)
  check(near(WV.x2t(x, 55, 10, 100, 900), t), "t2x/x2t round trip at " .. t)
end
check(near(WV.t2x(55, 55, 10, 100, 900), 100), "view start is at x0")
check(near(WV.t2x(65, 55, 10, 100, 900), 1000), "view end is at x0 + w")

-- clamp: inside the range, span between MIN_SPAN and the whole range
local v0, span = WV.clamp_view(40, 8, 50, 180)
check(near(v0, 50) and near(span, 8), "clamp pulls the view start into the range")
v0, span = WV.clamp_view(178, 8, 50, 180)
check(near(v0, 172) and near(span, 8), "clamp keeps the view end inside the range")
v0, span = WV.clamp_view(60, 0.01, 50, 180)
check(near(span, WV.MIN_SPAN), "clamp keeps the closest zoom")
v0, span = WV.clamp_view(60, 1000, 50, 180)
check(near(v0, 50) and near(span, 130), "clamp: widest zoom is the whole range")

-- zoom keeps the time under the mouse in place
v0, span = WV.zoom(60, 10, 63, 0.5, 50, 180)
check(near(span, 5), "zoom in halves the span")
check(near((63 - v0) / span, (63 - 60) / 10), "zoom keeps the anchor at the same place")
v0, span = WV.zoom(60, 1, 60.5, 0.1, 50, 180)
check(near(span, WV.MIN_SPAN), "zoom in stops at the closest zoom")
v0, span = WV.zoom(60, 100, 100, 10, 50, 180)
check(near(v0, 50) and near(span, 130), "zoom out stops at the whole range")

-- follow: pages only when the play position leaves the view
v0, span = WV.follow(60, 10, 65, 50, 180)
check(near(v0, 60), "follow leaves the view alone while the cursor is in it")
v0, span = WV.follow(60, 10, 70.2, 50, 180)
check(v0 > 69 and v0 < 70.2 and near(span, 10), "follow pages ahead when the cursor leaves on the right")
v0, span = WV.follow(60, 10, 55, 50, 180)
check(v0 <= 55 and 55 < v0 + span, "follow jumps back when the cursor goes before the view (loop)")
v0, span = WV.follow(160, 10, 179, 50, 180)
check(near(v0, 170), "follow does not scroll past the end")

-- peak reduction: maxima block then minima block, channels interleaved
local buf = { 0.5, 0.2, 0.1, 0.9, -- maxima: point1 (ch1, ch2), point2 (ch1, ch2)
  -0.3, -0.6, -0.8, -0.1 }       -- minima
local mx, mn = WV.reduce(buf, 2, 2)
check(near(mx[1], 0.5) and near(mx[2], 0.9), "reduce takes the largest maximum of the channels")
check(near(mn[1], -0.6) and near(mn[2], -0.8), "reduce takes the smallest minimum of the channels")
mx, mn = WV.reduce({ 0.4, 0.3, -0.2, -0.1 }, 2, 1)
check(near(mx[1], 0.4) and near(mx[2], 0.3) and near(mn[1], -0.2) and near(mn[2], -0.1), "reduce, mono")

-- ruler step: labels at least min_px apart, as fine as allowed
check(near(WV.ruler_step(10, 900, 90), 1), "ruler step for 10 s over 900 px is 1 s")
check(near(WV.ruler_step(1, 900, 90), 0.1), "ruler step for 1 s over 900 px is 0.1 s")
check(WV.ruler_step(130, 900, 90) >= 13, "ruler step for the whole take keeps labels apart")

-- preview curve and warping
local c = { t0 = 50, hop = 0.01, D = { 0, 0.01, 0.02, 0.03 }, n = 4 }
check(near(WV.curve_at(c, 50), 0), "curve at its start")
check(near(WV.curve_at(c, 50.015), 0.015), "curve between frames is linear")
check(near(WV.curve_at(c, 40), 0) and near(WV.curve_at(c, 60), 0.03), "curve holds its ends outside")
-- (times at pixel centres, as the view uses them)
check(WV.warp_index(60.005, 0, 59, 100) == 101, "warp with no change: the same time")
check(WV.warp_index(60.005, 0.05, 59, 100) == 106, "warp: the sound from 50 ms later")
check(WV.warp_index(60.005, -0.05, 59, 100) == 96, "warp: the sound from 50 ms earlier")

-- REAPER shortcut texts (macOS) for the keys and the wheel
local Hk = require("hostkeys")
local m, k = Hk.parse("Space", true)
check(m == "" and k == "space", "Space")
m, k = Hk.parse("Opt+Space", true)
check(m == "alt" and k == "space", "Opt+Space")
m, k = Hk.parse("Cmd+Space", true)
check(m == "primary" and k == "space", "Cmd+Space")
m, k = Hk.parse("Return", true)
check(m == "" and k == "return", "Return")
check(Hk.parse("Backspace", true) == nil, "other keys are left alone")
local Wh = require("wheel")
m, k = Wh.parse("Mousewheel", true)
check(m == "" and k == "v", "Mousewheel")
m, k = Wh.parse("Opt+Mousewheel", true)
check(m == "alt" and k == "v", "Opt+Mousewheel")
m, k = Wh.parse("HorizWheel", true)
check(m == "" and k == "h", "HorizWheel")

-- red places: inside test (times in order), prev / next
local marks = { { 10, 10.3 }, { 11, 11.2 }, { 12, 12.6 } }
local inside, k = WV.in_marks(9.9, marks, 1)
check(not inside, "before the first place")
inside, k = WV.in_marks(10.1, marks, k)
check(inside, "inside the first place")
inside, k = WV.in_marks(10.5, marks, k)
check(not inside, "between places")
inside, k = WV.in_marks(12.6, marks, k)
check(inside, "at the end of the last place")
inside, k = WV.in_marks(13, marks, k)
check(not inside, "after the last place")
check(WV.next_mark(marks, 10, 1)[1] == 11, "next after a place's start is the following place")
check(WV.next_mark(marks, 10.5, -1)[1] == 10, "previous")
check(WV.next_mark(marks, 12, 1) == nil and WV.next_mark(marks, 10, -1) == nil, "none past the ends")

-- Follow switched on
v0, span = WV.engage_follow(50, 130, 100, 50, 180, 8)
check(near(span, 8) and v0 <= 100 and 100 < v0 + span, "from the whole take: back to the earlier zoom, at the cursor")
v0, span = WV.engage_follow(60, 10, 65, 50, 180, 8)
check(near(v0, 60) and near(span, 10), "cursor already in view: the view stays")
v0, span = WV.engage_follow(60, 10, 120, 50, 180, 8)
check(120 >= v0 and 120 < v0 + span and near(span, 10), "cursor elsewhere: the view goes there, same zoom")

-- pixel colours: pending over kept over red over the lane's colour
local lists = { pending = { { 5, 6 } }, kept = { { 5, 8 } }, marks = { { 7, 9 }, { 10, 11 } } }
local cols = { pending = "amber", kept = "violet", off = "red" }
local ptr = {}
local got = {}
for _, t in ipairs({ 4, 5.5, 6.5, 7.5, 8.5, 9.5, 10.5 }) do got[#got + 1] = WV.pixel_colour(t, lists, ptr, "green", cols) end
check(table.concat(got, ",") == "green,amber,violet,violet,red,green,red", "colour order: " .. table.concat(got, ","))
lists.marks = nil
check(WV.pixel_colour(10.5, lists, {}, "green", cols) == "green", "no red while Show 20 ms+ is off")
-- the "s" Soften works on: over everything
lists = { soft = { { 5.4, 5.6 }, { 7.4, 7.6 } }, pending = { { 5, 6 } }, kept = { { 5, 8 } }, marks = { { 7, 9 } } }
cols = { soft = "cyan", pending = "amber", kept = "violet", off = "red" }
ptr, got = {}, {}
for _, t in ipairs({ 4, 5.2, 5.5, 6.5, 7.5, 8.5 }) do got[#got + 1] = WV.pixel_colour(t, lists, ptr, "green", cols) end
check(table.concat(got, ",") == "green,amber,cyan,violet,cyan,red", "soft over the rest: " .. table.concat(got, ","))

-- which presses scroll by hand (as Throw Editor's is_hand): middle button, Alt (Opt) or Shift
do
  local Im = { Mod_Alt = 1 << 14, Mod_Shift = 1 << 13, Mod_Ctrl = 1 << 12, Mod_Super = 1 << 15 }
  check(WV.is_hand(Im, true, 0), "middle-drag scrolls")
  check(WV.is_hand(Im, false, Im.Mod_Alt), "Alt / Opt+drag scrolls")
  check(WV.is_hand(Im, false, Im.Mod_Shift), "Shift+drag scrolls")
  check(not WV.is_hand(Im, false, 0), "a plain drag selects (no scroll)")
  check(not WV.is_hand(Im, false, Im.Mod_Ctrl), "Ctrl / Cmd+drag does not scroll")
end

if fails > 0 then
  print(fails .. " failed")
  os.exit(1)
end
print("waveview: all passed")
