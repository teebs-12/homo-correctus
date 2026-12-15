-- Homo Correctus: the render engine. No REAPER calls (tested in tests/engine_test.lua).
--
-- The output is the dub's own samples, copied unchanged at a whole-sample offset c (output sample k plays source
-- sample k + c). Only when the time map wants the dub more than the tolerance away from where it is does the
-- engine change c, with a splice: a short crossfade from the source at the old offset to the source at the new one.
-- What a splice may do depends on what the dub is doing there:
--   voiced (sung vowels, voiced consonants): the jump is a whole number of pitch periods (1 .. 3), so the
--       waveform continues in phase and pitch and formants are untouched (the idea of TD-PSOLA, Moulines &
--       Charpentier 1990, applied a period at a time); crossfade 2 periods.
--   noise (s, sh, f, t, k, breaths): any jump up to 30 ms, at the best-matching point nearby (WSOLA, Verhelst &
--       Roelands 1993); crossfade 10 ms.
--   silence: any jump; crossfade 3 ms.
-- Every splice point is fine-tuned by normalised cross-correlation of the two waveforms (coarse at 8 kHz, then
-- sample-exact), and never placed on a word / note start of the dub. Where to splice is chosen per drift: of all
-- points in the 400 ms before the drift goes over the tolerance, the one with the lowest cost (silence cheapest,
-- then noise, then voiced; quiet cheaper than loud; any timing error it leaves costs too).
-- All channels use the same splices, so stereo and multi-mic takes stay in phase.

local M = {}

M.LOOKBACK = 0.4        -- s: how far before a drift the splice may go
M.STEP = 0.0025         -- s: spacing of the points tried
M.MIN_SPACING = 0.03    -- s: between splices
M.HORIZON = 300         -- frames: how far ahead a new offset is fitted to the map
M.MAX_PERIODS = 1       -- pitch periods per voiced splice (more, smaller steps spread the change evenly)
M.NOISE_MAX = 0.015     -- s: largest jump in noise (larger jumps repeat or drop a recognisable bit of consonant)
-- Speed limits: after a splice that moves the timing by j, the next one waits at least |j| / rate, so timing
-- changes are spread out instead of coming in bursts (bursts are heard as wobble and rushing). Voiced: one period
-- every ~80 ms at most (6 %); noise: 15 %; silence: no limit.
M.RATE_VOICED = 0.06
M.RATE_NOISE = 0.15
M.REVERSE_TIME = 0.5    -- s: a sung splice moving the other way from the last one within this time ...
M.REVERSE_COST = 8      -- ... costs this much more (going back and forth is heard as flutter)
M.XF_NOISE = 0.020
M.NOISE_RUN = 0.025      -- s: a noise splice needs steady noise this far before and after it (no t / k / p bursts)
M.XF_SIL = 0.003
M.XF_VOICED_MIN, M.XF_VOICED_MAX = 0.006, 0.020
M.E_SILENCE = 0.15      -- dub energy (0..1 on the 50 dB scale) below which unvoiced audio counts as silence
-- Quiet: unpitched, not hissy, and at least 14 dB down from the loud parts (the gap before a "d" or "t", a soft
-- tail). Jumps there can be larger than in a consonant: there is no recognisable sound to repeat or drop.
M.E_QUIET = 0.72
M.QUIET_MAX = 0.040     -- s: largest jump in quiet audio
M.XF_QUIET = 0.008      -- s: crossfade there
M.QUIET_RUN = 0.010     -- s: quiet audio needed either side of the crossfade
M.NOISE_MIN = 0.5       -- features.noise above which audio counts as noise even if the pitch tracker says voiced
-- Spot zones (map.zone[output frame] = strength 0..1, around a spot fix): there the planner may work harder to
-- reach the map, scaled by the strength. Outside zones none of this applies.
M.ZONE_RATE_VOICED = 0.25   -- sung speed limit at full strength
M.ZONE_RATE_NOISE = 0.30
M.ZONE_PERIODS = 5          -- pitch periods per sung splice at full strength (fewer, larger steps: measured on
                            -- a real double-tracked take, 5 / 25 % came closest to the map with the fewest splices)
M.ZONE_LOOKBACK = 0.8       -- s
M.ZONE_REVERSE = 0.25       -- share of the reversal cost left at full strength

local floor, abs, sqrt, min, max = math.floor, math.abs, math.sqrt, math.min, math.max

local function round(x) return floor(x + 0.5) end

-- Normalised cross-correlation of x[a + 1 .. a + len] and x[b + 1 .. b + len] (0-based starts; outside x is 0).
local function ncc(x, a, b, len)
  local n = #x
  local sab, saa, sbb = 0, 0, 0
  for i = 1, len do
    local u = x[a + i]
    local v = x[b + i]
    if a + i < 1 or a + i > n then u = 0 end
    if b + i < 1 or b + i > n then v = 0 end
    sab = sab + u * v
    saa = saa + u * u
    sbb = sbb + v * v
  end
  if saa <= 0 or sbb <= 0 then return 0 end
  return sab / sqrt(saa * sbb)
end
M.ncc = ncc

-- src: what the planner knows about the dub (all times are source times, 0 = first source sample):
--   sr, mono (native-rate mono, 1-based), x8 (mono at 8 kHz), pitch (pitch.track on x8),
--   feat (features.analyse of the dub: energy, noise, hop), onsets (dub word / note starts, feature frames).
-- map: timemap.build result. out_len: output length in samples.
-- Returns c0 (offset at the start) and the list of splices { p, c0, c1, L, lin, class, ncc }.
function M.plan(map, src, out_len, opts)
  opts = opts or {}
  local sr = src.sr
  local H = map.hop * sr
  local use_quiet = opts.quiet ~= false
  local n = map.n
  local Ds, Ts = {}, {}
  for i = 1, n do Ds[i] = map.D[i] * sr; Ts[i] = map.T[i] * sr end
  local feat, pt = src.feat, src.pitch
  local fhop, phop = feat.hop, pt.hop
  local r8 = sr / 8000
  local x8, mono = src.x8, src.mono

  -- Source feature frames where no crossfade may fall (word / note attacks of the dub).
  local ban = {}
  for _, o in ipairs(src.onsets or {}) do
    for f = o - 1, o + 5 do ban[f] = true end
  end
  -- Also any sudden rise in level (soft consonant starts the onset detector misses, like a quiet "s").
  do
    local E = feat.energy
    for k = 3, feat.n do
      if E[k] - E[k - 2] > 0.12 and E[k] > 0.15 then
        for f = k - 3, k + 2 do ban[f] = true end
      end
    end
  end
  -- In spot zones the ban covers only the attack itself: the onset to 30 ms after it, and the frames where the
  -- level is rising (not the 30 ms before), so the gap just before a word can take the timing change.
  local zone = map.zone
  local ban_z
  if zone and next(zone) then
    ban_z = {}
    for _, o in ipairs(src.onsets or {}) do
      for f = o - 1, o + 3 do ban_z[f] = true end
    end
    local E = feat.energy
    for k = 3, feat.n do
      if E[k] - E[k - 2] > 0.12 and E[k] > 0.15 then
        for f = k - 2, k do ban_z[f] = true end
      end
    end
  else
    zone = nil
  end
  local function zone_at(p)       -- strength of the spot zone at output sample p, or nil
    if not zone then return nil end
    return zone[floor(p / H)]
  end
  local function banned(s0, s1, z)   -- source samples
    local b = z and ban_z or ban
    local f0, f1 = floor(s0 / sr / fhop + 0.5), floor(s1 / sr / fhop + 0.5)
    for f = f0, f1 do if b[f] then return true end end
    return false
  end

  local function frame_of(arr_n, t, hop)
    local i = floor(t / hop + 0.5) + 1
    if i < 1 then i = 1 elseif i > arr_n then i = arr_n end
    return i
  end
  -- What the dub is doing at source sample s: class, energy, period (samples), pitch stability.
  local function classify(s, zq)
    local t = s / sr
    local fi = frame_of(feat.n, t, fhop)
    local e, nz = feat.energy[fi], feat.noise and feat.noise[fi] or 0
    local pi = frame_of(pt.n, t, phop)
    local v = pt.voiced[pi]
    if v and nz < M.NOISE_MIN then
      -- the median period over 45 ms, so a single-frame octave slip cannot set the jump
      local ps = {}
      for k = max(1, pi - 4), min(pt.n, pi + 4) do if pt.voiced[k] then ps[#ps + 1] = pt.period[k] end end
      table.sort(ps)
      local med = ps[(#ps + 1) // 2]
      -- octave check against the median over 400 ms: a run of frames read an octave too high or low
      local wide = {}
      for k = max(1, pi - 40), min(pt.n, pi + 40) do if pt.voiced[k] then wide[#wide + 1] = pt.period[k] end end
      table.sort(wide)
      local wm = wide[(#wide + 1) // 2]
      if med < 0.6 * wm then med = med * 2 elseif med > 1.7 * wm then med = med / 2 end
      local P = med * sr
      local pa, pb = pt.period[max(1, pi - 2)], pt.period[min(pt.n, pi + 2)]
      local stable = pa > 0 and pb > 0 and abs(pa - pb) / med < 0.04
        and (abs(pt.period[pi] - med) / med < 0.04 or abs(2 * pt.period[pi] - med) / med < 0.04)
      return "voiced", e, P, stable
    elseif e < M.E_SILENCE then
      return "silence", e
    elseif (use_quiet or zq) and nz < M.NOISE_MIN and e < M.E_QUIET then
      return "quiet", e
    end
    return "noise", e
  end
  local function kind(s, zq)
    local t = s / sr
    local fi = frame_of(feat.n, t, fhop)
    local e, nz = feat.energy[fi], feat.noise and feat.noise[fi] or 0
    local v = pt.voiced[frame_of(pt.n, t, phop)]
    if v and nz < M.NOISE_MIN then return "voiced" end
    if e < M.E_SILENCE then return "silence" end
    if (use_quiet or zq) and nz < M.NOISE_MIN and e < M.E_QUIET then return "quiet" end
    return "noise"
  end
  -- The same kind of sound all the way through both sides of a crossfade (and, for noise, steady noise for
  -- NOISE_RUN around both sides), so a splice never mixes an "s" into a vowel or chops into a consonant start.
  local run = round((opts.noise_run or M.NOISE_RUN) * sr)
  local qrun = round(M.QUIET_RUN * sr)
  local probe = round(0.005 * sr)
  local function same_kind(cls, a, b, L, zq)
    local lo, hi = 0, L
    if cls == "noise" then lo, hi = -run, L + run end
    if cls == "quiet" then lo, hi = -qrun, L + qrun end
    for _, base in ipairs({ a, b }) do
      for q = base + lo, base + hi, probe do
        if kind(q, zq) ~= cls then return false end
      end
      if kind(base + hi, zq) ~= cls then return false end
    end
    return true
  end
  local function voiced_at(s)
    local pi = frame_of(pt.n, s / sr, phop)
    local ps = {}
    for k = max(1, pi - 4), min(pt.n, pi + 4) do if pt.voiced[k] then ps[#ps + 1] = pt.period[k] end end
    if not pt.voiced[pi] or #ps == 0 then return false, 0 end
    table.sort(ps)
    return true, ps[(#ps + 1) // 2] * sr
  end

  local min_sp = round(M.MIN_SPACING * sr)
  local look = round((opts.lookback or M.LOOKBACK) * sr)
  local vcost = opts.voiced_cost or 4
  local rate_v = opts.rate_voiced or M.RATE_VOICED
  local rate_n = opts.rate_noise or M.RATE_NOISE
  local max_periods = opts.max_periods or M.MAX_PERIODS
  local noise_max = (opts.noise_max or M.NOISE_MAX) * sr
  local quiet_max = (opts.quiet_max or M.QUIET_MAX) * sr
  local voiced_ok, noise_ok = -math.huge, -math.huge
  local last_dir, last_dir_p = 0, -math.huge             -- direction and place of the last sung / noise splice
  local rev_t = round((opts.reverse_time or M.REVERSE_TIME) * sr)
  local rev_c = opts.reverse_cost or M.REVERSE_COST   -- earliest output samples for the next splice of each kind
  local step = max(1, round(M.STEP * sr))
  local splices = {}
  local c = round(Ds[1])
  local c_start = c
  local last_end = -math.huge      -- output sample where the last crossfade ended
  local last_p = -math.huge
  local scan = 0                   -- output frame (0-based) to look for the next drift from
  local guard = 0

  while true do
    guard = guard + 1
    if guard > 1e6 then error("render plan did not finish") end
    local bi
    for i = scan, n - 1 do
      if abs(Ds[i + 1] - c) > Ts[i + 1] then bi = i break end
    end
    if not bi then break end
    local b = round(bi * H)
    if b >= out_len then break end
    local zb = zone_at(b)
    local lk = look
    if zb then lk = max(look, round((M.LOOKBACK + zb * (M.ZONE_LOOKBACK - M.LOOKBACK)) * sr)) end
    local lo = max(last_p + min_sp, last_end, b - lk, 0)
    local hi = max(b, lo)
    -- Offsets that keep the render within tolerance from frame f on, for as many frames as possible ("taut
    -- string"): the band [blo, bhi] that fits all of them, and how many frames h that is.
    local bands = {}
    local function feasible(f)
      local r = bands[f]
      if r then return r[1], r[2], r[3] end
      local blo, bhi, h = -math.huge, math.huge, 0
      for i = f, min(n - 1, f + M.HORIZON) do
        local l2, h2 = max(blo, Ds[i + 1] - Ts[i + 1]), min(bhi, Ds[i + 1] + Ts[i + 1])
        if l2 > h2 then break end
        blo, bhi, h = l2, h2, i - f + 1
      end
      bands[f] = { blo, bhi, h }
      return blo, bhi, h
    end

    local cands = {}
    local p = hi
    while p >= lo do
      local s = p + c
      local f = math.min(n - 1, math.ceil(p / H))
      local blo, bhi, h = feasible(f)
      local v = max(blo, min(bhi, c))          -- the smallest move into the band
      local want = v - c
      if abs(want) < 1 then goto next_p end     -- already in the band from here: nothing to do at this point
      do
      local sgn = want >= 0 and 1 or -1
      local z = zone_at(p)
      local cls, e, P, stable = classify(s, z)
      local j, L, cost
      if cls == "voiced" then
        local mp = max_periods
        if z then mp = max(mp, round(max_periods + z * (M.ZONE_PERIODS - max_periods))) end
        local np = max(1, min(mp, math.ceil(abs(want) / P - 0.25)))
        j = sgn * np * P
        L = min(round((opts.xf_voiced_max or M.XF_VOICED_MAX) * sr), max(round(M.XF_VOICED_MIN * sr),
          round((opts.xf_periods or 2) * P)))
        cost = vcost + 6 * e
        if not stable then cost = cost + 3 end
        local v2, P2 = voiced_at(s + j)
        if not v2 or abs(P2 - P) / P > 0.05 then cost = cost + 2 end
      elseif cls == "quiet" then
        j = max(-quiet_max, min(quiet_max, want))
        L = round(M.XF_QUIET * sr)
        cost = 0.5 + 2 * e
      elseif cls == "noise" then
        j = max(-noise_max, min(noise_max, want))
        L = round((opts.xf_noise or M.XF_NOISE) * sr)
        cost = 1 + 3 * e
      else
        j = want
        L = round(M.XF_SIL * sr)
        cost = 0.2 + 2 * e
      end
      j = round(j)
      local allowed = cls == "silence" or cls == "quiet" or (cls == "voiced" and p >= voiced_ok) or (cls == "noise" and p >= noise_ok)
      if allowed and j ~= 0 and not banned(s, s + L, z) and not banned(s + j, s + j + L, z)
        and same_kind(cls, s, s + j, L, z) then
        local c1 = c + j
        local miss = max(0, blo - c1, c1 - bhi) / sr * 1000      -- ms outside the band
        -- how long the new offset itself stays within tolerance (landing just outside the band would only call
        -- for another splice straight away, often back the other way)
        local h1 = 0
        for i = f, min(n - 1, f + M.HORIZON) do
          if abs(Ds[i + 1] - c1) <= Ts[i + 1] then h1 = h1 + 1 else break end
        end
        if cls == "voiced" and last_dir ~= 0 and (j > 0 and 1 or -1) ~= last_dir and p - last_dir_p < rev_t then
          cost = cost + (z and rev_c * (1 - z * (1 - M.ZONE_REVERSE)) or rev_c)
        end
        cost = cost + 0.5 * miss + 4 * max(0, 40 - h1) / 40 + (h1 == 0 and 10 or 0)
          + 0.002 * (hi - p) / sr * 1000
        cands[#cands + 1] = { p = p, j = j, L = L, cls = cls, P = P, cost = cost, z = z }
      end
      end
      ::next_p::
      p = p - step
    end

    if #cands == 0 then
      scan = bi + 1
    else
      table.sort(cands, function(a, b2) return a.cost < b2.cost end)
      -- Fine-tune the best few by waveform match; the match counts in the choice.
      local best
      for k = 1, min(3, #cands) do
        local cd = cands[k]
        local q = 0
        local j = cd.j
        if cd.cls ~= "silence" then
          local R
          if cd.cls == "voiced" then R = cd.P / 3 else R = min(0.005 * sr, abs(cd.j) / 2) end
          local a8 = round((cd.p + c) / r8)
          local L8 = max(16, round(cd.L / r8))
          local R8 = max(1, round(R / r8))
          local nom8 = round((cd.p + c + cd.j) / r8)
          local bq, bj8 = -2, nom8
          for d = -R8, R8 do
            local v = ncc(x8, a8, nom8 + d, L8)
            if v > bq then bq, bj8 = v, nom8 + d end
          end
          local a = cd.p + c
          local nomf = round(bj8 * r8)
          local fr = round(r8) + 1
          bq = -2
          local bjf = nomf
          for d = -fr, fr do
            local v = ncc(mono, a, nomf + d, cd.L)
            if v > bq then bq, bjf = v, nomf + d end
          end
          j = bjf - a
          q = bq
          if j == 0 then j = cd.j end
        end
        local total = cd.cost + (cd.cls ~= "silence" and 3 * (1 - q) or 0)
        if not best or total < best.total then
          best = { p = cd.p, j = j, L = cd.L, cls = cd.cls, q = q, total = total, z = cd.z }
        end
      end
      local sp = { p = best.p, c0 = c, c1 = c + best.j, L = best.L, lin = best.q > 0.7, class = best.cls,
        ncc = best.q }
      splices[#splices + 1] = sp
      c = sp.c1
      local mv = abs(sp.c1 - sp.c0)
      if sp.class == "voiced" then last_dir, last_dir_p = (sp.c1 > sp.c0) and 1 or -1, sp.p end
      if sp.class == "voiced" or sp.class == "noise" then
        local r = (sp.class == "voiced") and rate_v or rate_n
        if sp.class == "voiced" and map.fast and map.fast[math.floor(sp.p / H)] then r = opts.rate_fast or 0.10 end
        local rn = rate_n
        local z = best.z
        if z then
          if sp.class == "voiced" then r = max(r, rate_v + z * (M.ZONE_RATE_VOICED - rate_v)) end
          if sp.class == "noise" then r = max(r, rate_n + z * (M.ZONE_RATE_NOISE - rate_n)) end
          rn = max(rate_n, rate_n + z * (M.ZONE_RATE_NOISE - rate_n))
        end
        voiced_ok = max(voiced_ok, sp.p + round(mv / r))
        noise_ok = max(noise_ok, sp.p + round(mv / rn))
      end
      last_p = sp.p
      last_end = sp.p + sp.L
      scan = math.ceil(sp.p / H)
    end
  end
  return c_start, splices
end

-- Copy the source through the splices. channels: list of 1-based source arrays. Returns a list of output arrays.
function M.render(channels, c_start, splices, out_len)
  local out = {}
  for ch = 1, #channels do
    local x = channels[ch]
    local y = {}
    local c = c_start
    local k = 0
    local function copy_to(k_end)   -- output samples k .. k_end - 1 at offset c (outside the source: silence)
      for kk = k, k_end - 1 do y[kk + 1] = x[kk + c + 1] or 0 end
      k = k_end
    end
    for _, sp in ipairs(splices) do
      if sp.p >= out_len then break end
      copy_to(sp.p)
      local L = min(sp.L, out_len - sp.p)
      local c0, c1 = sp.c0, sp.c1
      for i = 0, L - 1 do
        local w = (i + 0.5) / sp.L
        local go, gn
        if sp.lin then go, gn = 1 - w, w
        else go, gn = math.cos(w * math.pi / 2), math.sin(w * math.pi / 2) end
        local kk = sp.p + i
        local a = x[kk + c0 + 1] or 0
        local b = x[kk + c1 + 1] or 0
        y[kk + 1] = go * a + gn * b
      end
      k = sp.p + L
      c = c1
    end
    copy_to(out_len)
    out[ch] = y
  end
  return out
end

-- The offset in force at each map frame, and how far it is from the map (ms).
function M.offsets(map, sr, c_start, splices)
  local H = map.hop * sr
  local res = {}
  local c, si = c_start, 1
  for i = 0, map.n - 1 do
    local k = i * H
    while splices[si] and splices[si].p + splices[si].L / 2 <= k do c = splices[si].c1; si = si + 1 end
    res[i + 1] = c
  end
  return res
end

return M
