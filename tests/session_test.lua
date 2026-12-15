-- Homo Correctus: tests for the parts of lib/session.lua that need no REAPER (spot-fix tightness, softening "s").
-- Run from HomoCorrectus/: lua5.4 tests/session_test.lua

package.path = "lib/?.lua;" .. package.path
reaper = reaper or {}            -- session.lua only calls REAPER inside its functions
local S = require("session")

local fails = 0
local function check(ok, msg)
  if ok then print("  ok   " .. msg) else print("  FAIL " .. msg); fails = fails + 1 end
end

print("spot fixes")
do
  local spots = { { 10, 12, 100 } }
  check(S.tightness_at(5, 0.7, spots) == 0.7, "outside a spot: the main tightness")
  check(S.tightness_at(11, 0.7, spots) == 1.0, "inside a spot: the spot's tightness")
  local mid = S.tightness_at(9.95, 0.7, spots)
  check(math.abs(mid - 0.85) < 1e-9, "blended over 100 ms at the edges (" .. mid .. ")")
  check(S.tightness_at(12.2, 0.7, spots) == 0.7, "back to the main tightness after the blend")
  check(S.tightness_at(11, 0.7, nil) == 0.7, "no spots: the main tightness")
end

print("soften s")
do
  local sr = 48000
  local n = sr                                  -- 1 s: tone 0-0.4 s, hiss 0.4-0.6 s, tone 0.6-1 s
  local x = {}
  math.randomseed(3)
  for i = 1, n do
    local t = (i - 1) / sr
    if t >= 0.4 and t < 0.6 then x[i] = 0.2 * (math.random() * 2 - 1)
    else x[i] = 0.3 * math.sin(2 * math.pi * 220 * t) end
  end
  local nfr = 100
  local fe = { n = nfr, hop = 0.01, noise = {}, energy = {} }
  for f = 1, nfr do
    local t = (f - 1) * 0.01
    fe.noise[f] = (t >= 0.4 and t < 0.6) and 1 or 0
    fe.energy[f] = 0.8
  end
  local r = { feat_item = fe, sr = sr, chans = { x } }
  local y = S.soften(r, 9)[1]
  local same = true
  for i = 1, math.floor(0.37 * sr) do if y[i] ~= x[i] then same = false break end end
  for i = math.floor(0.63 * sr), n do if y[i] ~= x[i] then same = false break end end
  check(same, "sung parts are left exactly as they were")
  -- high-frequency energy (first difference) in the middle of the hiss: about 9 dB down
  local function hf(a, b, s)
    local e = 0
    for i = a, b do e = e + (s[i] - s[i - 1]) ^ 2 end
    return e
  end
  local a, b = math.floor(0.45 * sr), math.floor(0.55 * sr)
  local drop = 10 * math.log(hf(a, b, y) / hf(a, b, x), 10)
  check(drop < -6 and drop > -10, string.format("hiss high frequencies turned down (%.1f dB)", drop))
  local lowsame = 0
  local y0 = S.soften({ feat_item = fe, sr = sr, chans = { x } }, 0)[1]
  for i = 1, n do if y0[i] ~= x[i] then lowsame = lowsame + 1 end end
  check(lowsame == 0, "0 dB changes nothing")
  -- the 0.11.0 Soften (before the hiss rule moved into S.hiss_weight) gives the same samples
  local OLD = dofile("builds/v0.11.0/lib/session.lua")
  local yo = OLD.soften({ feat_item = fe, sr = sr, chans = { x } }, 9)[1]
  local diff = 0
  for i = 1, n do if yo[i] ~= y[i] then diff = diff + 1 end end
  check(diff == 0, "same samples as 0.11.0 (" .. diff .. " differ)")
  -- where it works, in project time (item at 10 s): 0.39-0.61 s with the spread, moved by the render's offset
  local function near(a2, b2) return math.abs(a2 - b2) < 1e-6 end
  local offs = {}
  for i = 1, 100 do offs[i] = 0 end
  local reg = S.soften_regions(fe, offs, 0.01, 10)
  check(#reg == 1 and near(reg[1][1], 10.39) and near(reg[1][2], 10.61),
    string.format("one place, 10.39-10.61 s (%s)", reg[1] and string.format("%.3f-%.3f", reg[1][1], reg[1][2]) or "none"))
  for i = 1, 100 do offs[i] = 50 end          -- the render plays the source 50 ms later: the "s" is drawn 50 ms earlier
  reg = S.soften_regions(fe, offs, 0.01, 10)
  check(#reg == 1 and near(reg[1][1], 10.34) and near(reg[1][2], 10.56), "moved with the render's timing")
  local quiet = { n = nfr, hop = 0.01, noise = fe.noise, energy = {} }
  for f = 1, nfr do quiet.energy[f] = 0.1 end
  check(#S.soften_regions(quiet, offs, 0.01, 10) == 0, "quiet hiss (a breath under the level) is not marked")
end

print("merge spot")
do
  local spots = { { 10, 12, 100 }, { 20, 21, 50 } }
  local m = S.merge_spot(spots, 11, 13, 80)
  check(#m == 2 and m[1][1] == 11 and m[1][3] == 80 and m[2][1] == 20, "an overlapping spot is replaced")
  check(#spots == 2 and spots[1][3] == 100, "the list given is not changed")
  m = S.merge_spot(spots, 5, 6, 0)
  check(#m == 3 and m[1][1] == 5 and m[3][1] == 20, "a new spot is added in time order")
  m = S.merge_spot(nil, 1, 2, 90)
  check(#m == 1 and m[1][3] == 90, "no spots yet")
end

print("pending spot fixes")
do
  local kept = { { 10, 12, 100 } }
  local pend = { { 11, 13, 80 }, { 200, 201, 90 }, { 20, 21, 50 } }
  local out = S.with_pending(kept, pend, 0, 100)
  check(#out == 2 and out[1][1] == 11 and out[1][3] == 80 and out[2][1] == 20,
    "pending spots merge in; one overlapping a kept spot replaces it; one outside the item is left out")
  check(#kept == 1 and kept[1][3] == 100, "the kept list is not changed")
  out = S.with_pending(kept, {}, 0, 100)
  check(#out == 1 and out[1] ~= kept[1], "nothing pending: a copy of the kept spots")
end

print("places still more than 20 ms off")
do
  -- 3 s of dub at 10 ms frames, item and aligned range both from 10 s; quiet from 1.0 to 1.5 s
  local E, J, RD, MD = {}, {}, {}, {}
  for k = 0, 299 do
    E[k + 1] = (k >= 100 and k < 150) and 0 or 1
    J[k + 1], RD[k + 1], MD[k + 1] = k, 0, 0
  end
  local errs = { [10] = 0.030, [12] = 0.050, [50] = 0.005, [90] = 0.040, [120] = 0.200, [200] = -0.025 }
  local anchors = {}
  for _, f in ipairs({ 10, 12, 50, 90, 120, 200 }) do anchors[#anchors + 1] = { f = f } end
  local r = { r0 = 10, i0 = 10, df = { energy = E }, J = J }
  local map = { D = MD, bt = 1, range = { anchors = anchors, D = RD, g_onsets = { 10, 12, 30, 50, 90, 120, 200 } } }
  local m = S.measure(r, map, function(i) return errs[i - 1] or 0 end)
  local off = m.off
  local function near(a, b) return math.abs(a - b) < 1e-6 end
  check(#off == 3, "three places (" .. #off .. ")")
  check(near(off[1].t, 10.12) and near(off[1].ms, 50), "two starts 20 ms apart merge, keeping the worst")
  check(near(off[1].s, 10.10) and near(off[1].e, 10.30), "the merged stretch runs from the first start to the furthest end")
  check(near(off[2].t, 10.90) and near(off[2].e, 11.0), "a stretch ends where the dub goes quiet")
  check(near(off[3].ms, -25) and near(off[3].e, 12.6), "a stretch is at most 0.6 s")
  check(near(m.now_ms, 30), "average over the places the dub sings (" .. m.now_ms .. ")")
end

print("spot zones and reach")
do
  local function near(a, b) return math.abs(a - b) < 1e-9 end
  check(S.spot_zones(nil, 0.65, 10, 100, 0.01) == nil and S.spot_zones({}, 0.65, 10, 100, 0.01) == nil,
    "no spots: no zone")
  local zone, core = S.spot_zones({ { 10.6, 10.7, 100 } }, 0.65, 10, 200, 0.01)
  local zf, cf = {}, {}
  for f in pairs(zone) do zf[#zf + 1] = f end
  for f in pairs(core) do cf[#cf + 1] = f end
  table.sort(zf); table.sort(cf)
  check(zf[1] == 10 and zf[#zf] == 85, "zone runs from 0.5 s before to 0.15 s after (" .. zf[1] .. ".." .. zf[#zf] .. ")")
  check(cf[1] == 60 and cf[#cf] == 70, "core is the spot itself")
  check(near(zone[60], 1), "100 % over a 65 % take: full strength")
  local z2 = S.spot_zones({ { 10.6, 10.7, 65 } }, 0.65, 10, 200, 0.01)
  check(near(z2[60], 0.5), "same as the whole take: half strength")
  local z3 = S.spot_zones({ { 10.0, 10.3, 100 } }, 0.65, 10, 20, 0.01)
  local hi = 0
  for f in pairs(z3) do if f > hi then hi = f end end
  check(z3[0] and hi == 19, "clipped to the item")
  -- reach
  local D, got = {}, {}
  for i = 1, 100 do D[i] = 0.040; got[i] = (i <= 65) and 0.040 or 0.010 end
  local rc = S.spot_reach({ { 10.5, 10.9, 100 } }, 10, 0.01, D, got)
  check(#rc == 1 and near(rc[1].worst_ms, 30) and near(rc[1].move_ms, 40), "reach: worst miss and asked move")
  check(math.abs(rc[1].avg_ms - 30 * 26 / 41) < 1e-6, "reach: average miss (" .. rc[1].avg_ms .. ")")
  check(S.falls_short(rc[1]), "falls short")
  check(not S.falls_short({ avg_ms = 4, worst_ms = 12 }), "close enough")
end

print("guides in the project")
do
  local g = S.group_guides({
    { guide = "G29", gn = 29, track = "T30", tn = 30 },
    { guide = "G26", gn = 26, track = "T30", tn = 30 },
    { guide = "G26", gn = 26, track = "T27", tn = 27 },
    { guide = "G26", gn = 26, track = "T30", tn = 30 },
  })
  check(#g == 2 and g[1].guide == "G26" and g[2].guide == "G29", "guides in track order")
  check(#g[1].tracks == 2 and g[1].tracks[1].track == "T27" and g[1].tracks[2].track == "T30",
    "each guide's tracks in track order")
  check(g[1].tracks[2].items == 2 and g[1].tracks[1].items == 1, "items counted per track")
  check(#g[2].tracks == 1 and g[2].tracks[1].track == "T30", "a track can follow different guides (one per item)")
  check(#S.group_guides({}) == 0, "nothing aligned: empty")
end

if fails > 0 then
  print(fails .. " FAILED")
  os.exit(1)
end
print("all passed")
