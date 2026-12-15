-- Homo Correctus: read and write WAV files (PCM 16 / 24 / 32-bit, float 32 / 64-bit, any channel count).
-- No REAPER calls. Samples are floats in -1..1, one array per channel (1-based).

local M = {}

-- Returns { sr = rate, ch = { [1] = samples, ... }, bits = n, float = bool } or nil, error.
-- t0, t1 (seconds, optional): read only that part of the file.
function M.read(path, t0, t1)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local head = f:read(12)
  if not head or head:sub(1, 4) ~= "RIFF" or head:sub(9, 12) ~= "WAVE" then
    f:close()
    return nil, "not a WAV file"
  end
  local fmt, data_pos, data_len
  while true do
    local ch = f:read(8)
    if not ch or #ch < 8 then break end
    local id, len = ch:sub(1, 4), string.unpack("<I4", ch, 5)
    if id == "fmt " then
      fmt = f:read(len)
      if len % 2 == 1 then f:read(1) end
    elseif id == "data" then
      data_pos, data_len = f:seek(), len
      break
    else
      f:seek("cur", len + (len % 2))
    end
  end
  if not fmt or not data_pos then
    f:close()
    return nil, "no fmt or data chunk"
  end
  local tag, nch, sr = string.unpack("<I2I2I4", fmt)
  local bits = string.unpack("<I2", fmt, 15)
  if tag == 0xFFFE and #fmt >= 26 then tag = string.unpack("<I2", fmt, 25) end
  local isfloat = tag == 3
  if not (tag == 1 or tag == 3) then
    f:close()
    return nil, "unsupported WAV format " .. tag
  end
  local bps = bits // 8
  local frame = bps * nch
  local total = data_len // frame
  local i0 = t0 and math.max(0, math.floor(t0 * sr + 0.5)) or 0
  local i1 = t1 and math.min(total, math.floor(t1 * sr + 0.5)) or total
  local n = math.max(0, i1 - i0)
  f:seek("set", data_pos + i0 * frame)
  local out = {}
  for c = 1, nch do out[c] = {} end
  local fmtc, scale
  if isfloat then
    fmtc = bits == 64 and "<d" or "<f"
  elseif bits == 16 then
    fmtc, scale = "<i2", 1 / 32768
  elseif bits == 24 then
    fmtc, scale = "<i3", 1 / 8388608
  elseif bits == 32 then
    fmtc, scale = "<i4", 1 / 2147483648
  elseif bits == 8 then
    fmtc, scale = "<B", 1 / 128
  else
    f:close()
    return nil, "unsupported bit depth " .. bits
  end
  local CH = 65536
  local k = 0
  while k < n do
    local m = math.min(CH, n - k)
    local buf = f:read(m * frame)
    if not buf then break end
    local pos = 1
    for j = 1, m do
      for c = 1, nch do
        local v
        v, pos = string.unpack(fmtc, buf, pos)
        if bits == 8 and not isfloat then v = v - 128 end
        out[c][k + j] = scale and v * scale or v
      end
    end
    k = k + m
  end
  f:close()
  return { sr = sr, ch = out, bits = bits, float = isfloat }
end

-- Write channels (array of sample arrays, equal length) as 32-bit float (default) or 24-bit PCM (bits = 24).
function M.write(path, channels, sr, bits)
  bits = bits or 32
  local nch = #channels
  local n = #channels[1]
  local isfloat = bits == 32
  local bps = bits // 8
  local f, err = io.open(path, "wb")
  if not f then return nil, err end
  local data_len = n * nch * bps
  f:write("RIFF", string.pack("<I4", 36 + data_len), "WAVE")
  f:write("fmt ", string.pack("<I4I2I2I4I4I2I2", 16, isfloat and 3 or 1, nch, sr, sr * nch * bps, nch * bps, bits))
  f:write("data", string.pack("<I4", data_len))
  local parts = {}
  local CH = 16384
  for k0 = 1, n, CH do
    local k1 = math.min(n, k0 + CH - 1)
    local i = 0
    for k = k0, k1 do
      for c = 1, nch do
        local v = channels[c][k] or 0
        i = i + 1
        if isfloat then
          parts[i] = string.pack("<f", v)
        else
          local s = math.floor(v * 8388608 + 0.5)
          if s > 8388607 then s = 8388607 elseif s < -8388608 then s = -8388608 end
          parts[i] = string.pack("<i3", s)
        end
      end
    end
    f:write(table.concat(parts, "", 1, i))
  end
  f:close()
  return true
end

return M
