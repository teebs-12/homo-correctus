-- Homo Correctus: pitch (f0) and voicing of a mono vocal, YIN-style (de Cheveigné & Kawahara 2002).
-- No REAPER calls (tested in tests/engine_test.lua).
--
-- Works on audio at a low rate (8 kHz is plenty for 70 .. 1000 Hz). For every frame (hop seconds apart, frame k
-- centred at k * hop) it computes the YIN difference function
--   d(tau) = sum_j (x[j] - x[j + tau])^2 = e0 + e(tau) - 2 r(tau)
-- with the cross term r(tau) from one FFT, normalises it by its running mean, and takes the first dip below
-- THRESH (or the deepest dip) as the period. A frame is voiced when that dip is below VOICED.

local F = require("fft")

local M = {}

M.SR = 8000
M.HOP = 0.005
M.W = 256            -- correlation window at 8 kHz (32 ms)
M.F_MIN, M.F_MAX = 70, 1000
M.THRESH = 0.15
M.VOICED = 0.25
M.SILENCE_DB = -55   -- frames quieter than this (dB below the take's loud parts) are unvoiced

local function median3(a, b, c)
  if a > b then a, b = b, a end
  if b > c then b = c end
  if a > b then b = a end
  return b
end

-- x: 1-based mono samples at sr (normally M.SR). nframes: frames to make (default: to the end of x).
-- Returns { n, hop, period = {seconds or 0}, voiced = {bool}, clarity = {0..1}, level = {dB rel. loud parts} }.
function M.track(x, sr, nframes, opts)
  opts = opts or {}
  local hop = opts.hop or M.HOP
  local W = math.floor(M.W * sr / M.SR + 0.5)
  local tmin = math.max(2, math.floor(sr / M.F_MAX))
  local tmax = math.ceil(sr / M.F_MIN)
  local L = W + tmax + 1
  local N = 1
  while N < L do N = N * 2 end
  local nx = #x
  nframes = nframes or (math.floor(nx / (hop * sr)) + 1)
  local re, im = {}, {}
  local d, cm = {}, {}
  local pre = {}
  local period, voiced, clarity, level = {}, {}, {}, {}
  local half = L // 2
  for k = 0, nframes - 1 do
    local s0 = math.floor(k * hop * sr + 0.5) - half      -- 0-based start of the segment
    -- a: first W samples (zero-padded); b: the whole segment. Packed as one complex FFT: z = a + i b.
    local e0 = 0
    pre[0] = 0
    for j = 1, N do
      local v = 0
      if j <= L then
        local idx = s0 + j
        if idx >= 1 and idx <= nx then v = x[idx] end
        pre[j] = pre[j - 1] + v * v
      end
      im[j] = v
      if j <= W then re[j] = v; e0 = e0 + v * v else re[j] = 0 end
    end
    if e0 < 1e-12 then
      period[k + 1], voiced[k + 1], clarity[k + 1], level[k + 1] = 0, false, 0, -200
    else
      F.fft(re, im, N, false)
      -- R[k] = conj(A[k]) * B[k], with A[k] = (Z[k] + conj(Z[-k])) / 2 and B[k] = (Z[k] - conj(Z[-k])) / (2i).
      -- Written back into re/im (pairs k and N-k are handled together, so nothing is overwritten too early).
      for kk = 0, N // 2 do
        local k2 = (N - kk) % N
        local zr, zi = re[kk + 1], im[kk + 1]
        local wr, wi = re[k2 + 1], -im[k2 + 1]        -- conj(Z[-k])
        local ar, ai = (zr + wr) / 2, (zi + wi) / 2
        local br, bi = (zi - wi) / 2, -(zr - wr) / 2
        -- conj(A) * B
        local rr = ar * br + ai * bi
        local ri = ar * bi - ai * br
        -- R at -k is conj(R at k) (r is real).
        re[kk + 1], im[kk + 1] = rr, ri
        if k2 ~= kk then re[k2 + 1], im[k2 + 1] = rr, -ri end
      end
      F.fft(re, im, N, true)
      -- d(tau) for tau = 0 .. tmax; e(tau) = energy of b[tau .. tau + W - 1].
      local run = 0
      local best_t, best_v = nil, math.huge
      local first_t
      for tau = 1, tmax do
        local r = re[tau + 1] / N
        local et = pre[tau + W] - pre[tau]
        local dv = e0 + et - 2 * r
        if dv < 0 then dv = 0 end
        d[tau] = dv
        run = run + dv
        cm[tau] = (run > 0) and dv * tau / run or 1
      end
      for tau = tmin, tmax - 1 do
        local v = cm[tau]
        if v < best_v then best_v, best_t = v, tau end
        if not first_t and v < M.THRESH then
          -- walk down to the bottom of this dip
          local t = tau
          while t + 1 < tmax and cm[t + 1] < cm[t] do t = t + 1 end
          first_t = t
        end
      end
      local t = first_t or best_t
      local v = cm[t]
      -- Parabolic interpolation on d around t.
      local frac = 0
      if t > 1 and t < tmax then
        local a, b, c = d[t - 1], d[t], d[t + 1]
        local den = a - 2 * b + c
        if den > 0 then frac = math.max(-0.5, math.min(0.5, 0.5 * (a - c) / den)) end
      end
      period[k + 1] = (t + frac) / sr
      clarity[k + 1] = math.max(0, 1 - v)
      voiced[k + 1] = v < M.VOICED
      level[k + 1] = 10 * math.log(e0 / W + 1e-20, 10)
    end
  end
  -- Level relative to the loud parts (95th percentile), and silence counts as unvoiced.
  local sorted = {}
  for i = 1, nframes do sorted[i] = level[i] end
  table.sort(sorted)
  local ref = sorted[math.max(1, math.floor(0.95 * nframes))] or 0
  for i = 1, nframes do
    level[i] = level[i] - ref
    if level[i] < M.SILENCE_DB then voiced[i] = false end
  end
  -- Median of 3 over voiced neighbours removes single-frame octave slips; lone voiced frames are dropped.
  local p2 = {}
  for i = 1, nframes do
    if voiced[i] then
      local a = voiced[i - 1] and period[i - 1] or period[i]
      local c = voiced[i + 1] and period[i + 1] or period[i]
      p2[i] = median3(a, period[i], c)
    else
      p2[i] = 0
    end
  end
  for i = 1, nframes do
    if voiced[i] and not voiced[i - 1] and not voiced[i + 1] then voiced[i], p2[i] = false, 0 end
  end
  return { n = nframes, hop = hop, period = p2, voiced = voiced, clarity = clarity, level = level }
end

return M
