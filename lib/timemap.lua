-- Homo Correctus: from the DTW timing path to the time map the renderer follows. No REAPER calls.
--
-- Output frame i (hop seconds apart) is guide frame i. For each frame the map gives
--   D[i]: how far (seconds) the dub audio that should play there sits from it: source time = output time + D[i]
--   T[i]: how far (seconds) the render may drift from D[i] before it splices: tight at the guide's word / note
--         starts (where timing is heard), looser inside held notes, loose where the guide is silent.
-- The renderer copies the dub unchanged while it stays within T, so the looser T is, the more of the dub plays
-- untouched, and the fewer splices there are.

local M = {}

M.TOL_ONSET = 0.005   -- s, from just before to just after each guide word / note start
M.TOL_SUNG = 0.020    -- s, where the guide is singing
M.TOL_LEGATO = 0.015  -- s, at note changes inside a sung line (no gap or consonant before them)
M.TOL_GAP = 0.040     -- s, where the guide is quiet
M.TOL_END = 0.010     -- s, at word ends: where a sung note stops before a gap or a stop consonant
M.TOL_CONS = 0.008    -- s, at consonant edges: where a hiss ("s", "sh", "f", "t", hard "c") starts or stops

-- Average of J over a window centred on each frame (narrowed near the ends, which stay fixed).
function M.smooth(J, half)
  local n = #J
  local pre = { [0] = 0 }
  for i = 1, n do pre[i] = pre[i - 1] + J[i] end
  local S = {}
  for i = 1, n do
    local w = math.min(half, i - 1, n - i)
    S[i] = (pre[i + w] - pre[i - w - 1]) / (2 * w + 1)
  end
  return S
end

-- Word / note starts: peaks in onset strength that clearly rise above their surroundings and lead into sound.
-- Returns 0-based frame numbers.
function M.onsets(feat, opts)
  opts = opts or {}
  local thr = opts.onset_threshold or 0.12
  local flux, energy = feat.flux, feat.energy
  local n = feat.n
  local out = {}
  local last = -math.huge
  for k = 1, n do
    local f = flux[k]
    local peak = true
    for d = -3, 3 do
      local v = flux[k + d]
      if d ~= 0 and v and v > f then peak = false break end
    end
    if peak then
      local sum, c = 0, 0
      for d = -10, 10 do
        local v = flux[k + d]
        if v then sum, c = sum + v, c + 1 end
      end
      local after = math.max(energy[k] or 0, energy[k + 1] or 0, energy[k + 2] or 0, energy[k + 3] or 0)
      if f > sum / c + thr and after > 0.35 and (k - 1) - last >= 5 then
        local j = k
        while j > 1 and k - j < 5 and flux[j - 1] >= 0.25 * f and flux[j - 1] < flux[j] do j = j - 1 end
        local start = j - 1
        if start - last >= 5 or last < 0 then
          out[#out + 1] = start
          last = start
        end
      end
    end
  end
  return out
end

-- Word ends: where a sung note stops before a gap or a stop consonant (the vowel of "could" before its "d").
-- A clear fall in level (at least 0.2 on the 50 dB scale, so 10 dB, within 2 frames) from a sung level, that
-- stays down for 3 frames, and is the steepest fall nearby. Returns 0-based frame numbers (the frame the fall
-- starts in).
function M.ends(feat)
  local E = feat.energy
  local n = feat.n
  local out = {}
  local last = -math.huge
  local function fall(k) return (E[k] or 0) - (E[k + 2] or 0) end
  for k = 4, n - 4 do
    local before = math.max(E[k - 2], E[k - 1], E[k])
    local f = fall(k)
    if before >= 0.6 and f >= 0.2 then
      local steepest = true
      for d = -3, 3 do
        if d ~= 0 and fall(k + d) > f then steepest = false break end
      end
      local down = math.max(E[k + 2], E[k + 3], E[k + 4] or 0)
      if steepest and down <= before - 0.15 and (k - 1) - last >= 8 then
        out[#out + 1] = k - 1
        last = k - 1
      end
    end
  end
  return out
end

-- Consonant edges: where a hiss (an "s", "sh", "f", "ch", or the burst of a "t" / hard "c") starts or stops.
-- A frame hisses when it is noise-like (noise >= 0.5) and audible (energy >= 0.3). An edge needs 3 hissing
-- frames on one side and 2 that do not on the other. Returns { {f = 0-based frame of the change, on = bool} }.
function M.hiss_edges(feat)
  local N, E = feat.noise, feat.energy
  local n = feat.n
  local h = {}
  for k = 1, n do h[k] = (N[k] or 0) >= 0.5 and (E[k] or 0) >= 0.3 end
  local out = {}
  for k = 3, n - 2 do
    if h[k] and h[k + 1] and h[k + 2] and not h[k - 1] and not h[k - 2] then
      out[#out + 1] = { f = k - 1, on = true }
    elseif not h[k] and not h[k + 1] and h[k - 1] and h[k - 2] and h[k - 3] then
      out[#out + 1] = { f = k - 1, on = false }
    end
  end
  return out
end

-- Hiss envelope, every 1 ms: how fast the share of high frequencies changes (dB per 5 ms; rises, or falls when
-- falls is true). x starts lead seconds before the range start.
local function hiss_env(x, sr, lead, nms, falls)
  local nx = #x
  local pe, pd = { [0] = 0 }, { [0] = 0 }
  for i = 1, nx do
    local v, p = x[i], x[i - 1] or 0
    pe[i] = pe[i - 1] + v * v
    pd[i] = pd[i - 1] + (v - p) * (v - p)
  end
  local half = math.floor(0.0025 * sr + 0.5)
  local r = {}
  for m = -5, nms do
    local c = math.floor((lead + m / 1000) * sr + 0.5)
    local a, b = math.max(0, c - half), math.min(nx, c + half)
    local e, d = 0, 0
    if b > a then e, d = pe[b] - pe[a], pd[b] - pd[a] end
    r[m] = 10 * math.log((d + 1e-10) / (e + 1e-10), 10)
  end
  local out = {}
  for m = 0, nms do
    local d = r[m] - r[m - 5]
    if falls then d = -d end
    out[m + 1] = d > 0 and d or 0
  end
  return out
end
M.hiss_env = hiss_env

-- Hiss level every 1 ms: the share of high frequencies (dB), over 5 ms. Index m + 1 = m ms after the range start.
local function hiss_level(x, sr, lead, nms)
  local nx = #x
  local pe, pd = { [0] = 0 }, { [0] = 0 }
  for i = 1, nx do
    local v, p = x[i], x[i - 1] or 0
    pe[i] = pe[i - 1] + v * v
    pd[i] = pd[i - 1] + (v - p) * (v - p)
  end
  local half = math.floor(0.0025 * sr + 0.5)
  local r = {}
  for m = 0, nms do
    local c = math.floor((lead + m / 1000) * sr + 0.5)
    local a, b = math.max(0, c - half), math.min(nx, c + half)
    local e, d = 0, 0
    if b > a then e, d = pe[b] - pe[a], pd[b] - pd[a] end
    r[m + 1] = 10 * math.log((d + 1e-10) / (e + 1e-10), 10)
  end
  return r
end
M.hiss_level = hiss_level

-- The ms where a hiss starts (on) or stops near cm ms: where the hiss level crosses halfway between its level
-- 15-40 ms before and 15-40 ms after. nil when there is no clear change there (less than 6 dB).
local function hiss_edge_ms(r, cm, on)
  local function med(a, b)
    local v = {}
    for m = a, b do
      local x = r[m + 1]
      if x then v[#v + 1] = x end
    end
    table.sort(v)
    return v[(#v + 1) // 2]
  end
  local pre, post = med(cm - 40, cm - 15), med(cm + 15, cm + 40)
  if not pre or not post then return nil end
  if on and post - pre < 6 then return nil end
  if not on and pre - post < 6 then return nil end
  local mid = (pre + post) / 2
  local best
  for m = cm - 25, cm + 25 do
    local a, b = r[m], r[m + 1]
    if a and b and ((on and a < mid and b >= mid) or (not on and a >= mid and b < mid)) then
      if not best or math.abs(m - cm) < math.abs(best - cm) then best = m end
    end
  end
  return best
end
M.hiss_edge_ms = hiss_edge_ms

-- Attack envelope: how fast the level rises (dB per 5 ms, rises only), every 1 ms. x starts lead seconds before
-- the range start; returns e with e[m + 1] = rise at m ms after the range start.
local function rise_env(x, sr, lead, nms, falls)
  local pre = { [0] = 0 }
  local nx = #x
  for i = 1, nx do pre[i] = pre[i - 1] + x[i] * x[i] end
  local half = math.floor(0.0025 * sr + 0.5)
  local lvl = {}
  for m = -5, nms do
    local c = math.floor((lead + m / 1000) * sr + 0.5)
    local a, b = math.max(0, c - half), math.min(nx, c + half)
    local e = (b > a) and (pre[b] - pre[a]) / (b - a) or 0
    lvl[m] = 10 * math.log(e + 1e-10, 10)
  end
  local r = {}
  for m = 0, nms do
    local d = lvl[m] - lvl[m - 5]
    if falls then d = -d end
    r[m + 1] = d > 0 and d or 0
  end
  return r
end

-- Lag (ms) between guide and dub attack envelopes around guide time gm (ms): the lag in lo .. hi with the best
-- normalised correlation over gm - 30 .. gm + 60 ms. Returns lag, correlation.
local function match_attack(ge, de, gm, lo, hi, w0, w1)
  local best, bl = -1, nil
  local n = #ge
  for lag = lo, hi do
    local sab, saa, sbb = 0, 0, 0
    for m = gm - (w0 or 30), gm + (w1 or 60) do
      local u, v = ge[m + 1] or 0, de[m + lag + 1] or 0
      sab, saa, sbb = sab + u * v, saa + u * u, sbb + v * v
    end
    local q = (saa > 0 and sbb > 0) and sab / math.sqrt(saa * sbb) or 0
    if q > best then best, bl = q, lag end
  end
  return bl, best
end

M.level_env = rise_env
M.match_env = match_attack

local function median(t)
  table.sort(t)
  local n = #t
  if n == 0 then return 0 end
  if n % 2 == 1 then return t[(n + 1) // 2] end
  return (t[n // 2] + t[n // 2 + 1]) / 2
end

-- gfeat, dfeat: features of guide and dub over the same range (features.analyse). J: dtw.align path.
-- gs, ds, sr (optional): the mono samples features were made from (starting features.LEAD before the range), used
--   to measure each word start to the millisecond.
-- opts: tightness 0..1 (default 1), tol_onset / tol_sung / tol_gap (s).
-- The map is built from anchors: at each guide word / note start, how far the dub's matching start is (its own
-- detected start near where DTW puts it, measured on the attack envelopes when audio is given); inside long
-- stretches without starts, the DTW path's median. Between anchors it is interpolated, and the tolerance is
-- loose there, so the renderer moves the timing wherever it is cheapest to do so.
-- Returns { n, hop, D = {s}, T = {s}, g_onsets, d_onsets, anchors = { {f, off, q, hard} } }.
function M.build(gfeat, dfeat, J, opts, gs, ds, sr, lead)
  opts = opts or {}
  local hop = gfeat.hop
  local t = opts.tightness or 1
  local n = #J
  local gon = M.onsets(gfeat, opts)
  local don = M.onsets(dfeat, opts)
  local function path_median(a, b)
    local v = {}
    for k = math.max(0, a), math.min(n - 1, b) do v[#v + 1] = J[k + 1] - k end
    return median(v)
  end

  local ge, de
  if gs and ds then
    local nms = math.floor(n * hop * 1000) + 1
    ge = rise_env(gs, sr, lead, nms)
    de = rise_env(ds, sr, lead, nms)
  end
  local word_ends = opts.word_ends ~= false
  local gend = word_ends and M.ends(gfeat) or {}
  local dend = word_ends and M.ends(dfeat) or {}
  local ends = {}
  local cons = {}

  local anchors = {}
  local D = {}
  if (opts.mode or "path") == "path" then
    -- The smoothed path, with each guide word start fine-tuned on the attack where the match is clear.
    local S = M.smooth(J, opts.smooth_frames or 5)
    for i = 1, n do D[i] = (S[i] - (i - 1)) * hop end
    if ge and opts.refine ~= false then
      local corr = {}
      for i = 1, n do corr[i] = 0 end
      for _, o in ipairs(gon) do
        local gm = math.floor(o * hop * 1000 + 0.5)
        local c = math.floor(D[o + 1] * 1000 + 0.5)
        local lag, q = match_attack(ge, de, gm, c - 12, c + 12)
        local d = 0
        if lag and q > (opts.refine_q or 0.7) and math.abs(lag - c) < 12 then d = (lag - c) / 1000 end
        anchors[#anchors + 1] = { f = o, off = D[o + 1] + d, q = d ~= 0 and q or 0, hard = true }
        -- spread the correction over the attack: full from 1 frame before to 4 after, fading over 3 more
        for i = o - 4, o + 7 do
          if i >= 0 and i < n then
            local w = (i < o - 1) and (i - (o - 4)) / 3 or (i > o + 4) and ((o + 7) - i) / 3 or 1
            if math.abs(d * w) > math.abs(corr[i + 1]) then corr[i + 1] = d * w end
          end
        end
      end
      for i = 1, n do D[i] = D[i] + corr[i] end
    else
      for _, o in ipairs(gon) do anchors[#anchors + 1] = { f = o, off = D[o + 1], q = 0, hard = true } end
    end
    -- Word ends: line up where each guide note stops with where the dub's matching note stops. The difference
    -- is spread over the note before it (the vowel is lengthened or shortened bit by bit) and handed back in the
    -- gap after it, before the next word starts.
    if #gend > 0 and #dend > 0 then
      local gfe, dfe
      if gs and ds then
        local nms = math.floor(n * hop * 1000) + 1
        gfe = rise_env(gs, sr, lead, nms, true)
        dfe = rise_env(ds, sr, lead, nms, true)
      end
      local max_end = opts.end_max or 0.060
      local corr = {}
      for i = 1, n do corr[i] = 0 end
      local oi, di = 1, 1
      for _, og in ipairs(gend) do
        local exp = og + D[og + 1] / hop                 -- where the path puts the dub's end
        while dend[di + 1] and dend[di + 1] <= exp do di = di + 1 end
        local best
        for k = math.max(1, di - 1), math.min(#dend, di + 1) do
          local d = math.abs(dend[k] - exp)
          if d <= 6 and (not best or d < math.abs(best - exp)) then best = dend[k] end
        end
        if best then
          local off = (best - og) * hop
          local q = 0
          if gfe then
            local gm = math.floor(og * hop * 1000 + 0.5)
            local c = math.floor(off * 1000 + 0.5)
            local lag, qq = match_attack(gfe, dfe, gm, c - 12, c + 12)
            if lag and qq > 0.6 and math.abs(lag - c) < 12 then off, q = lag / 1000, qq end
          end
          local d = off - D[og + 1]
          if math.abs(d) <= max_end then
            -- the note before: from just after its start (or 300 ms back) up to the end
            while gon[oi + 1] and gon[oi + 1] < og do oi = oi + 1 end
            local a = math.max(og - 30, (gon[oi] and gon[oi] < og) and gon[oi] + 5 or og - 30)
            if a > og - 3 then a = og - 3 end
            -- the gap after: back to the path before the next start (at most 100 ms)
            local nx = og + 10
            for _, o in ipairs(gon) do if o > og + 1 then nx = math.min(nx, o - 1) break end end
            local b = math.max(nx, og + 2)
            for i = a, b do
              if i >= 0 and i < n then
                local w
                if i < og - 1 then w = (i - a + 1) / (og - a)
                elseif i <= og + 1 then w = 1
                else w = (b - i) / (b - og - 1) end
                if math.abs(d * w) > math.abs(corr[i + 1]) then corr[i + 1] = d * w end
              end
            end
            ends[#ends + 1] = { f = og, off = off, q = q, d = d, a = a, b = b }
          end
        end
      end
      for i = 1, n do D[i] = D[i] + corr[i] end
    end
    -- Consonant edges: line up where each hiss starts and stops with the dub's matching hiss. Each edge gets its
    -- own offset; between edges close together (the start and end of one "s") the offset goes straight from one
    -- to the other (so the hiss itself is lengthened or shortened), elsewhere it eases in over the sound before
    -- (up to 300 ms) and back out over the sound after (up to 100 ms). Word starts measured on their attack keep
    -- their timing.
    if opts.consonants and gs and ds then
      local gh, dh = M.hiss_edges(gfeat), M.hiss_edges(dfeat)
      local nms = math.floor(n * hop * 1000) + 1
      local glev, dlev = hiss_level(gs, sr, lead, nms), hiss_level(ds, sr, lead, nms)
      -- word starts measured on their attack are never moved; other word / note starts are held where they are
      -- unless a hiss edge is right at them (then the edge times them)
      local fixed, soft = {}, {}
      local gE0, gN0 = gfeat.energy, gfeat.noise
      local function is_word(o)          -- a gap or a consonant just before (as for the tolerances below)
        local emin, nmax = 1, 0
        for i = math.max(0, o - 6), math.max(0, o - 1) do
          emin = math.min(emin, gE0[i + 1])
          if gN0 then nmax = math.max(nmax, gN0[i + 1]) end
        end
        return emin < 0.35 or nmax > 0.5
      end
      for _, an in ipairs(anchors) do
        if an.q > 0 or is_word(an.f) then fixed[#fixed + 1] = an.f else soft[#soft + 1] = an.f end
      end
      local max_c = opts.cons_max or 0.060
      for _, e in ipairs(gh) do
        -- only changes between a sung sound and a hiss (vowel -> "s", "s" -> vowel), never at or near a word
        -- start (word starts have their own, more reliable timing)
        local near = false
        for _, f in ipairs(fixed) do if math.abs(f - e.f) <= 3 then near = true break end end
        local gE = gfeat.energy
        local sung
        if e.on then sung = (gE[e.f] or 0) >= 0.5 and (gE[e.f - 1] or 0) >= 0.5
        else sung = (gE[e.f + 3] or 0) >= 0.5 and (gE[e.f + 4] or 0) >= 0.5 end
        if not near and sung then
          local exp = e.f + D[e.f + 1] / hop
          local best
          for _, x in ipairs(dh) do
            if x.on == e.on and math.abs(x.f - exp) <= 8 and (not best or math.abs(x.f - exp) < math.abs(best - exp)) then
              best = x.f
            end
          end
          if best then
            local off, q = (best - e.f) * hop, 0
            local gms = hiss_edge_ms(glev, math.floor((e.f + 1) * hop * 1000 + 0.5), e.on)
            local dms = hiss_edge_ms(dlev, math.floor((best + 1) * hop * 1000 + 0.5), e.on)
            if gms and dms and math.abs((dms - gms) / 1000 - off) <= 0.015 then off, q = (dms - gms) / 1000, 1 end
            local d = off - D[e.f + 1]
            if math.abs(d) <= max_c then cons[#cons + 1] = { f = e.f, on = e.on, off = off, q = q, d = d } end
          end
        end
      end
      if #cons > 0 then
        -- correction points (frame, value), interpolated in between; 0 where nothing is corrected
        local pts = {}
        for _, f in ipairs(fixed) do
          pts[#pts + 1] = { f = f - 1, v = 0 }
          pts[#pts + 1] = { f = f + 4, v = 0 }
        end
        for _, f in ipairs(soft) do
          local edge_here = false
          for _, e in ipairs(cons) do if math.abs(e.f - f) <= 3 then edge_here = true break end end
          if not edge_here then
            pts[#pts + 1] = { f = f - 1, v = 0 }
            pts[#pts + 1] = { f = f + 4, v = 0 }
          end
        end
        for _, e in ipairs(cons) do
          pts[#pts + 1] = { f = e.f - 1, v = e.d, edge = e }
          pts[#pts + 1] = { f = e.f + 1, v = e.d, edge = e }
        end
        table.sort(pts, function(a, b) return a.f < b.f end)
        local full = {}
        for k, p in ipairs(pts) do
          if k == 1 or p.f > full[#full].f then full[#full + 1] = p end
        end
        pts = {}
        for k, p in ipairs(full) do
          local prev, nxt = full[k - 1], full[k + 1]
          if p.edge and p.f == p.edge.f - 1 and (not prev or prev.f < p.f - 30) then
            pts[#pts + 1] = { f = p.f - 30, v = 0 }
          end
          pts[#pts + 1] = p
          if p.edge and p.f == p.edge.f + 1 and (not nxt or nxt.f > p.f + 10) then
            pts[#pts + 1] = { f = p.f + 10, v = 0 }
          end
        end
        -- where the ease-in starts for each edge (for the tolerance below)
        for k, p in ipairs(pts) do
          if p.edge and p.f == p.edge.f - 1 then p.edge.a = pts[k - 1] and pts[k - 1].f or p.f end
        end
        local k = 1
        for i = 0, n - 1 do
          while pts[k + 1] and pts[k + 1].f <= i do k = k + 1 end
          local a, b = pts[k], pts[k + 1]
          local v = 0
          if a and i >= a.f then
            if b then v = a.v + (b.v - a.v) * (i - a.f) / (b.f - a.f) else v = (i == a.f) and a.v or 0 end
          end
          D[i + 1] = D[i + 1] + v
        end
      end
    end
    for i = 1, n do D[i] = t * D[i] end
  else
  local di = 1
  for _, o in ipairs(gon) do
    local est = J[o + 1] - o
    -- the dub's own start nearest to where the path puts it
    while don[di + 1] and don[di + 1] <= o + est do di = di + 1 end
    local best
    for k = math.max(1, di - 1), math.min(#don, di + 1) do
      local d = math.abs(don[k] - (o + est))
      if d <= 6 and (not best or d < math.abs(best - (o + est))) then best = don[k] end
    end
    local off = best and (best - o) or path_median(o, o + 6)
    local off_ms, q = off * hop * 1000, 0
    if ge then
      local gm = math.floor(o * hop * 1000 + 0.5)
      local c = math.floor(off_ms + 0.5)
      local lag, qq = match_attack(ge, de, gm, c - 20, c + 20)
      if lag and qq > 0.5 then off_ms, q = lag, qq end
    end
    anchors[#anchors + 1] = { f = o, off = off_ms / 1000, q = q, hard = true }
  end
  -- Long stretches without word starts (held notes, long gaps): the path's median every 30 frames.
  local all = {}
  local prev = -1
  local function fill(a, b)
    if b - a > 45 then
      for f = a + 30, b - 15, 30 do
        all[#all + 1] = { f = f, off = path_median(f - 10, f + 10) * hop, hard = false }
      end
    end
  end
  for _, an in ipairs(anchors) do
    fill(prev, an.f)
    all[#all + 1] = an
    prev = an.f
  end
  fill(prev, n - 1)
  if #all == 0 then all[1] = { f = 0, off = path_median(0, n - 1) * hop } end

  local k = 1
  for i = 0, n - 1 do
    while all[k + 1] and all[k + 1].f <= i do k = k + 1 end
    local a, b = all[k], all[k + 1]
    local v
    if i <= a.f or not b then v = a.off
    else v = a.off + (b.off - a.off) * (i - a.f) / (b.f - a.f) end
    D[i + 1] = t * v
  end

  end

  local tol_on = opts.tol_onset or M.TOL_ONSET
  local tol_sung = opts.tol_sung or M.TOL_SUNG
  local tol_gap = opts.tol_gap or M.TOL_GAP
  local T = {}
  local gE = gfeat.energy
  for i = 1, n do
    -- sung if the guide is singing here or just around (so a note's tail and lead-in count as sung)
    local e = math.max(gE[i], gE[i - 1] or 0, gE[i + 1] or 0)
    T[i] = (e >= 0.3) and tol_sung or tol_gap
  end
  -- Tight only at real word starts: after a gap or a consonant in the guide. A note change inside a sung line
  -- is held more loosely, so the render does not chase small timing differences back and forth (flutter).
  local tol_leg = opts.tol_legato or M.TOL_LEGATO
  local gN = gfeat.noise
  for _, an in ipairs(anchors) do
    local o = an.f
    local emin, nmax = 1, 0
    for i = math.max(0, o - 6), math.max(0, o - 1) do
      emin = math.min(emin, gE[i + 1])
      if gN then nmax = math.max(nmax, gN[i + 1]) end
    end
    an.word = emin < 0.35 or nmax > 0.5
    local tol = an.word and tol_on or tol_leg
    for i = o - 1, o + 4 do
      if i >= 0 and i < n then T[i + 1] = math.min(T[i + 1], tol) end
    end
  end
  local tol_end = opts.tol_end or M.TOL_END
  for _, e in ipairs(ends) do
    -- Where the end needs moving, hold the whole note before it to the word-end tolerance too, so the
    -- lengthening / shortening starts early and is spread over the note (within the speed limit) instead of
    -- being left to the last moment.
    local from = (math.abs(e.d * t) > tol_end) and e.a or e.f - 1
    for i = from, e.f + 1 do
      if i >= 0 and i < n then T[i + 1] = math.min(T[i + 1], tol_end) end
    end
  end
  local tol_cons = opts.tol_cons or M.TOL_CONS
  local fast = {}
  for _, e in ipairs(cons) do
    -- held from where the correction starts when there is something to move, so it is spread out; notes may
    -- change speed a little more there (fast)
    local from = (math.abs(e.d * t) > tol_cons and e.a) and math.max(e.a, e.f - 30) or e.f - 1
    for i = from, e.f + 1 do
      if i >= 0 and i < n then
        T[i + 1] = math.min(T[i + 1], tol_cons)
        if from < e.f - 1 then fast[i] = true end
      end
    end
  end
  return { n = n, hop = hop, D = D, T = T, g_onsets = gon, d_onsets = don, anchors = anchors, ends = ends, cons = cons, fast = fast,
    g_ends = gend, d_ends = dend }
end

return M
