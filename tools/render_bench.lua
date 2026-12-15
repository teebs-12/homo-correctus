-- Homo Correctus: render a real dub against its guide outside REAPER and report what affects sound quality.
-- Run from HomoCorrectus/:
--   lua5.4 tools/render_bench.lua guide.wav guide_item_pos dub.wav dub_item_pos out_dir [key=value ...]
-- The WAVs are the takes' source files (any rate / bit depth), each starting where its item starts (no take start
-- offset; the guide may continue past its item end as long as the file is continuous). Uses macOS afconvert for the
-- 22050 Hz analysis copy and the 8 kHz pitch copy (cached in out_dir/cache).
-- Settings: tightness (%), max_shift (ms), smooth (ms), tol_onset / tol_sung / tol_gap (ms),
--   loops=58.6-62.8,90-95 (project seconds: excerpts written as WAVs), full=0 to skip writing the full render.

package.path = "lib/?.lua;" .. package.path
local WAV = require("wav")
local FE = require("features")
local DTW = require("dtw")
local TM = require("timemap")
local P = require("pitch")
local R = require("render")

local gpath, gpos, dpath, dpos, outdir = arg[1], tonumber(arg[2]), arg[3], tonumber(arg[4]), arg[5]
assert(gpath and gpos and dpath and dpos and outdir, "usage: guide.wav guide_pos dub.wav dub_pos out_dir [k=v ...]")
local set = { tightness = 100, max_shift = 200, loops = "58.6-62.8", full = 1 }
for i = 6, #arg do
  local k, v = arg[i]:match("^([%w_]+)=(.+)$")
  if k then set[k] = tonumber(v) or v end
end

local clock = os.clock
local t_all = clock()
os.execute("mkdir -p '" .. outdir .. "/cache'")

local function converted(path, sr)
  local base = path:match("([^/]+)%.%w+$")
  local out = string.format("%s/cache/%s_%d.wav", outdir, base, sr)
  local f = io.open(out, "rb")
  if f then f:close() return out end
  local cmd = string.format("afconvert -f WAVE -d LEF32@%d -c 1 '%s' '%s'", sr, path, out)
  assert(os.execute(cmd), "afconvert failed: " .. cmd)
  return out
end

-- Read path from file time t0 to t1 (seconds); times before the file start read as silence.
local function read_range(path, t0, t1)
  local w = assert(WAV.read(path, math.max(0, t0), t1))
  if t0 < 0 then
    local pad = math.floor(-t0 * w.sr + 0.5)
    for c = 1, #w.ch do
      local x, y = w.ch[c], {}
      for i = 1, pad do y[i] = 0 end
      for i = 1, #x do y[pad + i] = x[i] end
      w.ch[c] = y
    end
  end
  return w
end

-- Source audio
local t = clock()
local dub = assert(WAV.read(dpath))
local sr = dub.sr
local dlen = #dub.ch[1] / sr
local g22p, d22p = converted(gpath, FE.SR), converted(dpath, FE.SR)
local d8p = converted(dpath, P.SR)
local glen = #assert(WAV.read(g22p)).ch[1] / FE.SR
local r0 = dpos
local r1 = math.min(dpos + dlen, gpos + glen)
local nframes = math.floor((r1 - r0) / FE.HOP) + 1
print(string.format("dub %.2f s at %d Hz, %d ch; aligned range %.3f .. %.3f s (read %.1f s)",
  dlen, sr, #dub.ch, r0, r1, clock() - t))

-- Analysis
t = clock()
local g22 = read_range(g22p, r0 - gpos - FE.LEAD, r1 - gpos + FE.LEAD).ch[1]
local d22 = read_range(d22p, r0 - dpos - FE.LEAD, r1 - dpos + FE.LEAD).ch[1]
local gf = FE.analyse(g22, FE.SR, nframes)
local df = FE.analyse(d22, FE.SR, nframes)
local W = math.max(2, math.floor(set.max_shift / 1000 / FE.HOP + 0.5))
local J = DTW.align(gf, df, W, {})
local map = TM.build(gf, df, J, {
  tightness = set.tightness / 100, mode = set.mode, refine = set.refine ~= 0, smooth_frames = math.floor((set.smooth or 100) / 20 + 0.5),
  tol_onset = set.tol_onset and set.tol_onset / 1000, tol_sung = set.tol_sung and set.tol_sung / 1000,
  tol_gap = set.tol_gap and set.tol_gap / 1000, tol_legato = set.tol_legato and set.tol_legato / 1000,
  word_ends = set.word_ends ~= 0, tol_end = set.tol_end and set.tol_end / 1000,
  consonants = set.cons == 1, tol_cons = set.tol_cons and set.tol_cons / 1000,
}, g22, d22, FE.SR, FE.LEAD)
local t_feat = clock() - t
t = clock()
local x8 = assert(WAV.read(d8p)).ch[1]
local pt = P.track(x8, P.SR)
local t_pitch = clock() - t

-- Render (the bench reads the dub from its item start, so source time = output time = project time - r0)
t = clock()
local mono = dub.ch[1]
local out_len = math.floor((r1 - r0) * sr + 0.5)
local src = { sr = sr, mono = mono, x8 = x8, pitch = pt, feat = df, onsets = map.d_onsets }
local c_start, splices = R.plan(map, src, out_len, { lookback = set.lookback, voiced_cost = set.voiced_cost,
  rate_voiced = set.rate_voiced, reverse_cost = set.reverse_cost, xf_periods = set.xf_periods, xf_voiced_max = set.xf_voiced_max, rate_noise = set.rate_noise, max_periods = set.max_periods, noise_max = set.noise_max, quiet = set.quiet ~= 0,
  noise_run = set.noise_run, xf_noise = set.xf_noise })
local t_plan = clock() - t
t = clock()
local out = R.render(dub.ch, c_start, splices, out_len)
local t_render = clock() - t
print(string.format("time: analysis %.1f s, pitch %.1f s, plan %.1f s, render %.1f s",
  t_feat, t_pitch, t_plan, t_render))

-- Splices
local count, xf, q_sum, q_n = { voiced = 0, noise = 0, silence = 0, quiet = 0 }, 0, 0, 0
local jumps = { voiced = 0, noise = 0, silence = 0, quiet = 0 }
for _, sp in ipairs(splices) do
  count[sp.class] = count[sp.class] + 1
  jumps[sp.class] = jumps[sp.class] + math.abs(sp.c1 - sp.c0) / sr * 1000
  xf = xf + sp.L
  if sp.class == "voiced" then q_sum, q_n = q_sum + sp.ncc, q_n + 1 end
end
local mins = (r1 - r0) / 60
print(string.format("splices: %d (%.0f / min): silence %d, quiet %d, noise %d, voiced %d (avg waveform match %.3f)",
  #splices, #splices / mins, count.silence, count.quiet, count.noise, count.voiced, q_n > 0 and q_sum / q_n or 0))
print(string.format("avg jump: silence %.1f ms, quiet %.1f ms, noise %.1f ms, voiced %.1f ms",
  jumps.silence / math.max(1, count.silence), jumps.quiet / math.max(1, count.quiet), jumps.noise / math.max(1, count.noise),
  jumps.voiced / math.max(1, count.voiced)))
local rev = 0
for i = 2, #splices do
  local a, b = splices[i - 1], splices[i]
  if (b.p - a.p) < 0.2 * sr and (a.c1 - a.c0) * (b.c1 - b.c0) < 0 then rev = rev + 1 end
end
local flutter = 0
for i = 2, #splices do
  local a, b = splices[i - 1], splices[i]
  if a.class == "voiced" and b.class == "voiced" and (b.p - a.p) < 0.5 * sr and (a.c1 - a.c0) * (b.c1 - b.c0) < 0 then
    flutter = flutter + 1
  end
end
print(string.format("FLUTTER: sung splices reversing direction within 500 ms: %d", flutter))
local lowq = 0
for _, sp in ipairs(splices) do if sp.class == "voiced" and sp.ncc < 0.8 then lowq = lowq + 1 end end
print(string.format("back-and-forth pairs (opposite jumps < 200 ms apart): %d; voiced splices matching < 0.8: %d",
  rev, lowq))
print(string.format("untouched audio: %.2f %% of the output is the dub's own samples, bit for bit",
  100 * (1 - xf / out_len)))

-- Timing at the guide's word / note starts: before (the dub as it was) and after.
local offs = R.offsets(map, sr, c_start, splices)
if set.dump then
  local a, b = tostring(set.dump):match("([%d%.]+)%-([%d%.]+)")
  local gon = {}
  for _, o in ipairs(map.g_onsets) do gon[o] = true end
  local don = {}
  for _, o in ipairs(map.d_onsets) do don[o] = true end
  for _, e in ipairs(map.cons or {}) do
    local tt = r0 + e.f * FE.HOP
    if tt >= tonumber(a) and tt <= tonumber(b) then
      print(string.format("CONS EDGE %.3f %s off %+.1f ms (match %.2f) correction %+.1f ms", tt, e.on and "on " or "off",
        e.off * 1000, e.q, e.d * 1000))
    end
  end
  for _, e in ipairs(TM.hiss_edges(gf)) do
    local tt = r0 + e.f * FE.HOP
    if tt >= tonumber(a) and tt <= tonumber(b) then print(string.format("guide hiss %s at %.2f", e.on and "on " or "off", tt)) end
  end
  for _, e in ipairs(TM.hiss_edges(df)) do
    local tt = r0 + e.f * FE.HOP
    if tt >= tonumber(a) and tt <= tonumber(b) then print(string.format("dub   hiss %s at %.2f", e.on and "on " or "off", tt)) end
  end
  for i = math.floor((tonumber(a) - r0) / FE.HOP), math.floor((tonumber(b) - r0) / FE.HOP) do
    local ps = math.floor(i * FE.HOP / pt.hop) + 1
    local an = ""
    for _, x in ipairs(map.anchors) do if x.f == i then an = string.format(" A q%.2f", x.q) end end
    print(string.format("%.2f D %6.1f T %4.1f c %6.1f  J %5.1f gE %.2f dE %.2f dN %.2f %s %s%s", r0 + i * FE.HOP,
      map.D[i + 1] * 1000, map.T[i + 1] * 1000, offs[i + 1] / sr * 1000, J[i + 1] - i, gf.energy[i + 1],
      df.energy[i + 1], df.noise[i + 1], pt.voiced[ps] and string.format("%5.0fHz", 1 / pt.period[ps]) or "   -   ",
      gon[i] and "G" or " ", don[i] and "D" or " ") .. an)
  end
end
local before, after = {}, {}
for _, o in ipairs(map.g_onsets) do
  if o < map.n then
    before[#before + 1] = math.abs(map.D[o + 1]) * 1000 / (set.tightness / 100 > 0 and set.tightness / 100 or 1)
    after[#after + 1] = math.abs(map.D[o + 1] - offs[o + 1] / sr) * 1000
  end
end
local function stats(a)
  local s = 0
  for _, v in ipairs(a) do s = s + v end
  local c = {}
  for i, v in ipairs(a) do c[i] = v end
  table.sort(c)
  return s / math.max(1, #a), c[math.max(1, math.floor(0.9 * #c))] or 0, c[#c] or 0
end
local nq = 0
for _, x in ipairs(map.anchors) do if x.q > 0 then nq = nq + 1 end end
print(string.format("anchors: %d word starts, %d measured on the attack to the ms", #map.anchors, nq))
-- Speed lurches in sung parts: how much faster / slower than normal the dub plays over each 100 ms.
do
  local sp_dev = {}
  local over = 0
  for i = 1, map.n - 10 do
    if gf.energy[i] > 0.3 and gf.energy[i + 10] > 0.3 then
      local ks = math.floor((i - 1) * FE.HOP / pt.hop) + 1
      if pt.voiced[ks] then
        local r = math.abs(offs[i + 10] - offs[i]) / (10 * FE.HOP * sr) * 100
        sp_dev[#sp_dev + 1] = r
        if r > 10 then over = over + 1 end
      end
    end
  end
  local avg, p90 = stats(sp_dev)
  table.sort(sp_dev)
  print(string.format("WOBBLE: speed change over 100 ms in sung parts: avg %.1f %%, 90%% within %.1f %%, 99%% within %.1f %%;" ..
    " %.1f %% of the time over 10 %%", avg, p90, sp_dev[math.floor(0.99 * #sp_dev)] or 0, 100 * over / math.max(1, #sp_dev)))
end
local ba, b9, bm = stats(before)
local aa, a9, am = stats(after)
print(string.format("word starts (%d): dub was off by avg %.1f ms (90%% within %.1f, max %.1f); " ..
  "render follows the map within avg %.1f ms (90%% within %.1f, max %.1f)", #before, ba, b9, bm, aa, a9, am))

-- Pitch: does the render keep the dub's pitch? Compare f0 of the output with f0 of the source where it came from.
local function write(name, chans, rate)
  local p = outdir .. "/" .. name
  assert(WAV.write(p, chans, rate or sr))
  return p
end
if set.full ~= 0 then
  t = clock()
  local full = write("hc_full.wav", out)
  local o8p = outdir .. "/cache/hc_full_8000.wav"
  os.remove(o8p)
  os.execute(string.format("afconvert -f WAVE -d LEF32@%d -c 1 '%s' '%s'", P.SR, full, o8p))
  -- Timing after the render, measured the same way as before it: DTW of the output against the guide.
  local o22p = outdir .. "/cache/hc_full_22050.wav"
  os.remove(o22p)
  os.execute(string.format("afconvert -f WAVE -d LEF32@%d -c 1 '%s' '%s'", FE.SR, full, o22p))
  local o22 = read_range(o22p, -FE.LEAD, r1 - r0 + FE.LEAD).ch[1]
  local of = FE.analyse(o22, FE.SR, nframes)
  local J2 = DTW.align(gf, of, W, {})
  local b_on, a_on, b_all, a_all = {}, {}, {}, {}
  local bw, aw = {}, {}
  for _, an in ipairs(map.anchors) do
    local o = an.f
    local sings = false                -- skip word starts where the dub is silent (nothing to line up)
    for i = o, math.min(nframes - 1, o + 8) do if df.energy[i + 1] >= 0.3 then sings = true break end end
    if sings then
    b_on[#b_on + 1] = math.abs(J[o + 1] - o) * FE.HOP * 1000
    a_on[#a_on + 1] = math.abs(J2[o + 1] - o) * FE.HOP * 1000
    if an.word then
      if set.list_starts then print(string.format("START %.2f %.0f %.0f", r0 + o * FE.HOP, b_on[#b_on], a_on[#a_on])) end
      bw[#bw + 1] = b_on[#b_on]
      aw[#aw + 1] = a_on[#a_on]
    end
    end
  end
  local q1, q2 = stats(bw)
  local r1, r2 = stats(aw)
  print(string.format("RE-MEASURED at real word starts (after a gap / consonant, %d): avg %.1f ms (90%% within %.0f) " ..
    "-> %.1f ms (90%% within %.0f)", #bw, q1, q2, r1, r2))
  for i = 1, nframes do
    if gf.energy[i] > 0.3 then
      b_all[#b_all + 1] = math.abs(J[i] - (i - 1)) * FE.HOP * 1000
      a_all[#a_all + 1] = math.abs(J2[i] - (i - 1)) * FE.HOP * 1000
    end
  end
  local x1, x2 = stats(b_on)
  local y1, y2 = stats(a_on)
  local z1 = stats(b_all)
  local w1 = stats(a_all)
  -- Word ends, measured on the output itself: each guide word end against the nearest word end in the dub
  -- (before) and in the render (after), to the ms on the level fall, where all three have one.
  do
    local nms = math.floor(nframes * FE.HOP * 1000) + 1
    local gfe = TM.level_env(g22, FE.SR, FE.LEAD, nms, true)
    local dfe = TM.level_env(d22, FE.SR, FE.LEAD, nms, true)
    local ofe = TM.level_env(o22, FE.SR, FE.LEAD, nms, true)
    local ge_, de_, oe_ = TM.ends(gf), TM.ends(df), TM.ends(of)
    local function nearest(list, x)
      local best
      for _, v in ipairs(list) do
        if math.abs(v - x) <= 8 and (not best or math.abs(v - x) < math.abs(best - x)) then best = v end
      end
      return best
    end
    local function lag_ms(fe, og, other)
      local gm = math.floor(og * FE.HOP * 1000 + 0.5)
      local c = math.floor((other - og) * FE.HOP * 1000 + 0.5)
      local lag, q = TM.match_env(gfe, fe, gm, c - 15, c + 15)
      if lag and q > 0.6 then return lag end
      return c
    end
    local eb, ea, big_b, big_a = {}, {}, 0, 0
    for _, og in ipairs(ge_) do
      local db = nearest(de_, J[og + 1])
      local oa = nearest(oe_, J2[og + 1])
      if db and oa then
        local b = math.abs(lag_ms(dfe, og, db))
        local a = math.abs(lag_ms(ofe, og, oa))
        eb[#eb + 1], ea[#ea + 1] = b, a
        if b > 20 then big_b = big_b + 1 end
        if a > 20 then big_a = big_a + 1 end
      end
    end
    local b1, b2 = stats(eb)
    local a1, a2 = stats(ea)
    print(string.format("WORD ENDS (%d found in guide, dub and render; %d lined up by the map): avg %.1f ms " ..
      "(90%% within %.0f, %d over 20 ms) -> %.1f ms (90%% within %.0f, %d over 20 ms)", #eb, #(map.ends or {}),
      b1, b2, big_b, a1, a2, big_a))
  end
  -- Consonant edges, measured the same way: each guide hiss start / stop against the dub's and the render's.
  do
    local nms = math.floor(nframes * FE.HOP * 1000) + 1
    local envs = {}
    for _, on in ipairs({ true, false }) do
      envs[on] = { TM.hiss_env(g22, FE.SR, FE.LEAD, nms, not on), TM.hiss_env(d22, FE.SR, FE.LEAD, nms, not on),
        TM.hiss_env(o22, FE.SR, FE.LEAD, nms, not on) }
    end
    local ge_, de_, oe_ = TM.hiss_edges(gf), TM.hiss_edges(df), TM.hiss_edges(of)
    local function nearest(list, x, on)
      local best
      for _, v in ipairs(list) do
        if v.on == on and math.abs(v.f - x) <= 8 and (not best or math.abs(v.f - x) < math.abs(best - x)) then best = v.f end
      end
      return best
    end
    local function lag_ms(which, e, other)
      local gm = math.floor(e.f * FE.HOP * 1000 + 0.5)
      local c = math.floor((other - e.f) * FE.HOP * 1000 + 0.5)
      local lag, q = TM.match_env(envs[e.on][1], envs[e.on][which], gm, c - 15, c + 15, 25, 25)
      if lag and q > 0.5 then return lag end
      return c
    end
    local eb, ea, big_b, big_a = {}, {}, 0, 0
    for _, e in ipairs(ge_) do
      local db = nearest(de_, J[e.f + 1], e.on)
      local oa = nearest(oe_, J2[e.f + 1], e.on)
      if db and oa then
        local b, a = math.abs(lag_ms(2, e, db)), math.abs(lag_ms(3, e, oa))
        eb[#eb + 1], ea[#ea + 1] = b, a
        if b > 20 then big_b = big_b + 1 end
        if a > 20 then big_a = big_a + 1 end
      end
    end
    local b1, b2 = stats(eb)
    local a1, a2 = stats(ea)
    print(string.format("CONSONANT EDGES (%d found in guide, dub and render; %d lined up by the map): avg %.1f ms " ..
      "(90%% within %.0f, %d over 20 ms) -> %.1f ms (90%% within %.0f, %d over 20 ms)", #eb, #(map.cons or {}),
      b1, b2, big_b, a1, a2, big_a))
  end
  print(string.format("RE-MEASURED timing vs guide (DTW, 10 ms steps): word starts avg %.1f ms (90%% within %.0f) " ..
    "-> after %.1f ms (90%% within %.0f); all sung frames %.1f -> %.1f ms", x1, x2, y1, y2, z1, w1))
  local o8 = assert(WAV.read(o8p)).ch[1]
  local po = P.track(o8, P.SR)
  local cents, big, nv = {}, 0, 0
  local si, c = 1, c_start
  for k = 1, po.n do
    local tout = (k - 1) * po.hop
    local s = tout * sr
    while splices[si] and splices[si].p + splices[si].L <= s do c = splices[si].c1; si = si + 1 end
    local ks = math.floor((s + c) / sr / pt.hop + 0.5) + 1
    if po.voiced[k] and pt.voiced[ks] and po.period[k] > 0 and pt.period[ks] > 0 then
      local d = math.abs(1200 * math.log(pt.period[ks] / po.period[k], 2))
      nv = nv + 1
      cents[nv] = d
      if d > 20 then big = big + 1 end
    end
  end
  table.sort(cents)
  print(string.format("pitch kept: median %.1f cents off, 99%% within %.1f cents, %.2f %% of sung frames off by " ..
    "more than 20 cents (%.1f s)", cents[math.max(1, nv // 2)] or 0, cents[math.max(1, math.floor(0.99 * nv))] or 0,
    100 * big / math.max(1, nv), clock() - t))
end

-- Excerpts for listening: guide, original dub, render, and guide left / render right (and guide / dub) to hear
-- the timing.
for a, b in tostring(set.loops):gmatch("([%d%.]+)%-([%d%.]+)") do
  a, b = tonumber(a), tonumber(b)
  local tag = string.format("%.1f-%.1f", a, b)
  local g = read_range(gpath, a - gpos, b - gpos).ch[1]
  local d = read_range(dpath, a - dpos, b - dpos).ch[1]
  local k0 = math.floor((a - r0) * sr + 0.5)
  local h = {}
  for i = 1, #g do h[i] = out[1][k0 + i] or 0 end
  write("loop_" .. tag .. "_guide.wav", { g })
  write("loop_" .. tag .. "_dub_original.wav", { d })
  write("loop_" .. tag .. "_dub_homo_correctus.wav", { h })
  write("loop_" .. tag .. "_LR_guide_vs_original.wav", { g, d })
  write("loop_" .. tag .. "_LR_guide_vs_homo_correctus.wav", { g, h })
  local n = 0
  for _, sp in ipairs(splices) do
    local ts = r0 + sp.p / sr
    if ts >= a and ts < b then
      n = n + 1
      local function f0at(smp)
        local k = math.floor(smp / sr / pt.hop + 0.5) + 1
        return pt.voiced[k] and 1 / pt.period[k] or 0
      end
      local fi = math.floor((sp.p + sp.c0) / sr / FE.HOP + 0.5) + 1
      print(string.format("  %s splice at %.3f s: %-7s jump %+6.1f ms (%4.1f periods) xf %4.1f ms match %.2f %s" ..
        " f0 old %3.0f new %3.0f  dE %.2f", tag, ts, sp.class, (sp.c1 - sp.c0) / sr * 1000,
        f0at(sp.p + sp.c0) > 0 and (sp.c1 - sp.c0) / sr * f0at(sp.p + sp.c0) or 0, sp.L / sr * 1000, sp.ncc,
        sp.lin and "lin" or "pow", f0at(sp.p + sp.c0), f0at(sp.p + sp.c1), df.energy[fi] or 0))
    end
  end
end
print(string.format("total %.1f s", clock() - t_all))
