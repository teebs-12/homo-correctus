-- Homo Correctus: everything that talks to REAPER.
--   * pick the guide track and the dub items
--   * read audio through take accessors: the guide and dub at 22050 Hz mono (timing analysis), the dub at 8 kHz
--     mono (pitch) and at its own rate with all its channels (the audio that is rendered)
--   * render each dub with the engine (lib/render.lua) to a WAV file in the project's media folder and put it on
--     the dub's item as a new take, made active. The original take is never changed: A/B switches between the two
--     takes, Reset removes the rendered take.
-- Takes rendered by Homo Correctus carry P_EXT:HomoCorrectus = "render" and the GUID of the take they were made
-- from (P_EXT:HomoCorrectus_from), so they are found again after the window was closed or the project reopened.

local FE = require("features")
local DTW = require("dtw")
local TM = require("timemap")
local P = require("pitch")
local R = require("render")
local WAV = require("wav")

local S = {}

S.EXT = "HomoCorrectus"
S.HOP = FE.HOP
local MARK = "P_EXT:HomoCorrectus"
local FROM = "P_EXT:HomoCorrectus_from"
local PREV = "P_EXT:HomoCorrectus_kept"       -- on the rendered take while a spot-fix preview plays on it: the
                                              -- file it had before (put back by Cancel, or when the window opens)
local PVFILE = "P_EXT:HomoCorrectus_preview"  -- on the rendered take while a preview is pending: the preview file
                                              -- (so it is deleted even if the window closed while A/B was on "before")
local REPORT = "P_EXT:HomoCorrectus_report"   -- on the rendered take: the last result, so the window can show it
                                              -- again after it is reopened (see S.save_report / S.load_results)

S.defaults = {
  tightness = 70,    -- %: how much of each timing difference is corrected
  max_shift = 200,   -- ms: how far the dub may be from the guide
  smooth = 100,      -- ms: smoothing of the timing path
  tol_onset = 5,     -- ms: allowed timing error at word starts (after a gap or consonant)
  tol_legato = 15,   -- ms: allowed timing error at note changes inside a sung line
  rate_voiced = 6,   -- %: most a sung note may be sped up / slowed down (over ~100 ms)
  soften = 0,        -- dB: how much the high frequencies of "s" / "sh" / "t" hiss are turned down (0 = off)
  soften_db = 6,     -- dB: the level chosen for Soften "s" when it is switched on (3, 6, 9 or 12)
}

S.SOFTEN_LEVELS = { 3, 6, 9, 12 }

function S.load_settings()
  local t = {}
  for k, v in pairs(S.defaults) do
    local s = reaper.GetExtState(S.EXT, k)
    t[k] = tonumber(s) or v
  end
  t.only_ts = false
  -- Soften "s" is on / off at one of these levels (0.5.0-0.7.0 had a 0-12 dB slider: the nearest level)
  local function nearest(v)
    local best = S.SOFTEN_LEVELS[1]
    for _, l in ipairs(S.SOFTEN_LEVELS) do if math.abs(l - v) < math.abs(best - v) then best = l end end
    return best
  end
  t.soften_db = nearest(t.soften_db)
  if t.soften > 0 then
    t.soften = nearest(t.soften)
    t.soften_db = t.soften
  end
  return t
end

function S.save_settings(t)
  for k in pairs(S.defaults) do reaper.SetExtState(S.EXT, k, tostring(t[k]), true) end
end

-- ---------------------------------------------------------------------------------------------------------------
-- Tracks and items

local function valid_item(it) return it and reaper.ValidatePtr(it, "MediaItem*") end
local function valid_take(tk) return tk and reaper.ValidatePtr(tk, "MediaItem_Take*") end
local function track_number(tr) return math.floor(reaper.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER")) end

local function take_guid(tk)
  local _, g = reaper.GetSetMediaItemTakeInfo_String(tk, "GUID", "", false)
  return g
end
local function item_guid(it)
  local _, g = reaper.GetSetMediaItemInfo_String(it, "GUID", "", false)
  return g
end

-- The window makes one kind of render take: "std" (marked "render"). Takes marked "render_ends" / "render_cons"
-- came from v0.2-v0.3 (word ends / consonants takes, since removed): still recognised, so Reset clears them.
local KIND_MARK = { std = "render", ends = "render_ends", cons = "render_cons" }
local KIND_NAME = { std = "Homo Correctus", ends = "Homo Correctus, word ends", cons = "Homo Correctus, consonants" }
local KIND_FILE = { std = "", ends = " word ends", cons = " consonants", preview = " preview" }
S.KINDS = { "std" }

function S.render_kind(tk)
  local _, v = reaper.GetSetMediaItemTakeInfo_String(tk, MARK, "", false)
  for k, m in pairs(KIND_MARK) do if v == m then return k end end
end

function S.is_render(tk) return S.render_kind(tk) ~= nil end

-- The take a dub is rendered from: the active take, or if that is a Homo Correctus render, the take it was made from.
function S.original_take(item)
  local act = reaper.GetActiveTake(item)
  if not act then return nil end
  if not S.is_render(act) then return act end
  local _, from = reaper.GetSetMediaItemTakeInfo_String(act, FROM, "", false)
  for k = 0, reaper.CountTakes(item) - 1 do
    local tk = reaper.GetTake(item, k)
    if take_guid(tk) == from then return tk end
  end
  -- the original is gone: use the first take that is not a render
  for k = 0, reaper.CountTakes(item) - 1 do
    local tk = reaper.GetTake(item, k)
    if not S.is_render(tk) then return tk end
  end
end

-- The rendered take of this kind ("std" / "ends", or any kind when nil) on an item, if any.
function S.render_take(item, kind)
  for k = 0, reaper.CountTakes(item) - 1 do
    local tk = reaper.GetTake(item, k)
    local kd = S.render_kind(tk)
    if kd and (kind == nil or kd == kind) then return tk end
  end
end

function S.item_by_guid(guid)
  for i = 0, reaper.CountMediaItems(0) - 1 do
    local it = reaper.GetMediaItem(0, i)
    if item_guid(it) == guid then return it end
  end
end

function S.track_label(tr)
  if not tr or not reaper.ValidatePtr(tr, "MediaTrack*") then return "(track gone)" end
  local _, name = reaper.GetTrackName(tr)
  local n = track_number(tr)
  if name == "Track " .. n then return "Track " .. n end
  return string.format("Track %d \"%s\"", n, name)
end

function S.track_guid(tr) return reaper.GetTrackGUID(tr) end

function S.track_by_guid(guid)
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if reaper.GetTrackGUID(tr) == guid then return tr end
  end
end

-- Group aligned takes by their guide. entries: { { guide = guide GUID, track = dub track GUID, gn = guide track
-- number, tn = dub track number }, … } (one per aligned item). Returns the guides in track order, each with its
-- dub tracks in track order and how many items each has: { { guide, gn, tracks = { { track, tn, items }, … } }, … }.
function S.group_guides(entries)
  local by, out = {}, {}
  for _, e in ipairs(entries) do
    local g = by[e.guide]
    if not g then
      g = { guide = e.guide, gn = e.gn, tracks = {}, by = {} }
      by[e.guide] = g
      out[#out + 1] = g
    end
    local t = g.by[e.track]
    if not t then
      t = { track = e.track, tn = e.tn, items = 0 }
      g.by[e.track] = t
      g.tracks[#g.tracks + 1] = t
    end
    t.items = t.items + 1
  end
  for _, g in ipairs(out) do
    g.by = nil
    table.sort(g.tracks, function(a, b) return a.tn < b.tn end)
  end
  table.sort(out, function(a, b) return a.gn < b.gn end)
  return out
end

-- Every guide in the project with aligned takes (read from the Homo Correctus takes' reports), as S.group_guides.
-- Guides whose track is gone are left out.
function S.aligned_guides()
  local entries = {}
  for i = 0, reaper.CountMediaItems(0) - 1 do
    local it = reaper.GetMediaItem(0, i)
    local tk = S.render_take(it, "std")
    if tk then
      local _, txt = reaper.GetSetMediaItemTakeInfo_String(tk, REPORT, "", false)
      local g = txt:match("\nguide=([^\n]*)") or txt:match("^guide=([^\n]*)")
      local gtr = g and g ~= "" and S.track_by_guid(g)
      if gtr then
        local tr = reaper.GetMediaItem_Track(it)
        entries[#entries + 1] = { guide = g, track = reaper.GetTrackGUID(tr), gn = track_number(gtr),
          tn = track_number(tr) }
      end
    end
  end
  return S.group_guides(entries)
end

-- Every item in the project with a Homo Correctus take (for clean-ups that must reach tracks the window is not
-- showing).
function S.all_render_items()
  local out = {}
  for i = 0, reaper.CountMediaItems(0) - 1 do
    local it = reaper.GetMediaItem(0, i)
    if S.render_take(it, "std") then out[#out + 1] = it end
  end
  return out
end

-- Unmuted items with an audio take, in time order.
function S.audio_items(tr)
  local out = {}
  for j = 0, reaper.CountTrackMediaItems(tr) - 1 do
    local it = reaper.GetTrackMediaItem(tr, j)
    local tk = reaper.GetActiveTake(it)
    if reaper.GetMediaItemInfo_Value(it, "B_MUTE") == 0 and tk and not reaper.TakeIsMIDI(tk) then
      out[#out + 1] = it
    end
  end
  table.sort(out, function(a, b)
    return reaper.GetMediaItemInfo_Value(a, "D_POSITION") < reaper.GetMediaItemInfo_Value(b, "D_POSITION")
  end)
  return out
end

function S.track_below(tr)
  local n = track_number(tr)
  return reaper.GetTrack(0, n) or (n > 1 and reaper.GetTrack(0, n - 2)) or nil
end

function S.candidates(guide_tr)
  local out = {}
  local below = S.track_below(guide_tr)
  local function add(tr)
    out[#out + 1] = { tr = tr, guid = S.track_guid(tr), label = S.track_label(tr), audio = #S.audio_items(tr) > 0 }
  end
  if below then add(below) end
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if tr ~= guide_tr and tr ~= below then add(tr) end
  end
  return out
end

function S.guide_from_selection()
  local tr = reaper.GetSelectedTrack(0, 0)
  if tr then return tr end
  local best, bn
  for i = 0, reaper.CountSelectedMediaItems(0) - 1 do
    local t = reaper.GetMediaItem_Track(reaper.GetSelectedMediaItem(0, i))
    local n = track_number(t)
    if not bn or n < bn then best, bn = t, n end
  end
  return best
end

function S.item_span(it)
  local pos = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
  return pos, pos + reaper.GetMediaItemInfo_Value(it, "D_LENGTH")
end

function S.guide_span(guide_tr)
  local a, b
  for _, it in ipairs(S.audio_items(guide_tr)) do
    local p0, p1 = S.item_span(it)
    a = a and math.min(a, p0) or p0
    b = b and math.max(b, p1) or p1
  end
  return a, b
end

function S.time_selection()
  local ts0, ts1 = reaper.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
  if ts1 > ts0 then return ts0, ts1 end
end

-- ---------------------------------------------------------------------------------------------------------------
-- Audio

-- Samples of a take as it plays, at rate sr, from project time t0 to t1 (silence outside the item).
-- nch: 1 = mixed to mono, else the take's channels (one array each).
function S.read_take(item, take, t0, t1, sr, nch)
  local acc = reaper.CreateTakeAudioAccessor(take)
  local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
  local base = reaper.GetAudioAccessorStartTime(acc)
  local src = reaper.GetMediaItemTake_Source(take)
  local sch = math.max(1, reaper.GetMediaSourceNumChannels(src))
  local rch = (nch == 1) and math.min(2, sch) or sch
  local total = math.floor((t1 - t0) * sr + 0.5)
  local chunk = 65536
  local buf = reaper.new_array(chunk * rch)
  local out = {}
  local oc = (nch == 1) and 1 or rch
  for c = 1, oc do out[c] = {} end
  local done = 0
  while done < total do
    local n = math.min(chunk, total - done)
    local t = t0 + done / sr - item_pos + base
    buf.clear()
    reaper.GetAudioAccessorSamples(acc, sr, rch, t, n, buf)
    local v = buf.table(1, n * rch)
    if oc == 1 and rch == 1 then
      local o = out[1]
      for i = 1, n do o[done + i] = v[i] end
    elseif oc == 1 then
      local o = out[1]
      for i = 1, n do o[done + i] = (v[2 * i - 1] + v[2 * i]) * 0.5 end
    else
      for c = 1, rch do
        local o = out[c]
        for i = 1, n do o[done + i] = v[(i - 1) * rch + c] end
      end
    end
    done = done + n
  end
  reaper.DestroyAudioAccessor(acc)
  return (nch == 1) and out[1] or out
end

-- Mono guide track from t0 to t1 at sr: each of its items where it plays, silence in between.
function S.read_guide(guide_tr, t0, t1, sr)
  local total = math.floor((t1 - t0) * sr + 0.5)
  local out = {}
  for i = 1, total do out[i] = 0 end
  for _, it in ipairs(S.audio_items(guide_tr)) do
    local p0, p1 = S.item_span(it)
    local a, b = math.max(t0, p0), math.min(t1, p1)
    if b > a then
      local part = S.read_take(it, reaper.GetActiveTake(it), a, b, sr, 1)
      local off = math.floor((a - t0) * sr + 0.5)
      for i = 1, #part do
        local k = off + i
        if k <= total then out[k] = out[k] + part[i] end
      end
    end
  end
  return out
end

-- The take's own sample rate (rendering at it keeps untouched audio bit for bit). REAPER can report 0 for a file
-- it has not decoded yet, so a WAV's header is read directly; otherwise the project rate, or 48 kHz.
function S.source_rate(take)
  local src = reaper.GetMediaItemTake_Source(take)
  local par = reaper.GetMediaSourceParent(src)
  while par do src, par = par, reaper.GetMediaSourceParent(par) end
  local sr = math.floor((reaper.GetMediaSourceSampleRate(src) or 0) + 0.5)
  if sr >= 8000 then return sr end
  local path = reaper.GetMediaSourceFileName(src, "")
  if path and path:lower():match("%.wav$") then
    local w = WAV.read(path, 0, 0.001)
    if w and w.sr and w.sr >= 8000 then return w.sr end
  end
  if reaper.GetSetProjectInfo(0, "PROJECT_SRATE_USE", 0, false) > 0 then
    sr = math.floor(reaper.GetSetProjectInfo(0, "PROJECT_SRATE", 0, false) + 0.5)
    if sr >= 8000 then return sr end
  end
  return 48000
end

-- ---------------------------------------------------------------------------------------------------------------
-- Aligning

-- Everything that depends only on the audio, for one dub item. Rendering at any settings is then quick.
-- range (optional): { t0, t1 } to align instead of the time selection (when a remembered result is analysed again).
function S.analyse(guide_tr, item, set, range)
  local r = { item_guid = item_guid(item), label = S.track_label(reaper.GetMediaItem_Track(item)),
    guide_guid = reaper.GetTrackGUID(guide_tr) }
  local take = S.original_take(item)
  if not valid_take(take) or reaper.TakeIsMIDI(take) then
    r.status, r.message = "error", "no audio take"
    return r
  end
  r.orig_guid = take_guid(take)
  local name = reaper.GetTakeName(take)
  if name ~= "" then r.label = r.label .. ": " .. name end
  r.take_name = name

  local i0, i1 = S.item_span(item)
  local g0, g1 = S.guide_span(guide_tr)
  if not g0 then r.status, r.message = "error", "the guide has no audio" return r end
  local r0, r1 = math.max(g0, i0), math.min(g1, i1)
  local ts0, ts1 = S.time_selection()
  r.used_ts = false
  if range then
    r0, r1 = math.max(r0, range[1]), math.min(r1, range[2])
    r.used_ts = true
  elseif set.only_ts and ts0 then
    r0, r1 = math.max(r0, ts0), math.min(r1, ts1)
    r.used_ts = true
  end
  if r1 - r0 < 0.5 then
    r.status, r.skipped = "skipped", true
    r.message = "does not overlap the guide" .. (r.used_ts and " inside the time selection" or "")
    return r
  end
  r.r0, r.r1, r.i0, r.i1 = r0, r1, i0, i1

  -- Timing: guide and dub over the aligned range at 22050 Hz.
  local nframes = math.floor((r1 - r0) / FE.HOP) + 1
  local gs = S.read_guide(guide_tr, r0 - FE.LEAD, r1 + FE.LEAD, FE.SR)
  -- The dub at 22050 Hz over the whole item: the aligned range is cut from it, and the engine uses all of it.
  local dfull = S.read_take(item, take, i0 - FE.LEAD, i1 + FE.LEAD, FE.SR, 1)
  local cut = math.floor((r0 - i0) * FE.SR + 0.5)
  local ds = {}
  for k = 1, math.floor((r1 - r0 + 2 * FE.LEAD) * FE.SR + 0.5) do ds[k] = dfull[cut + k] or 0 end
  r.gf = FE.analyse(gs, FE.SR, nframes)
  r.df = FE.analyse(ds, FE.SR, nframes)
  r.gs, r.ds = gs, ds
  local W = math.max(2, math.floor(set.max_shift / 1000 / FE.HOP + 0.5))
  r.J = DTW.align(r.gf, r.df, W, {})
  local edge = 0
  for i = 1, #r.J do if math.abs(r.J[i] - (i - 1)) >= W - 1 then edge = edge + 1 end end
  r.hit_limit = edge > 0.02 * #r.J

  -- The engine's view of the whole item (source time 0 = item start).
  local nitem = math.floor((i1 - i0) / FE.HOP) + 1
  r.feat_item = FE.analyse(dfull, FE.SR, nitem)
  r.x8 = S.read_take(item, take, i0, i1, P.SR, 1)
  r.pitch = P.track(r.x8, P.SR)
  local sr = S.source_rate(take)
  r.sr = sr
  r.chans = S.read_take(item, take, i0, i1, sr, 0)
  r.mono = r.chans[1]
  if #r.chans > 1 then
    r.mono = {}
    local c = #r.chans
    for i = 1, #r.chans[1] do
      local s = 0
      for k = 1, c do s = s + r.chans[k][i] end
      r.mono[i] = s / c
    end
  end
  r.status = "analysed"
  return r
end

-- The time map over the whole item for the current settings: the aligned range from the DTW path, before and after
-- it the offset at its edge (or 0 when only the time selection is aligned, so the rest plays as it was).
-- Tightness at project time t: the main setting, or a spot fix's (r.spots: { {t0, t1, tight %} }), blended over
-- 100 ms either side of each spot.
local SPOT_RAMP = 0.1
function S.tightness_at(t, base, spots)
  local v, w = base, 0
  for _, sp in ipairs(spots or {}) do
    local x
    if t >= sp[1] and t <= sp[2] then x = 1
    elseif t < sp[1] then x = 1 - (sp[1] - t) / SPOT_RAMP
    else x = 1 - (t - sp[2]) / SPOT_RAMP end
    if x > w then w, v = x, sp[3] / 100 end
  end
  if w <= 0 then return base end
  return base + w * (v - base)
end

-- spots (optional): use these spot fixes instead of r.spots (a spot-fix preview).
-- The time map itself (TM.build) depends only on the analysis and these settings, so it is kept on r and built
-- again only when they change: a spot fix can then be previewed while its slider moves.
-- The spot fixes with one more (t0..t1 at pct %): spots it overlaps are replaced. A new sorted list.
function S.merge_spot(spots, t0, t1, pct)
  local keep = {}
  for _, sp in ipairs(spots or {}) do
    if sp[2] <= t0 or sp[1] >= t1 then keep[#keep + 1] = { sp[1], sp[2], sp[3] } end
  end
  keep[#keep + 1] = { t0, t1, pct }
  table.sort(keep, function(a, b) return a[1] < b[1] end)
  return keep
end

-- An item's spot fixes with the pending ones (not kept yet) that overlap it (i0..i1) merged in, in order: a pending
-- spot replaces the spots it overlaps. A new list.
function S.with_pending(spots, pending, i0, i1)
  local out = {}
  for _, sp in ipairs(spots or {}) do out[#out + 1] = { sp[1], sp[2], sp[3] } end
  for _, p in ipairs(pending or {}) do
    if p[2] > i0 and p[1] < i1 then out = S.merge_spot(out, p[1], p[2], p[3]) end
  end
  return out
end

-- What a spot-fix preview moves, for drawing it straight away: the timing change D (s) at each map frame from
-- the item start (the take then plays its original's sound from t + D(t)). Quick: no splices are planned.
function S.preview_curve(r, set, spots)
  local map = S.item_map(r, set, "std", spots)
  local m = S.measure(r, map, function(i) return map.D[i] end)
  return { t0 = r.i0, hop = map.hop, D = map.D, n = map.n, off = m.off }
end

-- Spot zones: the map frames (0-based, from the item start t0, hop seconds apart) around each spot fix, from
-- ZONE_BEFORE before it to ZONE_AFTER after it, with a strength 0.5 .. 1 (more the further the spot's tightness is
-- from the whole take's, base 0..1). There the render works harder to reach the map (see render.lua). nil when
-- there are no spots. Also returns core: the same for the frames inside the spots themselves.
S.ZONE_BEFORE, S.ZONE_AFTER, S.ZONE_TOL = 0.5, 0.15, 0.005
function S.spot_zones(spots, base, t0, n, hop)
  if not spots or #spots == 0 then return nil end
  local zone, core = {}, {}
  local function mark(tab, a, b, z)
    for f = math.max(0, math.ceil((a - t0) / hop - 1e-6)), math.min(n - 1, math.floor((b - t0) / hop + 1e-6)) do
      if not tab[f] or tab[f] < z then tab[f] = z end
    end
  end
  for _, sp in ipairs(spots) do
    local z = math.min(1, 0.5 + math.abs(sp[3] / 100 - base) / 0.6)
    mark(zone, sp[1] - S.ZONE_BEFORE, sp[2] + S.ZONE_AFTER, z)
    mark(core, sp[1], sp[2], z)
  end
  if next(zone) == nil then return nil end
  return zone, core
end

function S.item_map(r, set, kind, spots)
  spots = spots or r.spots
  local t = set.tightness / 100
  local bt = t > 0 and t or 1          -- the map is built at this tightness, then scaled where it differs
  local key = string.format("%.6f|%d|%.6f|%.6f", bt, math.floor(set.smooth / 20 + 0.5), set.tol_onset / 1000,
    set.tol_legato / 1000)
  local m
  if r.map_cache and r.map_cache.key == key then
    m = r.map_cache.m
  else
    m = TM.build(r.gf, r.df, r.J, {
      tightness = bt,
      smooth_frames = math.floor(set.smooth / 20 + 0.5),
      tol_onset = set.tol_onset / 1000,
      tol_legato = set.tol_legato / 1000,
      word_ends = false,
    }, r.gs, r.ds, FE.SR, FE.LEAD)
    r.map_cache = { key = key, m = m }
  end
  local n = math.floor((r.i1 - r.i0) / FE.HOP) + 1
  local D, T = {}, {}
  local lead = (r.r0 - r.i0) / FE.HOP
  for i = 0, n - 1 do
    local k = i - lead
    if k < 0 then
      D[i + 1], T[i + 1] = r.used_ts and 0 or m.D[1], TM.TOL_GAP
    elseif k > m.n - 1 then
      D[i + 1], T[i + 1] = r.used_ts and 0 or m.D[m.n], TM.TOL_GAP
    else
      local a = math.floor(k)
      local f = k - a
      local b = math.min(m.n - 1, a + 1)
      D[i + 1] = m.D[a + 1] + f * (m.D[b + 1] - m.D[a + 1])
      T[i + 1] = math.min(m.T[a + 1], m.T[b + 1])
    end
  end
  -- spot fixes (and tightness 0): scale the timing change frame by frame (a factor of exactly 1 elsewhere, so the
  -- render there is the same as without them)
  if t == 0 or (spots and #spots > 0) then
    for i = 0, n - 1 do
      local tf = S.tightness_at(r.i0 + i * FE.HOP, t, spots)
      if tf ~= bt then D[i + 1] = D[i + 1] * (tf / bt) end
    end
  end
  local lf = math.floor(lead + 0.5)
  local d_on = {}
  for _, o in ipairs(m.d_onsets) do d_on[#d_on + 1] = o + lf end
  local fast = {}
  for f in pairs(m.fast or {}) do fast[f + lf] = true end
  local zone, core = S.spot_zones(spots, t, r.i0, n, FE.HOP)
  if zone then
    -- inside the spot itself the render keeps closer to the map: tolerance down towards ZONE_TOL by strength (the
    -- lead-in keeps the map's own tolerance, so a splice in the gap before the word can make the change early)
    for i, z in pairs(core) do
      local tz = T[i + 1] - z * (T[i + 1] - S.ZONE_TOL)
      if tz < T[i + 1] then T[i + 1] = tz end
    end
  end
  return { n = n, hop = FE.HOP, D = D, T = T, g_onsets = m.g_onsets, d_onsets = d_on, range = m, fast = fast, bt = bt,
    zone = zone }
end

local function media_dir()
  local p = reaper.GetProjectPath("")
  if not p or p == "" then p = reaper.GetResourcePath() end
  return p
end

local function safe(s)
  s = (s or ""):gsub("%.%w+$", ""):gsub("[^%w%-_ ]", "_")
  if s == "" then s = "dub" end
  return s:sub(1, 60)
end

-- Soften "s" sounds: the dub's channels with the high frequencies (above ~5 kHz) turned down by up to db where it
-- hisses ("s", "sh", "f", "t" / "k" bursts: noise-like and audible). Only those places change; elsewhere the samples
-- are the dub's own. The high band is the dub minus a linear-phase low-pass of it, so with no reduction the two
-- add back up exactly.
-- How much each 10 ms feature frame of the dub hisses (0..1), spread 1 frame either side so Soften "s" starts a
-- little early: Soften turns the hiss down by this share of its level. A list over frames 1 .. feat.n.
function S.hiss_weight(fe)
  local hv = {}
  for f = 1, fe.n do
    local nz, e = fe.noise[f] or 0, fe.energy[f] or 0
    hv[f] = (e >= 0.3) and math.max(0, math.min(1, (nz - 0.4) / 0.3)) or 0
  end
  local w = {}
  for f = 1, fe.n do w[f] = math.max(hv[f], hv[f - 1] or 0, hv[f + 1] or 0) end
  return w
end

-- Where Soften "s" works, in project time: { { s, e }, … } (sorted, merged). fe: the dub's features (frame f covers
-- source time (f - 1) * fe.hop from the item start); offs_ms[i]: the render's timing change at output frame i
-- (map frames, hop s apart from t0 = the item start), so each place is drawn where the render plays it.
function S.soften_regions(fe, offs_ms, hop, t0)
  local w = S.hiss_weight(fe)
  local out = {}
  local open
  for i = 1, #offs_ms do
    local src_t = (i - 1) * hop + offs_ms[i] / 1000
    local f = math.floor(src_t / fe.hop + 0.5) + 1
    local on = (w[f] or 0) > 0
    local t = t0 + (i - 1) * hop
    if on then
      if open then open[2] = t + hop else open = { t, t + hop } out[#out + 1] = open end
    else
      open = nil
    end
  end
  return out
end

function S.soften(r, db)
  r.soft_cache = r.soft_cache or {}
  if r.soft_cache[db] then return r.soft_cache[db] end
  local fe, sr = r.feat_item, r.sr
  local hop = fe.hop
  local nfr = fe.n
  local hw = S.hiss_weight(fe)
  local gain = {}
  for f = 1, nfr do gain[f] = 10 ^ (-db * hw[f] / 20) end
  -- linear-phase low-pass at 5 kHz (Hamming-windowed sinc, ~41 taps at 48 kHz)
  local N = math.floor(41 * sr / 48000 / 2) * 2 + 1
  local M = (N - 1) // 2
  local fc = 5000 / sr
  local h = {}
  local sum = 0
  for k = 0, N - 1 do
    local x = k - M
    local v = (x == 0) and 2 * fc or math.sin(2 * math.pi * fc * x) / (math.pi * x)
    v = v * (0.54 - 0.46 * math.cos(2 * math.pi * k / (N - 1)))
    h[k] = v
    sum = sum + v
  end
  for k = 0, N - 1 do h[k] = h[k] / sum end
  local hs = hop * sr
  local out = {}
  for c, x in ipairs(r.chans) do
    local y = {}
    local nx = #x
    for i = 1, nx do y[i] = x[i] end
    for f = 1, nfr do
      if gain[f] < 1 or (gain[f - 1] or 1) < 1 or (gain[f + 1] or 1) < 1 then
        -- samples between this frame's centre and the next one's: gain interpolated between them
        local g0, g1 = gain[f], gain[f + 1] or 1
        local a = math.floor((f - 1) * hs) + 1
        local b = math.min(nx, math.floor(f * hs))
        if g0 < 1 or g1 < 1 then
          for i = a, b do
            local g = g0 + (g1 - g0) * (i - a) / math.max(1, b - a)
            if g < 1 then
              local lp = 0
              for k = 0, N - 1 do lp = lp + h[k] * (x[i + k - M] or 0) end
              y[i] = x[i] - (1 - g) * (x[i] - lp)
            end
          end
        end
      end
    end
    out[c] = y
  end
  r.soft_cache = { [db] = out }    -- keep only the latest (they are as big as the take)
  return out
end

-- The result the window shows, kept on the rendered take as text so it survives closing the window / the project.
local function enc_num_list(t, fmt)
  local o = {}
  for i, v in ipairs(t) do o[i] = string.format(fmt, v) end
  return table.concat(o, ",")
end
function S.save_report(tk, r, rep)
  local curve = {}
  local c = rep.curve
  local pts = math.min(#c, 480)
  for k = 0, pts - 1 do curve[#curve + 1] = c[math.floor(k * (#c - 1) / math.max(1, pts - 1)) + 1] end
  local off = {}
  for _, o in ipairs(rep.off or {}) do off[#off + 1] = string.format("%.3f:%.1f:%d", o.t, o.ms, o.word and 1 or 0) end
  local span = {}
  for _, o in ipairs(rep.off or {}) do span[#span + 1] = string.format("%.3f:%.3f", o.s or o.t, o.e or o.t + 0.3) end
  local spots = {}
  for _, sp in ipairs(r.spots or {}) do spots[#spots + 1] = string.format("%.3f:%.3f:%d", sp[1], sp[2], sp[3]) end
  local soft = {}
  for _, o in ipairs(rep.soft or {}) do soft[#soft + 1] = string.format("%.3f:%.3f", o[1], o[2]) end
  local lines = {
    "v=1", "label=" .. (r.label or ""):gsub("\n", " "), "guide=" .. (r.guide_guid or ""),
    "used_ts=" .. (r.used_ts and 1 or 0), string.format("r0=%.6f", r.r0), string.format("r1=%.6f", r.r1),
    string.format("was=%.2f", rep.was_ms), string.format("now=%.2f", rep.now_ms),
    "splices=" .. rep.splices, string.format("untouched=%.6f", rep.untouched),
    string.format("count=%d,%d,%d,%d", rep.count.voiced, rep.count.noise, rep.count.silence, rep.count.quiet),
    "hit_limit=" .. (r.hit_limit and 1 or 0),
    "curve=" .. enc_num_list(curve, "%.1f"), "off=" .. table.concat(off, ","), "off_span=" .. table.concat(span, ","),
    "spots=" .. table.concat(spots, ","), "soft_span=" .. table.concat(soft, ","),
    string.format("soften=%d", rep.soften or 0),
  }
  reaper.GetSetMediaItemTakeInfo_String(tk, REPORT, table.concat(lines, "\n"), true)
end

local function parse_triples(s, as_spot)
  local out = {}
  for a, b, c in (s or ""):gmatch("([%-%d%.]+):([%-%d%.]+):([%-%d%.]+)") do
    if as_spot then out[#out + 1] = { tonumber(a), tonumber(b), tonumber(c) }
    else out[#out + 1] = { t = tonumber(a), ms = tonumber(b), word = c == "1" } end
  end
  return out
end

-- Results for items that already have a Homo Correctus take with a saved report: shown straight away; the analysis
-- is done again only when something has to be rendered (r.stale).
function S.load_results(items)
  local out = {}
  for _, item in ipairs(items) do
    local tk = valid_item(item) and S.render_take(item, "std")
    if tk then
      local _, txt = reaper.GetSetMediaItemTakeInfo_String(tk, REPORT, "", false)
      if txt ~= "" then
        local kv = {}
        for line in txt:gmatch("[^\n]+") do
          local k, v = line:match("^([%w_]+)=(.*)$")
          if k then kv[k] = v end
        end
        local cnt = { 0, 0, 0, 0 }
        local i = 1
        for v in (kv.count or ""):gmatch("[%d]+") do cnt[i] = tonumber(v); i = i + 1 end
        local curve = {}
        for v in (kv.curve or ""):gmatch("[^,]+") do curve[#curve + 1] = tonumber(v) end
        local _, from = reaper.GetSetMediaItemTakeInfo_String(tk, FROM, "", false)
        local rep = { was_ms = tonumber(kv.was) or 0, now_ms = tonumber(kv.now) or 0,
          splices = tonumber(kv.splices) or 0, untouched = tonumber(kv.untouched) or 1,
          count = { voiced = cnt[1], noise = cnt[2], silence = cnt[3], quiet = cnt[4] },
          curve = curve, off = parse_triples(kv.off) }
        -- the stretch each place covers (reports from before 0.8.0 have none: 0.3 s from its start)
        local k = 0
        for a, b in (kv.off_span or ""):gmatch("([%-%d%.]+):([%-%d%.]+)") do
          k = k + 1
          if rep.off[k] then rep.off[k].s, rep.off[k].e = tonumber(a), tonumber(b) end
        end
        for _, o in ipairs(rep.off) do o.s, o.e = o.s or o.t, o.e or o.t + 0.3 end
        -- the take's Soften "s" level and where it works (reports from before 0.12.2 have no level: taken as off)
        rep.soften = tonumber(kv.soften) or 0
        rep.soft = {}
        for a, b in (kv.soft_span or ""):gmatch("([%-%d%.]+):([%-%d%.]+)") do rep.soft[#rep.soft + 1] = { tonumber(a), tonumber(b) } end
        out[#out + 1] = { status = "done", stale = true, item_guid = item_guid(item), label = kv.label or "",
          guide_guid = kv.guide, used_ts = kv.used_ts == "1", r0 = tonumber(kv.r0), r1 = tonumber(kv.r1),
          orig_guid = from, hit_limit = kv.hit_limit == "1", spots = parse_triples(kv.spots, true),
          kinds = { std = rep } }
      end
    end
  end
  return out
end

-- How far off the take is at the guide's word / note starts where the dub sings too (where it is silent there is
-- nothing to line up): on average before (was_ms) and after (now_ms), and the places still more than 20 ms off.
-- sec_at(i) = the offset in force at map frame i (s): the planned splices for a render, the map for a quick preview.
-- Each place: t (its worst start), ms (> 0: the dub's sound comes early), word, and the stretch s..e it covers
-- (from the start to the next guide start or to where the dub goes quiet, 0.1 to 0.6 s; places closer than 0.4 s
-- are merged).
local OFF_MS, OFF_MERGE, OFF_MIN, OFF_MAX = 20, 0.4, 0.1, 0.6
function S.measure(r, map, sec_at)
  local lead = math.floor((r.r0 - r.i0) / FE.HOP + 0.5)
  local was, now, nw = 0, 0, 0
  local off = {}
  local dE = r.df.energy
  local gon = map.range.g_onsets or {}
  local function stretch_end(o)
    local e = o + math.floor(OFF_MAX / FE.HOP + 0.5)
    for _, g in ipairs(gon) do
      if g > o then
        if g < e then e = g end
        break
      end
    end
    for k = o + 3, e - 1 do
      if dE[k + 1] and dE[k + 1] < 0.3 then e = k break end
    end
    return math.max(OFF_MIN, math.min(OFF_MAX, (e - o) * FE.HOP))
  end
  for _, an in ipairs(map.range.anchors) do
    local o = an.f
    local i = o + lead + 1
    local sings = false
    for k = o, math.min(#dE - 1, o + 8) do if dE[k + 1] >= 0.3 then sings = true break end end
    if map.D[i] and sings then
      local full = map.range.D[o + 1] / map.bt
      local err = (sec_at(i) - full) * 1000          -- > 0: the dub's sound now comes early
      was = was + math.abs(r.J[o + 1] - o) * FE.HOP * 1000
      now = now + math.abs(err)
      nw = nw + 1
      if math.abs(err) > OFF_MS then
        local t = r.r0 + o * FE.HOP
        local e = t + stretch_end(o)
        local last = off[#off]
        if last and t - last.t < OFF_MERGE then
          if math.abs(err) > math.abs(last.ms) then last.t, last.ms, last.word = t, err, an.word end
          if e > last.e then last.e = e end
        else
          off[#off + 1] = { t = t, ms = err, word = an.word, s = t, e = e }
        end
      end
    end
  end
  return { was_ms = nw > 0 and was / nw or 0, now_ms = nw > 0 and now / nw or 0, off = off }
end

-- How close the render gets to the map inside each spot fix: { { t0, t1, pct, avg_ms, worst_ms, move_ms }, … }.
-- D: the map's timing change (s) per frame from t0 (hop s apart); got: the render's (s). move_ms: the largest
-- timing change the map asks for there.
S.REACH_AVG_MS, S.REACH_WORST_MS = 8, 20   -- a spot that misses by more than this is reported as falling short
function S.spot_reach(spots, t0, hop, D, got)
  local out = {}
  for _, sp in ipairs(spots or {}) do
    local sum, worst, n, move = 0, 0, 0, 0
    for i = math.max(1, math.ceil((sp[1] - t0) / hop - 1e-6) + 1),
      math.min(#D, math.floor((sp[2] - t0) / hop + 1e-6) + 1) do
      local e = math.abs(got[i] - D[i]) * 1000
      sum, n = sum + e, n + 1
      if e > worst then worst = e end
      if math.abs(D[i]) * 1000 > move then move = math.abs(D[i]) * 1000 end
    end
    if n > 0 then out[#out + 1] = { sp[1], sp[2], sp[3], avg_ms = sum / n, worst_ms = worst, move_ms = move } end
  end
  return out
end
function S.falls_short(rc)
  return rc.avg_ms > S.REACH_AVG_MS or rc.worst_ms > S.REACH_WORST_MS
end

-- Plan and render one analysed dub at the current settings (spots: instead of r.spots, for a preview).
-- Returns the output channels, the report and the time map.
local function render_audio(r, set, kind, spots)
  local map = S.item_map(r, set, kind, spots)
  local out_len = #r.chans[1]
  local src = { sr = r.sr, mono = r.mono, x8 = r.x8, pitch = r.pitch, feat = r.feat_item, onsets = map.d_onsets }
  local c0, sp = R.plan(map, src, out_len, { rate_voiced = set.rate_voiced / 100, quiet = false })
  local chans = r.chans
  if (set.soften or 0) > 0 then chans = S.soften(r, set.soften) end
  local out = R.render(chans, c0, sp, out_len)

  -- Report
  local cnt, xf = { voiced = 0, noise = 0, silence = 0, quiet = 0 }, 0
  for _, s in ipairs(sp) do cnt[s.class] = cnt[s.class] + 1; xf = xf + s.L end
  local rep = { splices = #sp, count = cnt, untouched = 1 - xf / math.max(1, out_len) }
  local offs = R.offsets(map, r.sr, c0, sp)
  local m = S.measure(r, map, function(i) return offs[i] / r.sr end)
  rep.was_ms, rep.now_ms, rep.off = m.was_ms, m.now_ms, m.off
  rep.curve = {}
  local got = {}
  for i = 1, map.n do rep.curve[i] = offs[i] / r.sr * 1000; got[i] = offs[i] / r.sr end
  rep.reach = S.spot_reach(spots or r.spots, r.i0, map.hop, map.D, got)
  rep.soften = set.soften or 0      -- the Soften "s" level in this render (saved with the take: its own setting)
  if rep.soften > 0 then rep.soft = S.soften_regions(r.feat_item, rep.curve, map.hop, r.i0) end

  return out, rep, map
end

-- Write rendered audio to a new file in the project's media folder (a new name each time, so a take REAPER is
-- playing is never overwritten). Returns the path, or nil and a message.
local function write_file(r, kind, out)
  local dir = media_dir()
  local base = string.format("%s/%s HomoCorrectus%s %s", dir, safe(r.take_name),
    KIND_FILE[kind], os.date("%Y%m%d-%H%M%S"))
  local path = base .. ".wav"
  local k = 1
  while io.open(path, "rb") do
    local f = io.open(path, "rb")
    if f then f:close() end
    k = k + 1
    path = string.format("%s-%d.wav", base, k)
  end
  local ok, err = WAV.write(path, out, r.sr)
  if not ok then return nil, "could not write " .. path .. ": " .. tostring(err) end
  return path
end

-- A media source for a rendered file, with its waveform (peaks) built now: REAPER otherwise builds it only once it
-- is the active app again, so the take could show no waveform for a while.
local function source_with_peaks(path)
  local pcm = reaper.PCM_Source_CreateFromFile(path)
  if reaper.PCM_Source_BuildPeaks(pcm, 0) ~= 0 then
    local guard = 0
    while reaper.PCM_Source_BuildPeaks(pcm, 1) ~= 0 and guard < 1000000 do guard = guard + 1 end
    reaper.PCM_Source_BuildPeaks(pcm, 2)
  end
  return pcm
end

-- Render one analysed dub at the current settings: plan the splices, render, write the file and put it on the
-- item as the rendered take of that kind (made active). kind: "std" (default: the alignment as in v0.1, word
-- starts and the path only) or "ends" (word ends lined up too, with quiet-gap splices to give the time back).
-- The report for each kind goes in r.kinds[kind]. Returns true or false, message.
function S.render(r, set, kind)
  kind = kind or "std"
  local item = S.item_by_guid(r.item_guid)
  if not valid_item(item) then return false, "the item is gone" end
  local out, rep = render_audio(r, set, kind)
  local path, err = write_file(r, kind, out)
  if not path then return false, err end

  local orig
  for t = 0, reaper.CountTakes(item) - 1 do
    local tk = reaper.GetTake(item, t)
    if take_guid(tk) == r.orig_guid then orig = tk end
  end
  local tk = S.render_take(item, kind)
  if not tk then
    tk = reaper.AddTakeToMediaItem(item)
    reaper.GetSetMediaItemTakeInfo_String(tk, MARK, KIND_MARK[kind], true)
  end
  local pcm = source_with_peaks(path)
  reaper.SetMediaItemTake_Source(tk, pcm)
  reaper.SetMediaItemTakeInfo_Value(tk, "D_STARTOFFS", 0)
  reaper.SetMediaItemTakeInfo_Value(tk, "D_PLAYRATE", 1)
  reaper.SetMediaItemTakeInfo_Value(tk, "B_PPITCH", 0)
  if orig then
    reaper.SetMediaItemTakeInfo_Value(tk, "D_VOL", reaper.GetMediaItemTakeInfo_Value(orig, "D_VOL"))
    reaper.SetMediaItemTakeInfo_Value(tk, "D_PAN", reaper.GetMediaItemTakeInfo_Value(orig, "D_PAN"))
  end
  reaper.GetSetMediaItemTakeInfo_String(tk, FROM, r.orig_guid, true)
  reaper.GetSetMediaItemTakeInfo_String(tk, "P_NAME", (r.take_name ~= "" and r.take_name or "dub") ..
    " (" .. KIND_NAME[kind] .. ")", true)
  S.save_report(tk, r, rep)
  reaper.SetActiveTake(tk)
  reaper.UpdateItemInProject(item)
  rep.file = path
  r.stale = nil
  r.kinds = r.kinds or {}
  r.kinds[kind] = rep
  r.status = "done"
  return true
end

-- ---------------------------------------------------------------------------------------------------------------
-- Spot-fix preview: the item's Homo Correctus take plays a trial render (with the spot fixes given) until it is
-- kept (S.preview_keep) or dropped (S.preview_drop). Nothing here makes an undo point. The file the take had is noted
-- on the take (P_EXT:HomoCorrectus_kept), so it is put back even if the window closes unexpectedly
-- (S.drop_stale_previews). Preview files that are not kept are deleted: only files named "… HomoCorrectus preview …"
-- that Homo Correctus wrote itself.

local function is_preview_file(path)
  return type(path) == "string" and path:find(" HomoCorrectus preview ", 1, true) ~= nil
end

local function remove_preview_file(path)
  if not is_preview_file(path) then return end
  os.remove(path)
  -- its waveform file, next to it or in the peaks folder
  os.remove(path .. ".reapeaks")
  local dir, base = path:match("^(.*)/([^/]+)$")
  if dir then os.remove(dir .. "/peaks/" .. base .. ".reapeaks") end
end

local function source_file(tk)
  local src = reaper.GetMediaItemTake_Source(tk)
  return src and reaper.GetMediaSourceFileName(src) or ""
end

-- Render r with these spot fixes and play it on the item's Homo Correctus take. Returns true or false, message.
function S.preview(r, set, spots)
  local item = S.item_by_guid(r.item_guid)
  if not valid_item(item) then return false, "the item is gone" end
  local tk = S.render_take(item, "std")
  if not tk then return false, "no Homo Correctus take: Align first" end
  local out, rep, map = render_audio(r, set, "std", spots)
  local path, err = write_file(r, "preview", out)
  if not path then return false, err end
  local pv = r.preview
  if not pv then
    local old = reaper.GetMediaItemTake_Source(tk)
    pv = { kept_pcm = old, kept_file = source_file(tk), was_active = reaper.GetActiveTake(item) }
    reaper.GetSetMediaItemTakeInfo_String(tk, PREV, pv.kept_file, true)
  end
  local earlier = pv.path
  pv.pcm = source_with_peaks(path)
  reaper.SetMediaItemTake_Source(tk, pv.pcm)
  reaper.GetSetMediaItemTakeInfo_String(tk, PVFILE, path, true)
  reaper.SetActiveTake(tk)
  reaper.UpdateItemInProject(item)
  pv.path, pv.rep, pv.spots, pv.showing = path, rep, spots, "after"
  pv.target = { t0 = r.i0, hop = map.hop, D = map.D, n = map.n }   -- what the map asked for (drawn as an outline)
  r.preview = pv
  if earlier then remove_preview_file(earlier) end   -- the trial before this one: never kept
  return true
end

-- A/B while a preview is pending: which = "before" plays the take as it was kept, "after" the preview. Only the
-- take's file is switched (the same two REAPER sources each time, so it is instant and the waveform is ready);
-- nothing is rendered, kept or deleted, and there is no undo point. Returns true if the take now plays that one.
function S.preview_ab(r, which)
  local pv = r.preview
  if not pv then return false end
  local item = S.item_by_guid(r.item_guid)
  local tk = valid_item(item) and S.render_take(item, "std")
  if not tk then return false end
  local cur = source_file(tk)
  local want_file = which == "before" and pv.kept_file or pv.path
  if cur == want_file then pv.showing = which return true end
  local from_file = which == "before" and pv.path or pv.kept_file
  if cur ~= from_file then return false end   -- something else changed the take meanwhile: leave it alone
  local leaving = reaper.GetMediaItemTake_Source(tk)
  local pcm = which == "before" and pv.kept_pcm or pv.pcm
  if not (pcm and reaper.ValidatePtr(pcm, "PCM_source*")) then
    pcm = which == "before" and reaper.PCM_Source_CreateFromFile(pv.kept_file) or source_with_peaks(pv.path)
  end
  reaper.SetMediaItemTake_Source(tk, pcm)
  if which == "before" then pv.kept_pcm, pv.pcm = pcm, leaving else pv.pcm, pv.kept_pcm = pcm, leaving end
  pv.showing = which
  reaper.UpdateItemInProject(item)
  return true
end

-- Keep the preview: it becomes the Homo Correctus take (its file stays), with its spot fixes and report.
function S.preview_keep(r)
  local pv = r.preview
  if not pv then return false end
  if pv.showing == "before" then S.preview_ab(r, "after") end   -- A/B left on "before": keep what was previewed
  r.preview = nil
  local item = S.item_by_guid(r.item_guid)
  local tk = valid_item(item) and S.render_take(item, "std")
  if not tk or source_file(tk) ~= pv.path then return false end
  reaper.GetSetMediaItemTakeInfo_String(tk, PREV, "", true)
  reaper.GetSetMediaItemTakeInfo_String(tk, PVFILE, "", true)
  r.spots = pv.spots
  S.save_report(tk, r, pv.rep)
  pv.rep.file = pv.path
  r.kinds = r.kinds or {}
  r.kinds.std = pv.rep
  return true
end

-- Drop the preview: the Homo Correctus take gets its file back, the take that played before plays again, and the
-- preview file is deleted.
function S.preview_drop(r)
  local pv = r.preview
  if not pv then return end
  r.preview = nil
  local item = S.item_by_guid(r.item_guid)
  local tk = valid_item(item) and S.render_take(item, "std")
  if tk then
    if source_file(tk) == pv.path then   -- (not if something else, e.g. REAPER's undo, changed it meanwhile)
      local pcm = pv.kept_pcm
      if not (pcm and reaper.ValidatePtr(pcm, "PCM_source*")) then pcm = reaper.PCM_Source_CreateFromFile(pv.kept_file) end
      reaper.SetMediaItemTake_Source(tk, pcm)
    end
    reaper.GetSetMediaItemTakeInfo_String(tk, PREV, "", true)
    reaper.GetSetMediaItemTakeInfo_String(tk, PVFILE, "", true)
    if pv.was_active and valid_take(pv.was_active) then reaper.SetActiveTake(pv.was_active) end
    reaper.UpdateItemInProject(item)
  end
  remove_preview_file(pv.path)
end

-- Does the item's Homo Correctus take carry a preview's marks? (Only a preview the window is playing should: after
-- the window closed, or after REAPER's undo went back to a state saved during a preview, they are left over.)
function S.has_preview_marks(item)
  local tk = valid_item(item) and S.render_take(item, "std")
  if not tk then return false end
  local _, kept = reaper.GetSetMediaItemTakeInfo_String(tk, PREV, "", false)
  local _, pvf = reaper.GetSetMediaItemTakeInfo_String(tk, PVFILE, "", false)
  return kept ~= "" or pvf ~= ""
end

-- A fingerprint of what the items' Homo Correctus takes hold (their files and reports): it changes when REAPER's
-- undo / redo puts back an earlier render, so the window knows to read them again.
function S.takes_sig(items)
  local parts = {}
  for _, item in ipairs(items) do
    local tk = valid_item(item) and S.render_take(item, "std")
    if tk then
      local _, rep = reaper.GetSetMediaItemTakeInfo_String(tk, REPORT, "", false)
      parts[#parts + 1] = source_file(tk) .. "\n" .. rep
    end
  end
  return table.concat(parts, "\n--\n")
end

-- A preview left behind (the window or REAPER was closed during one): put the take's own file back.
function S.drop_stale_previews(items)
  local n = 0
  for _, item in ipairs(items) do
    local tk = valid_item(item) and S.render_take(item, "std")
    if tk then
      local _, kept = reaper.GetSetMediaItemTakeInfo_String(tk, PREV, "", false)
      local _, pvf = reaper.GetSetMediaItemTakeInfo_String(tk, PVFILE, "", false)
      if pvf ~= "" then
        -- left on "before" by A/B: the take already plays its own file; only the preview file is left over
        if kept ~= "" and source_file(tk) == kept and is_preview_file(pvf) then remove_preview_file(pvf); n = n + 1 end
        reaper.GetSetMediaItemTakeInfo_String(tk, PVFILE, "", true)
      end
      if kept ~= "" then
        local cur = source_file(tk)
        if is_preview_file(cur) and kept ~= cur then
          reaper.SetMediaItemTake_Source(tk, reaper.PCM_Source_CreateFromFile(kept))
          remove_preview_file(cur)
          n = n + 1
        end
        reaper.GetSetMediaItemTakeInfo_String(tk, PREV, "", true)
        reaper.UpdateItemInProject(item)
      end
    end
  end
  return n
end

-- Which kinds of render take this item has now ({ std = true, ends = true }).
function S.kinds_on(item)
  local out = {}
  if not valid_item(item) then return out end
  for k = 0, reaper.CountTakes(item) - 1 do
    local kd = S.render_kind(reaper.GetTake(item, k))
    if kd then out[kd] = true end
  end
  return out
end

-- Make an item play its original take ("orig") or one of its rendered takes ("std" / "ends" / "cons"), without
-- needing an analysis (works on items aligned before the window was opened). Returns true if it switched.
function S.hear_item(item, which)
  if not valid_item(item) then return false end
  local tk
  if which == "orig" then tk = S.original_take(item) else tk = S.render_take(item, which) end
  if not tk then return false end
  reaper.SetActiveTake(tk)
  reaper.UpdateItemInProject(item)
  return true
end

-- What an item plays now: "orig" or the kind of its active rendered take.
function S.playing(item)
  if not valid_item(item) then return nil end
  local act = reaper.GetActiveTake(item)
  if not act then return nil end
  return S.render_kind(act) or "orig"
end

-- A/B: make the original ("orig") or a rendered take ("std" / "ends" / "cons") active.
function S.hear(r, which)
  local item = S.item_by_guid(r.item_guid)
  if not valid_item(item) then return end
  local tk
  if which == "orig" then
    for t = 0, reaper.CountTakes(item) - 1 do
      local x = reaper.GetTake(item, t)
      if take_guid(x) == r.orig_guid then tk = x end
    end
  else
    tk = S.render_take(item, KIND_MARK[which] and which or "std")
  end
  if tk then
    reaper.SetActiveTake(tk)
    reaper.UpdateItemInProject(item)
  end
end

function S.has_render(item) return valid_item(item) and S.render_take(item) ~= nil end

-- Remove the rendered takes from these items (their original takes become active). Returns how many.
-- The rendered files stay on disk (REAPER's undo may still want them).
function S.reset(items)
  local sel = {}
  for i = 0, reaper.CountSelectedMediaItems(0) - 1 do sel[#sel + 1] = reaper.GetSelectedMediaItem(0, i) end
  local n = 0
  for _, item in ipairs(items) do
    if valid_item(item) then
      local tk = S.render_take(item)
      while tk do
        local orig = S.original_take(item)
        reaper.SelectAllMediaItems(0, false)
        reaper.SetMediaItemSelected(item, true)
        reaper.SetActiveTake(tk)
        reaper.Main_OnCommand(40129, 0)   -- Take: Delete active take from items
        if orig and valid_take(orig) then reaper.SetActiveTake(orig) end
        n = n + 1
        local nxt = S.render_take(item)
        if nxt == tk then break end
        tk = nxt
      end
      reaper.UpdateItemInProject(item)
    end
  end
  reaper.SelectAllMediaItems(0, false)
  for _, it in ipairs(sel) do if valid_item(it) then reaper.SetMediaItemSelected(it, true) end end
  return n
end

return S
