-- Homo Correctus: small signal helpers. No REAPER calls.

local M = {}

local KTAB = 512          -- kernel table points per zero crossing
local kernel_cache = {}

-- Windowed-sinc kernel table for zc zero crossings each side: tab[i] for |u| = i / KTAB zero crossings.
local function kernel(zc)
  local t = kernel_cache[zc]
  if t then return t end
  t = {}
  for i = 0, zc * KTAB + 1 do
    local u = i / KTAB
    local s = (u == 0) and 1 or math.sin(math.pi * u) / (math.pi * u)
    local w = (u >= zc) and 0 or (0.5 + 0.5 * math.cos(math.pi * u / zc))
    t[i] = s * w
  end
  kernel_cache[zc] = t
  return t
end

-- Resample x (1-based array) from sr_in to sr_out with a windowed-sinc filter (zc zero crossings each side,
-- default 8). Down-sampling low-passes at 95 % of the new Nyquist. Sample k of the output sits at time k / sr_out
-- like sample k of the input sits at k / sr_in (both 0-based).
function M.resample(x, sr_in, sr_out, zc)
  zc = zc or 8
  local tab = kernel(zc)
  local ratio = sr_out / sr_in
  local cut = math.min(1, ratio) * 0.95          -- cutoff relative to the input Nyquist
  local half = zc / cut                          -- kernel half-width in input samples
  local n_in = #x
  local n_out = math.floor(n_in * ratio)
  local out = {}
  local floor, ceil = math.floor, math.ceil
  local scale = cut * KTAB
  for k = 0, n_out - 1 do
    local t = k / ratio
    local i0, i1 = ceil(t - half), floor(t + half)
    if i0 < 0 then i0 = 0 end
    if i1 > n_in - 1 then i1 = n_in - 1 end
    local sum = 0
    for i = i0, i1 do
      local u = (i - t) * scale
      if u < 0 then u = -u end
      local j = floor(u)
      local f = u - j
      local a = tab[j]
      if a then
        local b = tab[j + 1] or 0
        sum = sum + x[i + 1] * (a + (b - a) * f)
      end
    end
    out[k + 1] = sum * cut
  end
  return out
end

-- Mono mix of channel arrays.
function M.mono(channels)
  if #channels == 1 then return channels[1] end
  local out, n, c = {}, #channels[1], #channels
  for i = 1, n do
    local s = 0
    for k = 1, c do s = s + channels[k][i] end
    out[i] = s / c
  end
  return out
end

return M
