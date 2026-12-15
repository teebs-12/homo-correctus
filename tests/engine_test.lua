-- Homo Correctus: engine tests on synthetic audio (no REAPER). Run from HomoCorrectus/: lua5.4 tests/engine_test.lua

package.path = "lib/?.lua;" .. package.path
local WAV = require("wav")
local DSP = require("dsp")
local FE = require("features")
local TM = require("timemap")
local P = require("pitch")
local R = require("render")

local fails = 0
local function check(ok, msg)
  if ok then print("  ok   " .. msg) else print("  FAIL " .. msg); fails = fails + 1 end
end

math.randomseed(7)
local SR = 48000

-- A sung harmonic tone (period exactly sr / f samples).
local function tone(x, t0, t1, f, amp)
  local i0, i1 = math.floor(t0 * SR), math.floor(t1 * SR) - 1
  for i = i0, i1 do
    local t = (i - i0) / SR
    local env = math.min(1, t / 0.02, (i1 - i) / SR / 0.02)
    local s = 0
    for h = 1, 12 do s = s + math.sin(2 * math.pi * h * f * t) / h end
    x[i + 1] = amp * env * s
  end
end
local function noise(x, t0, t1, amp)
  for i = math.floor(t0 * SR), math.floor(t1 * SR) - 1 do x[i + 1] = amp * (math.random() * 2 - 1) end
end

-- ---------------------------------------------------------------------------------------------------------------
print("pitch")
do
  local x = {}
  for i = 1, 8000 do x[i] = 0 end
  local ph = 0
  for i = 1, 8000 do
    ph = ph + 220 / 8000
    local s = 0
    for h = 1, 8 do s = s + math.sin(2 * math.pi * h * ph) / h end
    x[i] = 0.3 * s
  end
  local r = P.track(x, 8000)
  local sum, c = 0, 0
  for i = 20, r.n - 20 do if r.voiced[i] then sum, c = sum + 1 / r.period[i], c + 1 end end
  check(c > 0 and math.abs(sum / c - 220) / 220 < 0.005, string.format("220 Hz tone read as %.2f Hz", sum / c))
  local y = {}
  for i = 1, 8000 do y[i] = math.random() - 0.5 end
  local rn = P.track(y, 8000)
  local v = 0
  for i = 1, rn.n do if rn.voiced[i] then v = v + 1 end end
  check(v <= rn.n * 0.05, "white noise is not voiced (" .. v .. " of " .. rn.n .. " frames)")
end

-- ---------------------------------------------------------------------------------------------------------------
print("wav")
do
  local path = os.tmpname()
  local a, b = {}, {}
  for i = 1, 1000 do a[i] = math.sin(i / 10) * 0.9; b[i] = -a[i] / 2 end
  for _, bits in ipairs({ 32, 24 }) do
    assert(WAV.write(path, { a, b }, 44100, bits))
    local w = assert(WAV.read(path))
    local err = 0
    for i = 1, 1000 do err = math.max(err, math.abs(w.ch[1][i] - a[i]), math.abs(w.ch[2][i] - b[i])) end
    check(w.sr == 44100 and #w.ch == 2 and #w.ch[1] == 1000 and err < 2 ^ -22,
      bits .. "-bit stereo round trip (max error " .. err .. ")")
  end
  local w = assert(WAV.read(path, 0.01, 0.02))
  check(#w.ch[1] == 441, "partial read")
  os.remove(path)
end

-- ---------------------------------------------------------------------------------------------------------------
print("time map")
do
  local n = 200
  local feat = { n = n, hop = 0.01, energy = {}, flux = {}, noise = {} }
  for i = 1, n do feat.energy[i], feat.flux[i], feat.noise[i] = 0.8, 0, 0 end
  local J = {}
  for i = 1, n do J[i] = (i - 1) + 3 end
  local map = TM.build(feat, feat, J, { tightness = 1 })
  local ok = true
  for i = 1, n do if math.abs(map.D[i] - 0.03) > 1e-9 then ok = false end end
  check(ok, "a constant 30 ms path gives a constant 30 ms map")
  local half = TM.build(feat, feat, J, { tightness = 0.5 })
  check(math.abs(half.D[100] - 0.015) < 1e-9, "tightness 50 % halves it")

  -- Word ends: the guide's note stops at frame 60, the dub's at 57 (30 ms early), both start together.
  local function feat_until(stop)
    local f = { n = n, hop = 0.01, energy = {}, flux = {}, noise = {} }
    for i = 1, n do
      f.energy[i] = (i - 1 >= 10 and i - 1 <= stop) and 0.8 or 0.1
      f.flux[i], f.noise[i] = 0, 0
    end
    return f
  end
  local gfe, dfe = feat_until(60), feat_until(57)
  local J0 = {}
  for i = 1, n do J0[i] = i - 1 end
  check(#TM.ends(gfe) == 1 and TM.ends(gfe)[1] == 59 and TM.ends(dfe)[1] == 56, "word ends found where notes stop")
  local we = TM.build(gfe, dfe, J0, { tightness = 1 })
  check(math.abs(we.D[60] + 0.030) < 1e-9, "word end: the dub's end is played where the guide's is (30 ms)")
  check(math.abs(we.D[20]) < 0.010 and math.abs(we.D[45] + 0.015) < 0.005,
    "the difference is spread over the note before it")
  check(math.abs(we.D[75]) < 1e-9 and math.abs(we.D[25]) < 0.006, "and handed back in the gap after it")
  check(we.T[60] <= 0.010 + 1e-9 and we.T[35] <= 0.010 + 1e-9, "the note before the end is held to the word-end tolerance")
  local off = TM.build(gfe, dfe, J0, { tightness = 1, word_ends = false })
  check(math.abs(off.D[60]) < 1e-9, "word ends can be switched off")

  -- Consonant edges: a vowel (frames 10-39), an "s" (40-59), a vowel (60-89), then silence.
  local hf = { n = n, hop = 0.01, energy = {}, flux = {}, noise = {} }
  for i = 1, n do
    local f = i - 1
    hf.energy[i] = (f >= 10 and f < 90) and 0.8 or 0.05
    hf.noise[i] = (f >= 40 and f < 60) and 0.9 or 0.1
    hf.flux[i] = 0
  end
  local he = TM.hiss_edges(hf)
  check(#he == 2 and he[1].on and he[1].f == 40 and not he[2].on and he[2].f == 60,
    "consonant edges found where a hiss starts and stops")
  local nc = TM.build(hf, hf, J0, { tightness = 1, consonants = true })
  check(#nc.cons == 0 and math.abs(nc.D[50]) < 1e-9, "no audio: consonant edges are left alone")
end

-- ---------------------------------------------------------------------------------------------------------------
print("render")
-- 0.0-0.3 silence | 0.3-1.5 sung 200 Hz | 1.5-1.7 "s" | 1.7-3.2 sung 150 Hz | 3.2-3.4 silence | 3.4-4.0 breath
local LEN = 4.0
local x = {}
for i = 1, math.floor(LEN * SR) do x[i] = 1e-5 * (math.random() * 2 - 1) end
tone(x, 0.3, 1.5, 200, 0.25)
noise(x, 1.5, 1.7, 0.15)
tone(x, 1.7, 3.2, 150, 0.25)
noise(x, 3.4, 4.0, 0.08)
local x2 = {}
for i = 1, #x do x2[i] = -0.5 * x[i] end           -- a second channel

local x22 = DSP.resample(x, SR, FE.SR)
local lead = math.floor(FE.LEAD * FE.SR + 0.5)
local pad = {}
for i = 1, lead do pad[i] = 0 end
for i = 1, #x22 do pad[lead + i] = x22[i] end
local n = math.floor(LEN / FE.HOP)
local feat = FE.analyse(pad, FE.SR, n)
local x8 = DSP.resample(x, SR, P.SR)
local pt = P.track(x8, P.SR)

-- The map: in time, then drifting 25 ms later inside the 200 Hz note (needs voiced splices), back to 5 ms at the
-- "s" (noise splice), and to 40 ms early in the silence (silence splice).
local map = { n = n, hop = FE.HOP, D = {}, T = {}, g_onsets = {}, d_onsets = {} }
for i = 0, n - 1 do
  local t = i * FE.HOP
  local d
  if t < 0.8 then d = 0
  elseif t < 1.2 then d = 0.025 * (t - 0.8) / 0.4
  elseif t < 1.6 then d = 0.025
  elseif t < 3.3 then d = 0.005
  else d = -0.040 end
  map.D[i + 1], map.T[i + 1] = d, 0.004
end
local out_len = math.floor(LEN * SR)
local src = { sr = SR, mono = x, x8 = x8, pitch = pt, feat = feat, onsets = {} }
local c0, sp = R.plan(map, src, out_len)
local out = R.render({ x, x2 }, c0, sp, out_len)
local y = out[1]

local cls = { voiced = 0, noise = 0, silence = 0, quiet = 0 }
for _, s in ipairs(sp) do cls[s.class] = cls[s.class] + 1 end
print(string.format("  (%d splices: %d voiced, %d noise, %d quiet, %d silence)", #sp, cls.voiced, cls.noise,
  cls.quiet, cls.silence))
check(cls.voiced >= 3 and cls.noise >= 1 and cls.silence >= 1, "each kind of splice is used where expected")

-- Bit-exact outside crossfades.
do
  local inxf = {}
  for _, s in ipairs(sp) do for k = s.p, s.p + s.L - 1 do inxf[k] = true end end
  local c, si, bad, copied = c0, 1, 0, 0
  for k = 0, out_len - 1 do
    while sp[si] and k >= sp[si].p + sp[si].L do c = sp[si].c1; si = si + 1 end
    if not inxf[k] then
      copied = copied + 1
      if y[k + 1] ~= (x[k + c + 1] or 0) then bad = bad + 1 end
    end
  end
  check(bad == 0, string.format("audio outside splices is the source, bit for bit (%.1f %% of the output)",
    100 * copied / out_len))
end

-- Follows the map.
do
  local offs = R.offsets(map, SR, c0, sp)
  local bad = 0
  for i = 1, n do
    local e = math.abs(offs[i] / SR - map.D[i])
    if e > map.T[i] + 0.0025 then bad = bad + 1 end
  end
  check(bad <= 6, "timing follows the map within tolerance (" .. bad .. " frames over, at the 3 steps)")
end

-- Voiced splices jump whole periods.
do
  local ok = true
  for _, s in ipairs(sp) do
    if s.class == "voiced" then
      local t = (s.p + s.c0) / SR
      local per = (t < 1.5) and 240 or 320
      local j = math.abs(s.c1 - s.c0)
      local r = j % per
      if math.min(r, per - r) > 3 then ok = false; print("    jump " .. j .. " at " .. t) end
    end
  end
  check(ok, "voiced splices move by whole pitch periods")
end

-- No clicks: at voiced splices, no sample step bigger than the source's own steps nearby (noise and silence
-- crossfades mix random samples, so their steps are random anyway).
do
  local worst = 0
  for _, s in ipairs(sp) do
    if s.class == "voiced" then
      local my, mx = 0, 1e-9
      for k = s.p - 10, s.p + s.L + 10 do my = math.max(my, math.abs(y[k + 1] - y[k])) end
      for _, c in ipairs({ s.c0, s.c1 }) do
        for k = s.p + c - 480, s.p + c + s.L + 480 do
          if x[k] and x[k + 1] then mx = math.max(mx, math.abs(x[k + 1] - x[k])) end
        end
      end
      worst = math.max(worst, my / mx)
    end
  end
  check(worst <= 1.02, string.format("no jumps at voiced splices (largest step %.2f x the source's)", worst))
end

-- Pitch unchanged, and the noise stays noise.
do
  local y8 = DSP.resample(y, SR, P.SR)
  local po = P.track(y8, P.SR)
  local devs = {}
  local noisy_v, noisy_n = 0, 0
  for k = 1, po.n do
    local t = (k - 1) * po.hop
    local want = (t > 0.35 and t < 1.45) and 1 / 200 or (t > 1.8 and t < 3.15) and 1 / 150 or nil
    if want and po.voiced[k] then devs[#devs + 1] = math.abs(po.period[k] - want) / want end
    if (t > 1.53 and t < 1.67) or (t > 3.45 and t < 3.95) then
      noisy_n = noisy_n + 1
      if po.voiced[k] then noisy_v = noisy_v + 1 end
    end
  end
  table.sort(devs)
  local p95 = devs[math.floor(0.95 * #devs)] or 1
  check(#devs > 300 and p95 < 0.005, string.format("pitch unchanged in sung parts (95 %% within %.3f %%)", 100 * p95))
  check(noisy_v <= 0.05 * noisy_n, "no pitch added to noise (" .. noisy_v .. " of " .. noisy_n .. " frames voiced)")
end

-- Same splices on every channel.
do
  local ok = true
  for i = 1, out_len do
    if math.abs(out[2][i] + 0.5 * y[i]) > 1e-12 then ok = false break end
  end
  check(ok, "second channel uses the same splices")
end

-- ---------------------------------------------------------------------------------------------------------------
print("spot zone")
-- A step inside the 150 Hz note: 5 ms to 45 ms over 0.2 s (20 % speed), held to 3.0 s. Without a zone the sung
-- speed limit (6 %, one period a splice) leaves it far behind; with a zone (a spot fix there) it follows.
do
  local m2 = { n = n, hop = FE.HOP, D = {}, T = {}, g_onsets = {}, d_onsets = {} }
  for i = 0, n - 1 do
    local t = i * FE.HOP
    local d = 0.005
    if t >= 2.0 and t < 2.2 then d = 0.005 + 0.040 * (t - 2.0) / 0.2 elseif t >= 2.2 and t < 3.0 then d = 0.045 end
    m2.D[i + 1], m2.T[i + 1] = d, 0.004
  end
  local function err(mp, a, b)
    local c0b, spb = R.plan(mp, src, out_len)
    local offs = R.offsets(mp, SR, c0b, spb)
    local sum, k = 0, 0
    for i = math.floor(a / FE.HOP) + 1, math.floor(b / FE.HOP) + 1 do
      sum, k = sum + math.abs(offs[i] / SR - mp.D[i]) * 1000, k + 1
    end
    return sum / k, spb
  end
  local e0, sp0 = err(m2, 2.2, 2.6)
  m2.zone = {}
  for f = math.floor(1.6 / FE.HOP), math.floor(3.1 / FE.HOP) do m2.zone[f] = 1 end
  local e1, sp1 = err(m2, 2.2, 2.6)
  print(string.format("  (2.2-2.6 s: %.1f ms off without the zone, %.1f ms with it)", e0, e1))
  check(e0 > 10 and e1 < 4, "a spot zone lets the render follow a step the normal speed limit cannot")
  local same = true
  for k, s in ipairs(sp0) do
    if s.p / SR < 0.75 and (not sp1[k] or sp1[k].p ~= s.p or sp1[k].c1 ~= s.c1) then same = false end
  end
  check(same, "splices well before the zone are unchanged")
  m2.zone = {}
  local _, sp2 = err(m2, 2.2, 2.6)
  local ident = #sp2 == #sp0
  for k, s in ipairs(sp0) do if not sp2[k] or sp2[k].p ~= s.p or sp2[k].c1 ~= s.c1 then ident = false end end
  check(ident, "an empty zone plans exactly as no zone")
  for _, s in ipairs(sp1) do
    if s.class == "voiced" then
      local j = math.abs(s.c1 - s.c0)
      local per = (s.p + s.c0) / SR < 1.5 and 240 or 320
      check(math.min(j % per, per - j % per) <= 3 and j <= R.ZONE_PERIODS * per + 3,
        "zone splices still jump whole periods, at most " .. R.ZONE_PERIODS .. " (" .. j .. ")")
    end
  end
end

if fails > 0 then
  print(fails .. " FAILED")
  os.exit(1)
end
print("all passed")
