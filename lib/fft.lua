-- Homo Correctus: FFT helpers. No REAPER calls, so they are tested outside REAPER (tests/run.lua).
-- The complex FFT is the one from Phase Align. power_spectrum() adds a real-input transform that runs an FFT of
-- half the size, which is about twice as fast as transforming the real frame as complex.

local M = {}

local plans = {}

local function plan(n)
  local p = plans[n]
  if p then return p end
  local bits = 0
  while (1 << bits) < n do bits = bits + 1 end
  assert((1 << bits) == n, "FFT size must be a power of two")
  local rev = {}
  for i = 0, n - 1 do
    local r, x = 0, i
    for _ = 1, bits do
      r = (r << 1) | (x & 1)
      x = x >> 1
    end
    rev[i + 1] = r + 1
  end
  local cs, sn = {}, {}
  for k = 0, n // 2 - 1 do
    cs[k + 1] = math.cos(2 * math.pi * k / n)
    sn[k + 1] = math.sin(2 * math.pi * k / n)
  end
  p = { rev = rev, cos = cs, sin = sn }
  plans[n] = p
  return p
end

-- Transform re/im (length n, a power of two, 1-based) in place. Forward uses e^(-i...); inverse (inv = true)
-- uses e^(+i...) and is not scaled: divide by n afterwards.
function M.fft(re, im, n, inv)
  local p = plan(n)
  local rev, cs, sn = p.rev, p.cos, p.sin
  for i = 1, n do
    local j = rev[i]
    if j > i then
      re[i], re[j] = re[j], re[i]
      im[i], im[j] = im[j], im[i]
    end
  end
  local sign = inv and 1 or -1
  local size = 2
  while size <= n do
    local half = size // 2
    local step = n // size
    for start = 1, n, size do
      local k = 1
      for j = start, start + half - 1 do
        local wr, wi = cs[k], sign * sn[k]
        local l = j + half
        local xr, xi = re[l], im[l]
        local tr = wr * xr - wi * xi
        local ti = wr * xi + wi * xr
        local ur, ui = re[j], im[j]
        re[j], im[j] = ur + tr, ui + ti
        re[l], im[l] = ur - tr, ui - ti
        k = k + step
      end
    end
    size = size * 2
  end
end

-- Power spectrum of n real samples (n a power of two, at least 4).
--   frame: 1-based array of n real values (already windowed)
--   out:   receives n/2 + 1 values, out[k + 1] = |X[k]|^2 for k = 0 .. n/2
-- Scratch tables are cached per size, so calling this per frame does not allocate.
local scratch = {}
function M.power_spectrum(frame, n, out)
  local h = n // 2
  local s = scratch[n]
  if not s then
    local tc, ts = {}, {}
    for k = 0, h do
      tc[k + 1] = math.cos(2 * math.pi * k / n)
      ts[k + 1] = math.sin(2 * math.pi * k / n)
    end
    s = { re = {}, im = {}, tc = tc, ts = ts }
    scratch[n] = s
  end
  local re, im, tc, ts = s.re, s.im, s.tc, s.ts
  -- Pack even samples as real parts and odd samples as imaginary parts.
  for k = 1, h do
    re[k] = frame[2 * k - 1]
    im[k] = frame[2 * k]
  end
  M.fft(re, im, h, false)
  -- Unpack: X[k] = E[k] + e^(-2*pi*i*k/n) * O[k], where E and O are the spectra of the even and odd samples.
  for k = 0, h do
    local a = (k % h) + 1          -- Z[k]
    local b = ((h - k) % h) + 1    -- Z[h - k]
    local zr, zi = re[a], im[a]
    local cr, ci = re[b], -im[b]   -- conj(Z[h - k])
    local er, ei = (zr + cr) * 0.5, (zi + ci) * 0.5
    -- O[k] = (Z[k] - conj(Z[h-k])) / (2i)
    local dr, di = (zr - cr) * 0.5, (zi - ci) * 0.5
    local orr, oi = di, -dr
    local wr, wi = tc[k + 1], -ts[k + 1]
    local xr = er + wr * orr - wi * oi
    local xi = ei + wr * oi + wi * orr
    out[k + 1] = xr * xr + xi * xi
  end
  return out
end

return M
