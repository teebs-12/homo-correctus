-- Homo Correctus: dynamic time warping between a guide and a dub. No REAPER calls (tested in tests/run.lua).
--
-- Finds the timing path that bends the dub onto the guide with the least total difference between their feature
-- frames. The path:
--   * starts and ends together (both takes are analysed over the same time range),
--   * stays within W frames of the guide (the "max shift" setting),
--   * moves through the dub at between half and double speed (steps of 1:1, 2:1 and 1:2), so it never stands
--     still, jumps or runs backwards. Each slanted step costs a little extra, so straight timing wins whenever the
--     audio does not clearly say otherwise (silence, sustained notes).

local M = {}

local INF = math.huge

-- Difference between guide frame i and dub frame j (0-based): average band difference plus onset difference.
local function make_dist(g, d, flux_w)
  local B = g.B
  local gx, dx, gf, df = g.x, d.x, g.flux, d.flux
  return function(i, j)
    local a, b = i * B, j * B
    local s = 0
    for k = 1, B do
      local v = gx[a + k] - dx[b + k]
      if v < 0 then v = -v end
      s = s + v
    end
    local f = gf[i + 1] - df[j + 1]
    if f < 0 then f = -f end
    return s / B + flux_w * f
  end
end
M.make_dist = make_dist

-- g, d: features (same frame count). W: max shift in frames.
-- opts.penalty: extra cost of a slanted step. opts.flux_weight: weight of onset differences.
-- Returns J: J[i + 1] = dub frame (fractional) that should play at guide frame i, for i = 0 .. n-1.
function M.align(g, d, W, opts)
  opts = opts or {}
  local pen = opts.penalty or 0.03
  local fw = opts.flux_weight or 0.5
  local n = math.min(g.n, d.n)
  assert(n >= 3, "too short to align")
  W = math.max(1, math.min(W, n - 1))
  local R = 2 * W + 1
  local dist = make_dist(g, d, fw)

  -- Rolling rows: D for rows i, i-1, i-2; local distance for rows i and i-1. Backpointers for every cell.
  local D0, D1, D2 = {}, {}, {}   -- row i, i-1, i-2
  local L0, L1 = {}, {}            -- local distance rows i, i-1
  local back = {}                  -- back[i*R + c] = 1 diag, 2 (2:1), 3 (1:2); 0 unreachable
  for c = 1, R do D0[c], D1[c], D2[c], L0[c], L1[c] = INF, INF, INF, INF, INF end

  for i = 0, n - 1 do
    D2, D1, D0 = D1, D0, D2
    L1, L0 = L0, L1
    local base = i * R
    -- Local distances for this row.
    for c = 1, R do
      local j = i + c - 1 - W
      if j >= 0 and j < n then L0[c] = dist(i, j) else L0[c] = INF end
    end
    for c = 1, R do
      local j = i + c - 1 - W
      local best, mv = INF, 0
      if j >= 0 and j < n then
        local l = L0[c]
        if i == 0 and j == 0 then
          best, mv = l, 1
        else
          -- 1:1 from (i-1, j-1): same column.
          if i >= 1 then
            local v = D1[c]
            if v < INF then
              v = v + l
              if v < best then best, mv = v, 1 end
            end
          end
          -- 2:1 from (i-2, j-1): column c+1 two rows up, passing (i-1, j) = row i-1, column c+1.
          if i >= 2 and c + 1 <= R then
            local v = D2[c + 1]
            if v < INF then
              v = v + L1[c + 1] + l + pen
              if v < best then best, mv = v, 2 end
            end
          end
          -- 1:2 from (i-1, j-2): column c-1 one row up, passing (i, j-1) = this row, column c-1.
          if i >= 1 and c - 1 >= 1 then
            local v = D1[c - 1]
            if v < INF then
              v = v + L0[c - 1] + l + pen
              if v < best then best, mv = v, 3 end
            end
          end
        end
      end
      D0[c] = best
      back[base + c] = mv
    end
  end

  -- Trace back from (n-1, n-1).
  local pi, pj = {}, {}
  local i, j = n - 1, n - 1
  local cnt = 0
  local total = D0[W + 1]
  if total == INF then error("no timing path found (try a larger max shift)") end
  while true do
    cnt = cnt + 1
    pi[cnt], pj[cnt] = i, j
    if i == 0 and j == 0 then break end
    local mv = back[i * R + (j - i + W) + 1]
    if mv == 1 then i, j = i - 1, j - 1
    elseif mv == 2 then i, j = i - 2, j - 1
    elseif mv == 3 then i, j = i - 1, j - 2
    else error("timing path broken at " .. i .. "," .. j) end
  end

  -- Path points in time order, then one dub position per guide frame (filling the frames 2:1 steps skip).
  local J = {}
  local prev_i, prev_j
  for k = cnt, 1, -1 do
    local ii, jj = pi[k], pj[k]
    if prev_i and ii - prev_i == 2 then J[prev_i + 2] = (prev_j + jj) / 2 end
    J[ii + 1] = jj
    prev_i, prev_j = ii, jj
  end
  return J, total / n
end

return M
