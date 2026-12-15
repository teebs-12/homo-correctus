-- Solo what the window is working on (for example the guide and its ticked tracks), and give every track its own solo
-- back afterwards. Written for Homo Correctus to be reused by other scripts (see ~/Claude/REAPER-script-patterns.md).
--
-- On: the tracks given are soloed in place (I_SOLO 2, REAPER's default solo; one soloed already stays as it is),
-- every other soloed track is unsoloed, and each changed track's earlier solo is remembered.
-- While on, tick() follows the set: when tracks join or leave it, the solo moves with them (a track that leaves is
-- unsoloed until the solo goes off). It acts only when the set changes, so it never fights a solo added by hand.
-- Off (also when the window closes): every changed track gets its earlier solo back, except a track changed in REAPER
-- since (it stays as the user set it). If all the tracks are unsoloed in REAPER (Unsolo all, or by hand), the solo is
-- over: it is forgotten and nothing is restored later behind the user's back.
-- No undo points: only track values are set. lit() reads REAPER, so the button always shows what is so.

local M = {}
M.SOLO = 2   -- soloed in place

local function guid(tr) return reaper.GetTrackGUID(tr) end
local function get(tr) return reaper.GetMediaTrackInfo_Value(tr, "I_SOLO") end
local function put(tr, v) reaper.SetMediaTrackInfo_Value(tr, "I_SOLO", v) end

local function track_by_guid(g)
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if guid(tr) == g then return tr end
  end
end

local function sig(tracks)
  local t = {}
  for _, tr in ipairs(tracks) do t[#t + 1] = guid(tr) end
  table.sort(t)
  return table.concat(t, ",")
end

function M.new() return { on = false, saved = {}, wrote = {}, sig = nil } end

-- Lit when every track given is soloed and no other track is.
function M.lit(tracks)
  if #tracks == 0 then return false end
  local mine = {}
  for _, tr in ipairs(tracks) do
    if get(tr) == 0 then return false end
    mine[guid(tr)] = true
  end
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if not mine[guid(tr)] and get(tr) ~= 0 then return false end
  end
  return true
end

-- Set tr to v, remembering its solo from before the first change.
local function set(s, tr, v)
  local g = guid(tr)
  if s.saved[g] == nil then s.saved[g] = get(tr) end
  put(tr, v)
  s.wrote[g] = v
end

-- Solo these tracks and nothing else.
local function apply(s, tracks)
  local mine = {}
  for _, tr in ipairs(tracks) do mine[guid(tr)] = true end
  reaper.PreventUIRefresh(1)
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if mine[guid(tr)] then
      if get(tr) == 0 then set(s, tr, M.SOLO) end
    elseif get(tr) ~= 0 then
      set(s, tr, 0)
    end
  end
  reaper.PreventUIRefresh(-1)
  reaper.TrackList_AdjustWindows(false)
  s.sig = sig(tracks)
end

function M.set_on(s, tracks)
  if #tracks == 0 then return end
  s.on = true
  apply(s, tracks)
end

function M.set_off(s)
  if not s.on then return end
  reaper.PreventUIRefresh(1)
  for g, v in pairs(s.wrote) do
    local tr = track_by_guid(g)
    if tr and get(tr) == v then put(tr, s.saved[g]) end
  end
  reaper.PreventUIRefresh(-1)
  reaper.TrackList_AdjustWindows(false)
  s.on, s.saved, s.wrote, s.sig = false, {}, {}, nil
end

-- Every frame while on: forget the solo if it was undone in REAPER; move it when the set of tracks changes.
function M.tick(s, tracks)
  if not s.on then return end
  local any = false
  for g, v in pairs(s.wrote) do
    if v ~= 0 then
      local tr = track_by_guid(g)
      if tr and get(tr) ~= 0 then any = true break end
    end
  end
  if not any then
    for _, tr in ipairs(tracks) do if get(tr) ~= 0 and s.sig ~= nil then any = true break end end
  end
  if not any then s.on, s.saved, s.wrote, s.sig = false, {}, {}, nil return end
  if #tracks > 0 and sig(tracks) ~= s.sig then apply(s, tracks) end
end

return M
