-- Homo Correctus: turn mono audio into one feature frame every 10 ms. No REAPER calls (tested in tests/run.lua).
--
-- Per frame:
--   x      BANDS values in 0..1: the level in each of 20 log-spaced bands (100 Hz .. 8 kHz), on a 50 dB scale
--          relative to the take's loud parts, with each band's average removed so EQ / mic differences between
--          takes count less than timing
--   flux   0..1: how much the level rose since the previous frame (high at word and note starts)
--   energy 0..1: overall loudness on the same 50 dB scale (0 = silence / noise floor)
--
-- Frame k is centred at time k * HOP after the analysis start. The caller reads audio starting LEAD seconds
-- before the analysis start, so the first window is centred on it.

local F = require("fft")

local M = {}

M.SR = 22050          -- analysis sample rate (REAPER resamples when reading)
M.N = 512             -- window: 23 ms
M.HOP = 0.01          -- 10 ms between frames
M.LEAD = M.N / 2 / M.SR
M.BANDS = 20
M.F_LO, M.F_HI = 100, 8000
M.RANGE_DB = 50
-- Noise-like frames (consonants such as s, sh, f, t, k and breaths) have more level up high than down low;
-- sung vowels the other way round. Bands 1..LOW_BANDS are 100 .. ~900 Hz, the top HIGH_BANDS ~3 .. 8 kHz.
M.LOW_BANDS, M.HIGH_BANDS = 10, 5
M.NOISE_LO_DB, M.NOISE_HI_DB = -8, 4     -- tilt that counts as fully tonal / fully noise-like
local LOW_BANDS, HIGH_BANDS = 10, 5

local function percentile(t, n, p)
  local c = {}
  for i = 1, n do c[i] = t[i] end
  table.sort(c)
  if n == 0 then return 0 end
  local idx = math.max(1, math.min(n, math.floor(p * (n - 1) + 1.5)))
  return c[idx]
end
M.percentile = percentile

local band_cache = {}
local function bands_for(sr, n)
  local key = sr .. ":" .. n
  if band_cache[key] then return band_cache[key] end
  local df = sr / n
  local lo, hi = {}, {}
  local ratio = (M.F_HI / M.F_LO) ^ (1 / M.BANDS)
  local nyq_bin = n // 2
  for b = 1, M.BANDS do
    local f0 = M.F_LO * ratio ^ (b - 1)
    local f1 = M.F_LO * ratio ^ b
    local k0 = math.max(1, math.floor(f0 / df + 0.5))
    local k1 = math.min(nyq_bin, math.max(k0, math.floor(f1 / df + 0.5) - 1))
    lo[b], hi[b] = k0, k1
  end
  local w = {}
  for i = 1, n do w[i] = 0.5 - 0.5 * math.cos(2 * math.pi * (i - 1) / n) end
  local t = { lo = lo, hi = hi, win = w }
  band_cache[key] = t
  return t
end

-- samples: 1-based mono array at sr, starting LEAD seconds before the analysis start.
-- nframes: how many frames to make (missing samples count as silence).
function M.analyse(samples, sr, nframes)
  local n = M.N
  local bt = bands_for(sr, n)
  local lo, hi, win = bt.lo, bt.hi, bt.win
  local B = M.BANDS
  local frame, spec = {}, {}
  local raw = {}        -- log10 band power, frames * B
  local loud = {}       -- log10 total power
  local tilt = {}       -- dB: level above ~3 kHz minus level below ~900 Hz (high for s, sh, f, t, breaths)
  local nsamp = #samples
  local eps = 1e-12
  for k = 0, nframes - 1 do
    local s0 = math.floor(k * M.HOP * sr + 0.5)
    for i = 1, n do
      local v = samples[s0 + i]
      frame[i] = (v or 0) * win[i]
    end
    if s0 + 1 > nsamp then
      for i = 1, n // 2 + 1 do spec[i] = 0 end
    else
      F.power_spectrum(frame, n, spec)
    end
    local total, low, high = 0, 0, 0
    local base = k * B
    for b = 1, B do
      local sum = 0
      for j = lo[b], hi[b] do sum = sum + spec[j + 1] end
      total = total + sum
      if b <= LOW_BANDS then low = low + sum elseif b > B - HIGH_BANDS then high = high + sum end
      raw[base + b] = math.log(sum + eps, 10)
    end
    loud[k + 1] = math.log(total + eps, 10)
    tilt[k + 1] = 10 * math.log((high + eps) / (low + eps), 10)
  end

  -- Loudness reference: the take's loud parts (95th percentile), so takes at different levels compare.
  local ref = percentile(loud, nframes, 0.95)
  local range = M.RANGE_DB / 10
  local energy = {}
  for k = 1, nframes do
    energy[k] = math.max(0, math.min(1, (loud[k] - ref + range) / range))
  end

  -- Remove each band's average over the active frames (within 30 dB of the loud parts), keeping the overall
  -- average, so a brighter or darker take still lines up with the guide.
  local mean, cnt = {}, 0
  for b = 1, B do mean[b] = 0 end
  for k = 0, nframes - 1 do
    if loud[k + 1] > ref - 3 then
      cnt = cnt + 1
      local base = k * B
      for b = 1, B do mean[b] = mean[b] + raw[base + b] end
    end
  end
  local avg = 0
  if cnt > 0 then
    for b = 1, B do
      mean[b] = mean[b] / cnt
      avg = avg + mean[b]
    end
    avg = avg / B
  else
    for b = 1, B do mean[b] = 0 end
  end
  local x = {}
  for k = 0, nframes - 1 do
    local base = k * B
    for b = 1, B do x[base + b] = raw[base + b] - mean[b] + avg end
  end
  -- Band levels are measured against the loud parts of the take (95th percentile of all band values).
  local bref = percentile(x, nframes * B, 0.95)
  for i = 1, nframes * B do x[i] = math.max(0, math.min(1, (x[i] - bref + range) / range)) end

  -- Onset strength: summed rise across bands, scaled by the take's own strong onsets.
  local flux = { 0 }
  for k = 1, nframes - 1 do
    local s = 0
    local base, prev = k * B, (k - 1) * B
    for b = 1, B do
      local d = x[base + b] - x[prev + b]
      if d > 0 then s = s + d end
    end
    flux[k + 1] = s
  end
  local fref = percentile(flux, nframes, 0.98)
  if fref <= 0 then fref = 1 end
  for k = 1, nframes do flux[k] = math.min(1, flux[k] / fref) end

  -- Noise-likeness 0..1 from the tilt (lightly smoothed over 3 frames).
  local noise = {}
  local span = M.NOISE_HI_DB - M.NOISE_LO_DB
  for k = 1, nframes do
    local t = (tilt[math.max(1, k - 1)] + 2 * tilt[k] + tilt[math.min(nframes, k + 1)]) / 4
    noise[k] = math.max(0, math.min(1, (t - M.NOISE_LO_DB) / span))
  end

  return { n = nframes, B = B, x = x, flux = flux, energy = energy, hop = M.HOP, tilt = tilt, noise = noise }
end

return M
