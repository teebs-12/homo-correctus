-- @description Homo Correctus: free vocal alignment for REAPER: line up doubles and backing vocals to a guide, keeping them human
-- @version 0.15.1
-- @author teebs-12
-- @link https://github.com/teebs-12/homo-correctus
-- @changelog
--   First public release. Free and open source (MIT licence).
--   - Lines up doubles, backing vocals and harmonies to a guide vocal, gently by default.
--   - No stretch markers: the singer's own audio is kept, and timing moves only at tiny joins.
--   - Spot fixes with preview, A/B, Apply and Cancel; Soften "s"; Solo.
--   - Several tracks per project, with a list to come back to earlier guides; follows REAPER's undo.
-- @about
--   Homo (Latin): human. Homo- (Greek): same.
--   Free vocal alignment for REAPER, an alternative to paid tools such as VocAlign and Revoice Pro. It lines up
--   double-tracked vocals, backing vocals and harmonies to a lead or guide vocal, gently by default, so the takes
--   still sound like real performances.
--   It is the more musical successor to Alignus Sapiens and does not use REAPER's stretch markers or any stretch
--   algorithm: the singer's own audio is kept untouched, and timing is moved only at tiny joins (a single vibration
--   of the voice at a time in sung notes, inside "s", "sh" and "f" sounds, or in the gaps between words). The
--   result is a new take on the same item; the original take is never changed.
--   Select the guide vocal track and run Homo Correctus. The track under it is ticked; tick any others, click Align
--   and listen. Spot fixes pull a selected phrase tighter (preview, A/B, Apply or Cancel), and Soften "s" turns
--   down harsh "s" sounds that stack up when vocals are doubled.
--   Requires REAPER 6.20+ and ReaImGui 0.10+ (ReaPack: ReaTeam Extensions).
--   VocAlign and Revoice Pro are trademarks of Synchro Arts; Homo Correctus is not affiliated with them.
-- @provides
--   [nomain] lib/*.lua

local SCRIPT_NAME = "Homo Correctus"

local function fail(msg) reaper.ShowMessageBox(msg, SCRIPT_NAME, 0) end

if not reaper.ImGui_GetBuiltinPath then
  fail(SCRIPT_NAME .. " needs the ReaImGui extension.\n\n" ..
    "Install it: Extensions → ReaPack → Browse packages → search “ReaImGui” → right-click → Install → Apply,\n" ..
    "then restart REAPER.")
  return
end
local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "lib/?.lua;" .. reaper.ImGui_GetBuiltinPath() .. "/?.lua;" .. package.path
local ok, ImGui = pcall(function() return require("imgui")("0.10") end)
if not ok then
  fail(SCRIPT_NAME .. " needs ReaImGui 0.10 or newer (update it with Extensions → ReaPack → Synchronize packages).\n\n" ..
    tostring(ImGui))
  return
end

-- Re-running the action closes the window; the action shows as on while the window is open (REAPER 7.03+).
if reaper.set_action_options then reaper.set_action_options(1 | 4) end
local on_exit = {}
reaper.atexit(function()
  for _, f in ipairs(on_exit) do pcall(f) end
  if reaper.set_action_options then reaper.set_action_options(8) end
end)

local S = require("session")
local WV = require("waveview")
local Hk = require("hostkeys")
local Solo = require("solo")

local OK_COL, WARN_COL, ERR_COL, DIM_COL = 0x7FD17FFF, 0xE8B04BFF, 0xE06C6CFF, 0x9A9A9AFF
local GUIDE_WAVE, DUB_WAVE, PREVIEW_WAVE, SPOT_COL = 0x6FA8DCFF, 0x7FD17FFF, 0xE8B04BFF, 0xB48CF0FF
local SOFT_BTN = 0x8E2A78FF    -- Soften "s" lit: the same magenta family as the "s" places it lights on the waveform
local SOFT_COL = 0xF03CC8FF    -- the "s" places on the waveform (waveview COL.soft) and the Soften level in the bar
local ALIGN_BTN, ALIGN_HOV = 0x4CD45CFF, 0x6FE27DFF   -- Align lit: bright green while aligned and playing
local SOLO_BTN = 0xC8A020FF    -- Solo lit: REAPER's solo yellow (as in Throw Editor)
local SHORT_COL = 0xF2A65AFF   -- a spot fix whose render falls short of its target

-- One window at a time: a newer Homo Correctus window takes over and this one closes.
local INSTANCE = string.format("%.6f", reaper.time_precise())
reaper.SetExtState(S.EXT, "instance", INSTANCE, false)

local ctx = ImGui.CreateContext(SCRIPT_NAME)
local set = S.load_settings()
-- Soften "s" belongs to each take (its report). Before a take is aligned it starts off every time; switching it on
-- then is for the next Align in this window only (not saved: no hidden state that outlives an undo or a reset).
set.soften = 0
local st = {
  guide_tr = nil,
  targets = {},
  cands = {},
  results = {},
  status = "",
  status_col = DIM_COL,
  pending = nil,     -- "align" or "render": work to do after the next frame has shown the busy message
  wait = 0,
  hearing = "std",   -- the take each aligned item plays: "orig" or "std" (Homo Correctus)
  spot_tight = 100,  -- %: tightness for the next spot fix
  undo_names = {},   -- undo points this window made
  view = WV.new(),   -- the waveform view
  solo = Solo.new(), -- Solo: the earlier solos to give back (lib/solo.lua)
  quick = {},        -- item GUID -> { take = original take, curve = … }: spot-fix picture while its slider moves
  pend = nil,        -- changes heard as a preview but not kept yet (until Apply / Cancel):
                     -- { spots = { {t0, t1, pct}, … } (spot fixes anywhere in the take), soften = nil | dB }
  spot_key = nil,    -- the time selection the spot slider was set up for
}

local function set_status(s, col) st.status, st.status_col = s, col or DIM_COL end
local function tpos(t) return reaper.format_timestr_pos(t, "", -1) end
local function valid_tr(tr) return tr and reaper.ValidatePtr(tr, "MediaTrack*") end

local function refresh_candidates()
  st.cands = valid_tr(st.guide_tr) and S.candidates(st.guide_tr) or {}
end

local function target_tracks()
  local out = {}
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if st.targets[S.track_guid(tr)] and tr ~= st.guide_tr then out[#out + 1] = tr end
  end
  return out
end

-- The tracks Solo plays: the guide and the ticked tracks.
local function solo_tracks()
  local out = {}
  if valid_tr(st.guide_tr) then out[1] = st.guide_tr end
  for _, tr in ipairs(target_tracks()) do out[#out + 1] = tr end
  return out
end

-- Solo (after Loop in the waveform's transport row): lit while the guide and the ticked tracks are soloed and nothing
-- else is (read from REAPER). Off gives every track its own solo back (lib/solo.lua).
local function solo_button(ctx_, ImGui_, toggle)
  local trs = solo_tracks()
  local lit = Solo.lit(trs)
  ImGui_.BeginDisabled(ctx_, #trs == 0)
  if toggle(ctx_, ImGui_, "Solo", lit, SOLO_BTN, 60) then
    if lit and st.solo.on then Solo.set_off(st.solo)
    elseif lit then                                       -- soloed by hand in REAPER: just unsolo them
      for _, tr in ipairs(trs) do reaper.SetMediaTrackInfo_Value(tr, "I_SOLO", 0) end
    else Solo.set_on(st.solo, trs) end
  end
  ImGui_.EndDisabled(ctx_)
  if ImGui_.IsItemHovered(ctx_, ImGui_.HoveredFlags_AllowWhenDisabled) then
    ImGui_.SetTooltip(ctx_, (lit and "Solo is ON (lit): you hear the guide and the ticked tracks on their own." or
      "Hear the guide and the ticked tracks on their own (soloed in place; other solos switched off).") ..
      "\nIt follows when you tick tracks or change guide. Click again, or close the window, and every track gets\n" ..
      "its own solo back (a track you changed in REAPER meanwhile stays as you set it). No undo step.")
  end
end

local function dub_items()
  local out = {}
  for _, tr in ipairs(target_tracks()) do
    for _, it in ipairs(S.audio_items(tr)) do out[#out + 1] = it end
  end
  return out
end

local function ready_status()
  local trs = target_tracks()
  if not valid_tr(st.guide_tr) then
    set_status("Select the guide track in REAPER, then click \"Use selected track\".", WARN_COL)
  elseif #S.audio_items(st.guide_tr) == 0 then
    set_status("The guide track has no audio items.", WARN_COL)
  elseif #trs == 0 then
    set_status("Tick the tracks to line up in the dropdown.", WARN_COL)
  else
    local n = #dub_items()
    set_status(string.format("Click Align to line up %d item%s on %d track%s.", n, n == 1 and "" or "s", #trs,
      #trs == 1 and "" or "s"))
  end
end

-- Make tr the guide (default: the track selected in REAPER). The track under it is ticked, and so is every track
-- aligned to it before (from the takes' reports), with their results: work on several guides is kept on the takes,
-- so you can move on and come back. Not while a preview is waiting (it would be left playing on the old tracks).
local function pick_guide(tr)
  st.guide_tr = tr or S.guide_from_selection()
  st.targets = {}
  st.pend, st.quick, st.spot_key = nil, {}, nil
  -- previews left behind when the window was last closed, on any track: put those takes back as they were
  S.drop_stale_previews(S.all_render_items())
  if valid_tr(st.guide_tr) then
    local below = S.track_below(st.guide_tr)
    if below and #S.audio_items(below) > 0 then st.targets[S.track_guid(below)] = true end
    local gg = S.track_guid(st.guide_tr)
    for _, g in ipairs(S.aligned_guides()) do
      if g.guide == gg then
        for _, t in ipairs(g.tracks) do st.targets[t.track] = true end
      end
    end
  end
  refresh_candidates()
  ready_status()
  -- results of earlier runs, kept on the Homo Correctus takes
  st.results = S.load_results(dub_items())
  st.takes_sig = nil
end

local function remember_undo(name)
  if reaper.Undo_CanUndo2(0) == name then st.undo_names[#st.undo_names + 1] = name end
  st.takes_sig = S.takes_sig(dub_items())   -- this window changed the takes: not a change from outside
end

-- Drop the preview and everything pending: each Homo Correctus take gets its file back (nothing kept).
local function drop_previews()
  st.quick = {}
  st.pend = nil
  local any = false
  for _, r in ipairs(st.results) do if r.preview then any = true end end
  if not any then return end
  reaper.PreventUIRefresh(1)
  for _, r in ipairs(st.results) do S.preview_drop(r) end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
end

-- Results remembered from before the window was opened have no analysis yet: analyse them now.
local function reanalyse_stale()
  for i, r in ipairs(st.results) do
    if r.stale then
      local guide = S.track_by_guid(r.guide_guid or "") or st.guide_tr
      local item = S.item_by_guid(r.item_guid)
      if valid_tr(guide) and item then
        local nr = S.analyse(guide, item, set, r.used_ts and { r.r0, r.r1 } or nil)
        if nr.status == "analysed" then
          nr.spots = r.spots
          nr.kinds = r.kinds
          nr.status = "done"
          st.results[i] = nr
        else
          r.status, r.message, r.stale = "error", nr.message, nil
        end
      else
        r.status, r.message, r.stale = "error", "the guide track or the item is gone: Align again", nil
      end
    end
  end
end

local function any_stale()
  for _, r in ipairs(st.results) do if r.stale then return true end end
  return false
end

-- The results whose item overlaps t0..t1 and can be previewed.
local function results_in(t0, t1)
  local out = {}
  for _, r in ipairs(st.results) do
    local item = S.item_by_guid(r.item_guid)
    if item and r.status == "done" and not r.stale and r.gf then
      local i0, i1 = S.item_span(item)
      if i1 > t0 and i0 < t1 then out[#out + 1] = r end
    end
  end
  return out
end

local function pend_spots() return st.pend and st.pend.spots or {} end
local function has_pend() return st.pend ~= nil and (#st.pend.spots > 0 or st.pend.soften ~= nil) end

-- This result's spot fixes with the pending ones (and a trial spot { t0, t1, pct } while the slider moves).
local function spots_with_pending(r, trial)
  local item = S.item_by_guid(r.item_guid)
  local i0, i1 = S.item_span(item)
  local pend = {}
  for _, p in ipairs(pend_spots()) do pend[#pend + 1] = p end
  if trial then pend[#pend + 1] = trial end
  return S.with_pending(r.spots, pend, i0, i1)
end

-- The settings a preview renders with: the current ones, with a pending Soften "s" level.
-- Soften "s" belongs to each take: the level its render has (saved in its report, so it follows REAPER's undo).
local function kept_soften(r) return r.kinds and r.kinds.std and r.kinds.std.soften or 0 end

-- The level the takes have now (the highest, if they differ), or for no aligned take yet the one the next Align uses.
local function takes_soften()
  if #st.results == 0 then return set.soften or 0 end
  local db = 0
  for _, r in ipairs(st.results) do db = math.max(db, kept_soften(r)) end
  return db
end

-- The settings to render r with: the window's settings, with r's own Soften level, or the pending one.
local function set_for(r)
  local t = {}
  for k, v in pairs(set) do t[k] = v end
  if st.pend and st.pend.soften ~= nil then t.soften = st.pend.soften
  elseif r then t.soften = kept_soften(r) end
  return t
end
local function trial_set() return set_for(nil) end

-- The spot-fix picture while the slider moves: each take's original moved by the time map (no render), with all
-- the pending spot fixes and the trial one.
local function quick_preview(t0, t1, pct)
  st.quick = {}
  for _, r in ipairs(results_in(t0, t1)) do
    local item = S.item_by_guid(r.item_guid)
    local curve = S.preview_curve(r, trial_set(), spots_with_pending(r, { t0, t1, pct }))
    -- red places while the slider moves: outside the selection nothing changes, so the exact ones of what plays
    -- now; inside it the quick estimate from the time map (the exact ones come with the preview)
    local now = (r.preview and r.preview.rep.off) or (r.kinds and r.kinds.std and r.kinds.std.off) or {}
    local off = {}
    for _, o in ipairs(now) do if (o.e or o.t) < t0 or (o.s or o.t) > t1 then off[#off + 1] = o end end
    for _, o in ipairs(curve.off) do if o.t >= t0 and o.t <= t1 then off[#off + 1] = o end end
    curve.off = off
    st.quick[r.item_guid] = { take = S.original_take(item), curve = curve, trial = { t0, t1, pct } }
  end
end

-- Every result that can be previewed (aligned and analysed).
local function results_all()
  local out = {}
  for _, r in ipairs(st.results) do
    if r.status == "done" and not r.stale and r.gf and S.item_by_guid(r.item_guid) then out[#out + 1] = r end
  end
  return out
end

local function soften_name(db) return db > 0 and string.format("Soften \"s\" -%d dB", db) or "Soften \"s\" off" end

-- What is pending, in words: "3 spot fixes, Soften "s" -6 dB".
local function pend_name()
  local parts = {}
  local n = #pend_spots()
  if n > 0 then parts[#parts + 1] = string.format("%d spot fix%s", n, n == 1 and "" or "es") end
  if st.pend and st.pend.soften ~= nil then parts[#parts + 1] = soften_name(st.pend.soften) end
  return table.concat(parts, ", ")
end

-- Does a pending change touch this result's item?
local function touched(r)
  if st.pend and st.pend.soften ~= nil then return true end
  local item = S.item_by_guid(r.item_guid)
  if not item then return false end
  local i0, i1 = S.item_span(item)
  for _, p in ipairs(pend_spots()) do if p[2] > i0 and p[1] < i1 then return true end end
  return false
end

-- Render the preview of everything pending and play it (on the Homo Correctus takes; nothing is kept until
-- Apply). Items no pending change touches play their kept take.
local function run_preview()
  if not has_pend() then
    drop_previews()
    set_status("Nothing waiting: the takes are as kept.", DIM_COL)
    return
  end
  local t_start = reaper.time_precise()
  local n, err = 0, nil
  reaper.PreventUIRefresh(1)
  local good, perr = pcall(function()
    if any_stale() then reanalyse_stale() end
    for _, r in ipairs(results_all()) do
      if touched(r) then
        local ok, msg = S.preview(r, set_for(r), spots_with_pending(r))
        if ok then n = n + 1 else err = msg end
      elseif r.preview then
        S.preview_drop(r)
      end
    end
  end)
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  st.quick = {}
  if not good then err = tostring(perr) end
  if n > 0 then
    st.hearing = "std"
    set_status(string.format("Preview ready (%.1f s): %s. Play the take to hear it; Apply keeps it all, Cancel " ..
      "drops it all.", reaper.time_precise() - t_start, pend_name()), OK_COL)
  else
    set_status("Could not preview: " .. (err or "no aligned take there"), ERR_COL)
  end
end

-- Keep everything pending: one undo point.
local function apply_preview()
  if not has_pend() then return end
  local what = pend_name()
  local name = "Homo Correctus: keep " .. what
  reaper.Undo_BeginBlock2(0)
  local n = 0
  for _, r in ipairs(st.results) do if r.preview and S.preview_keep(r) then n = n + 1 end end
  reaper.Undo_EndBlock2(0, name, -1)
  remember_undo(name)
  st.pend, st.quick = nil, {}
  set_status(n > 0 and ("Kept: " .. what .. ".") or "Nothing to keep: the preview was gone.",
    n > 0 and OK_COL or WARN_COL)
end

local function run_align(extra)
  local guide = st.guide_tr
  if not valid_tr(guide) then
    set_status("The guide track is gone. Select it again.", ERR_COL)
    return
  end
  drop_previews()
  local dubs = dub_items()
  local name = string.format("Homo Correctus: align %d take%s", #dubs, #dubs == 1 and "" or "s")
  local old_spots, old_soften = {}, {}
  for _, o in ipairs(st.results) do old_spots[o.item_guid], old_soften[o.item_guid] = o.spots, kept_soften(o) end
  local t0 = reaper.time_precise()
  local results, skipped = {}, 0
  reaper.Undo_BeginBlock2(0)
  reaper.PreventUIRefresh(1)
  local good, err = pcall(function()
    for _, dub in ipairs(dubs) do
      if reaper.ValidatePtr(dub, "MediaItem*") then
        local had = S.kinds_on(dub)
        local r = S.analyse(guide, dub, set)
        r.spots = old_spots[r.item_guid]
        if r.status == "analysed" then
          -- a take aligned before keeps its own Soften level; a new one gets the level chosen for the next Align
          local ts = set_for(nil)
          ts.soften = old_soften[r.item_guid] or set.soften or 0
          local done, msg = S.render(r, ts, "std")
          if done then S.hear(r, extra or "std") end
          if not done then r.status, r.message = "error", msg end
        end
        if r.skipped then skipped = skipped + 1 else results[#results + 1] = r end
      end
    end
  end)
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock2(0, name, -1)
  remember_undo(name)
  for _, r in ipairs(results) do
    local placed = false
    for i, old in ipairs(st.results) do
      if old.item_guid == r.item_guid then st.results[i], placed = r, true end
    end
    if not placed then st.results[#st.results + 1] = r end
  end
  st.hearing = extra or "std"
  if not good then
    set_status("Error: " .. tostring(err), ERR_COL)
    reaper.ShowConsoleMsg("Homo Correctus error: " .. tostring(err) .. "\n")
    return
  end
  local bad = 0
  for _, r in ipairs(results) do if r.status ~= "done" then bad = bad + 1 end end
  local note = skipped > 0 and string.format(" (%d item%s outside the guide left alone)", skipped,
    skipped == 1 and "" or "s") or ""
  if bad > 0 then
    set_status("Finished, but not every take could be aligned: see below." .. note, WARN_COL)
  elseif #results == 0 then
    set_status("Nothing to align" .. note .. ".", WARN_COL)
  else
    set_status(string.format("Done in %.1f s. Press play and listen.", reaper.time_precise() - t0) .. note, OK_COL)
  end
end

-- Render the aligned takes again at the current settings (after a slider is let go): every kind of take each
-- item has. only = "ends" / "cons": make (or remake) just that take, and listen to it.
local function run_render(what, only)
  local name = "Homo Correctus: " .. what
  local t0 = reaper.time_precise()
  reaper.Undo_BeginBlock2(0)
  reaper.PreventUIRefresh(1)
  drop_previews()
  local good, err = pcall(function()
    -- results remembered from before the window was opened: analyse again first
    reanalyse_stale()
    for _, r in ipairs(st.results) do
      if r.status == "done" or r.status == "analysed" then
        local have = S.kinds_on(S.item_by_guid(r.item_guid))
        for _, kind in ipairs(S.KINDS) do
          if (only and kind == only) or (not only and (have[kind] or kind == "std")) then
            local done, msg = S.render(r, set_for(r), kind)
            if not done then r.status, r.message = "error", msg break end
          end
        end
      end
    end
    if only then st.hearing = only end
    if st.hearing == "orig" then st.hearing = "std" end
    for _, r in ipairs(st.results) do if r.status == "done" then S.hear(r, st.hearing) end end
  end)
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock2(0, name, -1)
  remember_undo(name)
  if good then
    set_status(string.format("Rendered again in %.1f s.",
      reaper.time_precise() - t0), OK_COL)
  else
    set_status("Error: " .. tostring(err), ERR_COL)
    reaper.ShowConsoleMsg("Homo Correctus error: " .. tostring(err) .. "\n")
  end
end

local function queue(kind, what, extra)
  st.pending, st.pending_what, st.wait = kind, what, 2
  st.pending_extra = extra
  set_status(({ align = "Analysing and rendering… (long takes take a few seconds)",
    analyse = "Analysing (once, a few seconds)…", preview = "Rendering the preview…" })[kind] or "Rendering…",
    WARN_COL)
end

local function known_items()
  local out, seen = {}, {}
  local function add(it)
    if it and reaper.ValidatePtr(it, "MediaItem*") and not seen[it] then
      seen[it] = true
      out[#out + 1] = it
    end
  end
  for _, d in ipairs(dub_items()) do add(d) end
  for _, r in ipairs(st.results) do add(S.item_by_guid(r.item_guid)) end
  return out
end

local function can_reset()
  for _, it in ipairs(known_items()) do if S.has_render(it) then return true end end
  return false
end

local function reset_to_original()
  drop_previews()
  local name = "Homo Correctus: reset to original"
  reaper.Undo_BeginBlock2(0)
  reaper.PreventUIRefresh(1)
  local n = S.reset(known_items())
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock2(0, name, -1)
  remember_undo(name)
  st.results, st.hearing = {}, "std"
  set_status(string.format("Reset: removed %d Homo Correctus take%s; the original takes play again.", n,
    n == 1 and "" or "s"), OK_COL)
end

local function set_hearing(which)
  reaper.PreventUIRefresh(1)
  for _, it in ipairs(known_items()) do S.hear_item(it, which) end
  reaper.PreventUIRefresh(-1)
  st.hearing = which
  reaper.UpdateArrange()
end

local function undo()
  local top = reaper.Undo_CanUndo2(0)
  local last = st.undo_names[#st.undo_names]
  if last and top == last then
    drop_previews()
    reaper.Undo_DoUndo2(0)
    table.remove(st.undo_names)
    st.results, st.hearing = S.load_results(dub_items()), "std"
    st.takes_sig = S.takes_sig(dub_items())
    set_status("Undone: " .. last:gsub("^Homo Correctus: ", "") .. ". (Align again to adjust.)", OK_COL)
  else
    set_status("Nothing to undo here: other changes came after Homo Correctus (use REAPER's undo).", WARN_COL)
  end
end

-- ---------------------------------------------------------------------------------------------------------------
-- Drawing

-- Space and Return (with modifiers) while this window has the keyboard: what REAPER has on them (hostkeys.lua;
-- by default Space = Transport: Play/stop, Return = Transport: Play/pause). REAPER does not get keys typed into a
-- ReaImGui window, so they are run from here. Shortcut() does not fire while a value is being typed in.
local IS_MAC = WV.IS_MAC
local function host_keys()
  local map = Hk.map(IS_MAC)
  if not map then
    if ImGui.Shortcut(ctx, ImGui.Key_Space) then
      if reaper.GetPlayState() & 7 ~= 0 then reaper.OnStopButton() else reaper.OnPlayButton() end
    end
    return
  end
  for _, k in ipairs(map) do
    local c = Hk.chord(ImGui, k.key, k.mods)
    if c and ImGui.Shortcut(ctx, c) then
      reaper.Main_OnCommand(k.cmd, 0)
      return
    end
  end
end

-- Cmd+Z / Shift+Cmd+Z (Ctrl+Z / Ctrl+Shift+Z or Ctrl+Y on Windows and Linux) while this window has the keyboard:
-- REAPER's own Undo / Redo (REAPER does not get keys typed into a ReaImGui window; as Throw Editor's undo_keys).
-- Shortcut() does not fire while a value is being typed in. Not while a render runs, the mouse drags in the
-- waveform or a slider is held. A preview makes no undo point, so while one waits the key cancels it first (an undo
-- in REAPER then would undo something older, such as the last Apply); the next press undoes in REAPER.
local function undo_keys()
  if st.pending or st.view.drag or ImGui.IsAnyItemActive(ctx) then return end
  local undo = ImGui.Shortcut(ctx, ImGui.Mod_Ctrl | ImGui.Key_Z)
  local redo = ImGui.Shortcut(ctx, ImGui.Mod_Ctrl | ImGui.Mod_Shift | ImGui.Key_Z)
    or ImGui.Shortcut(ctx, ImGui.Mod_Ctrl | ImGui.Key_Y)
  if not (undo or redo) then return end
  local waiting = has_pend() or next(st.quick) ~= nil
  for _, r in ipairs(st.results) do if r.preview then waiting = true end end
  if waiting then
    local what = has_pend() and pend_name() or "the preview"
    drop_previews()
    set_status("Cancelled: " .. what .. ". The take is as it was. " ..
      (undo and "Undo again to undo in REAPER." or "Redo again to redo in REAPER."), DIM_COL)
    return
  end
  local name
  if undo then
    name = reaper.Undo_CanUndo2(0)
    if not name then set_status("Nothing to undo.", DIM_COL) return end
    reaper.Undo_DoUndo2(0)
    if name == st.undo_names[#st.undo_names] then table.remove(st.undo_names) end
  else
    name = reaper.Undo_CanRedo2(0)
    if not name then set_status("Nothing to redo.", DIM_COL) return end
    reaper.Undo_DoRedo2(0)
    if name:find("^Homo Correctus: ") then st.undo_names[#st.undo_names + 1] = name end
  end
  reaper.UpdateArrange()
  -- read the takes again now (the half-second watcher would too, and repairs any take left on a preview file)
  local items = dub_items()
  st.results, st.hearing = S.load_results(items), "std"
  st.quick, st.spot_key = {}, nil
  st.takes_sig = S.takes_sig(items)
  set_status((undo and "Undo: " or "Redo: ") .. name .. ".", OK_COL)
end

-- The Homo Correctus action's own shortcut pressed while this window has the keyboard: close the window, as the same
-- key does anywhere else in REAPER (as Throw Editor's own_key). Read again every 2 s, so a shortcut set in REAPER's
-- action list while the window is open works at once.
local OWN_CMD = select(4, reaper.get_action_context())
local function own_key()
  local now = reaper.time_precise()
  if not st.own_keys or now - (st.own_keys_t or 0) > 2 then
    st.own_keys, st.own_keys_t = Hk.own(OWN_CMD, IS_MAC), now
  end
  for _, k in ipairs(st.own_keys) do
    local c = Hk.chord(ImGui, k.key, k.mods)
    if c and ImGui.Shortcut(ctx, c) then return true end
  end
  return false
end

local function tip(text, flags)
  if ImGui.IsItemHovered(ctx, flags) then ImGui.SetTooltip(ctx, text) end
end

-- Put REAPER's time selection and loop on t0..t1, the cursor at its start, and show it in the view.
local function select_range(t0, t1)
  reaper.GetSet_LoopTimeRange(true, false, t0, t1, false)
  reaper.GetSet_LoopTimeRange(true, true, t0, t1, false)
  reaper.SetEditCurPos(t0, false, false)
  WV.show(st.view, t0, t1)
end

local function any_kind(kind)
  for _, r in ipairs(st.results) do if r.kinds and r.kinds[kind] then return true end end
  return false
end

local function result_row(i, r)
  ImGui.PushID(ctx, i)
  if r.status == "done" then
    ImGui.Text(ctx, r.label)
    if r.hit_limit then
      ImGui.TextColored(ctx, WARN_COL, "  Some parts hit the max shift: they may be further off than it allows. " ..
        "Raise Max shift in Settings and Align again.")
    end
    if r.used_ts then
      ImGui.TextColored(ctx, DIM_COL, string.format("  Only the time selection: %s to %s", tpos(r.r0), tpos(r.r1)))
    end
    -- spot fixes on this take: kept ones (violet) and pending ones (amber, not kept yet). Click = select and loop
    -- it, × = remove it
    local item = S.item_by_guid(r.item_guid)
    local i0, i1 = 0, 0
    if item then i0, i1 = S.item_span(item) end
    local chips = {}
    for k, sp in ipairs(r.spots or {}) do chips[#chips + 1] = { sp = sp, k = k } end
    for k, p in ipairs(pend_spots()) do
      if p[2] > i0 and p[1] < i1 then chips[#chips + 1] = { sp = p, k = k, pending = true } end
    end
    table.sort(chips, function(a, b) return a.sp[1] < b.sp[1] end)
    for n, c in ipairs(chips) do
      local sp = c.sp
      if n == 1 then
        ImGui.AlignTextToFramePadding(ctx)
        ImGui.TextColored(ctx, DIM_COL, "  Spot fixes:")
      end
      ImGui.SameLine(ctx)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, c.pending and PREVIEW_WAVE or SPOT_COL)
      if ImGui.SmallButton(ctx, string.format("%s–%s · %d %%%s##sp%d", tpos(sp[1]), tpos(sp[2]), sp[3],
          c.pending and " (preview)" or "", n)) then
        select_range(sp[1], sp[2])
      end
      ImGui.PopStyleColor(ctx)
      tip(c.pending and "Not kept yet: heard in the preview. Click to select and loop it (and change it with the " ..
        "spot slider); Apply keeps it." or "A kept spot fix. Click to select and loop it.")
      ImGui.SameLine(ctx, 0, 1)
      if c.pending then
        if ImGui.SmallButton(ctx, "×##spx" .. n) then
          table.remove(st.pend.spots, c.k)
          queue("preview")
          break
        end
        tip("Take this one out of the preview.")
      else
        ImGui.BeginDisabled(ctx, has_pend())
        if ImGui.SmallButton(ctx, "×##spx" .. n) then
          table.remove(r.spots, c.k)
          queue("render", "remove spot fix")
          ImGui.EndDisabled(ctx)
          break
        end
        ImGui.EndDisabled(ctx)
        if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_AllowWhenDisabled) then
          ImGui.SetTooltip(ctx, has_pend() and "Apply or Cancel the preview first." or
            "Remove this spot fix: that part goes back to the whole take tightness (rendered again).")
        end
      end
    end
  else
    ImGui.Text(ctx, r.label)
    ImGui.TextColored(ctx, ERR_COL, "  Not changed: " .. (r.message or r.status))
  end
  ImGui.PopID(ctx)
end

-- The spot-fix row under the view: a Tightness for the time selection, seen while the slider moves and heard
-- after it is let go. Each spot fixed is added to the preview, which stays (whatever is selected or looped
-- meanwhile) until Apply keeps every pending change or Cancel drops them.
-- How close the rendered preview came to the target in the spot t0..t1 (S.spot_reach entry), or nil.
local function preview_reach(t0, t1)
  for _, r in ipairs(st.results) do
    local pv = r.preview
    for _, rc in ipairs(pv and pv.rep and pv.rep.reach or {}) do
      if math.abs(rc[1] - t0) < 1e-3 and math.abs(rc[2] - t1) < 1e-3 then return rc end
    end
  end
  return nil
end

-- A button that is lit while on.
local function toggle_button(label, on, col)
  if on then
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, col)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, col)
  end
  local clicked = ImGui.Button(ctx, label)
  if on then ImGui.PopStyleColor(ctx, 2) end
  return clicked
end

-- A/B: which side the pending preview plays now ("before" = the take as kept, "after" = with the pending
-- changes), or nil when no preview is rendered. Read from the takes' previews, so the buttons always show the truth.
local function ab_state()
  local any
  for _, r in ipairs(st.results) do
    if r.preview and r.preview.path then
      if r.preview.showing == "before" then return "before" end
      any = true
    end
  end
  return any and "after" or nil
end

local function set_ab(which)
  reaper.PreventUIRefresh(1)
  local n = 0
  for _, r in ipairs(st.results) do if r.preview and S.preview_ab(r, which) then n = n + 1 end end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  if n == 0 then
    set_status("A/B: the take was changed elsewhere, so it was left alone.", WARN_COL)
  elseif which == "before" then
    set_status("A/B: hearing A, the take as it was kept (without " .. pend_name() .. ").", DIM_COL)
  else
    set_status("A/B: hearing B, with " .. pend_name() .. " (not kept yet).", OK_COL)
  end
end

-- A lit pair: A = before the pending changes, B = with them. The lit one is what plays.
local AB_A_COL, AB_B_COL = 0x3E6B3EFF, 0x8A6A20FF
local function ab_buttons()
  local ab = ab_state()
  if not ab then return end
  if toggle_button("A: before", ab == "before", AB_A_COL) and ab ~= "before" then set_ab("before") end
  tip("A/B: hear the take as it was before the changes waiting in the preview (lit = playing).\n" ..
    "Switches straight away, also while the loop plays. Nothing is rendered or kept.")
  ImGui.SameLine(ctx, 0, 2)
  if toggle_button("B: with fix", ab == "after", AB_B_COL) and ab ~= "after" then set_ab("after") end
  tip("A/B: hear the take with the changes waiting in the preview (lit = playing; the amber parts).\n" ..
    "Apply keeps them, Cancel drops them, whichever side is playing.")
end

local function spot_row()
  if #st.results == 0 then return end
  local ts0, ts1 = S.time_selection()
  local key = ts0 and string.format("%.6f-%.6f", ts0, ts1) or nil
  local function same(sp) return math.abs(sp[1] - ts0) < 1e-3 and math.abs(sp[2] - ts1) < 1e-3 end
  if key ~= st.spot_key then
    -- a new selection (nothing is dropped): the slider starts at this spot's value, pending or kept
    st.quick = {}
    st.spot_key = key
    st.spot_tight = math.floor(set.tightness + 0.5)
    st.spot_state = nil
    if ts0 then
      for _, r in ipairs(st.results) do
        for _, sp in ipairs(r.spots or {}) do if same(sp) then st.spot_tight, st.spot_state = sp[3], "kept" end end
      end
      for _, sp in ipairs(pend_spots()) do if same(sp) then st.spot_tight, st.spot_state = sp[3], "pending" end end
    end
  end
  ImGui.AlignTextToFramePadding(ctx)
  if not ts0 then
    ImGui.TextColored(ctx, DIM_COL, "Spot fix: drag over a spot in the view (or double-click a red place) to fix it.")
    return
  end
  ImGui.Text(ctx, string.format("Spot fix %s to %s:", tpos(ts0), tpos(ts1)))
  ImGui.SameLine(ctx)
  ImGui.SetNextItemWidth(ctx, 260)
  local chp, vp = ImGui.SliderInt(ctx, "##spot", st.spot_tight, 0, 100, "%d %%")
  if ImGui.IsItemActivated(ctx) and any_stale() and st.pending == nil then queue("analyse") end
  if chp then
    st.spot_tight = vp
    if not any_stale() and st.pending == nil then quick_preview(ts0, ts1, vp) end
  end
  tip("How much of the timing difference is corrected in the time selection (100 % = lined up fully there; " ..
    "the rest of the take keeps the whole take tightness).\n" ..
    "While you drag: the amber part shows where the slider asks the take's sound to go (the target).\n" ..
    "When you let go: it is rendered and added to the preview, which plays (press play; Loop repeats the\n" ..
    "selection). The view then shows the real render, with a thin white outline of the target over it, so you\n" ..
    "can see where the render could not go all the way (it says so below the slider too).\n" ..
    "The preview stays while you select and loop other parts: fix as many places as you like,\n" ..
    "then Apply keeps them all, Cancel drops them all. Ctrl+click to type a value.\n" ..
    "It applies to every ticked track in the selected time; untick a track under Line up to leave it out.")
  if ImGui.IsItemDeactivatedAfterEdit(ctx) then
    st.pend = st.pend or { spots = {} }
    st.pend.spots = S.merge_spot(st.pend.spots, ts0, ts1, st.spot_tight)
    st.spot_state = "pending"
    queue("preview")
  end
  if ab_state() then
    ImGui.SameLine(ctx, 0, 14)
    ab_buttons()
  end
  if st.spot_state then
    ImGui.SameLine(ctx)
    ImGui.TextColored(ctx, st.spot_state == "pending" and PREVIEW_WAVE or SPOT_COL,
      st.spot_state == "pending" and "in the preview (not kept yet)" or "spot-fixed")
  end
  -- how close the rendered preview got to the target here
  if st.spot_state == "pending" and st.pending == nil and not next(st.quick) then
    local rc = preview_reach(ts0, ts1)
    if rc then
      if S.falls_short(rc) then
        ImGui.TextColored(ctx, SHORT_COL, string.format(
          "Here the render gets within about %d ms of the target on average (%d ms at most): the singing leaves " ..
          "few clean places to splice\n(strong attacks, one long sung line). The white outline shows the target. " ..
          "A selection that starts in the gap before the phrase gives it more room.",
          math.floor(rc.avg_ms + 0.5), math.floor(rc.worst_ms + 0.5)))
      else
        ImGui.TextColored(ctx, DIM_COL, string.format("Reached: the render is within about %d ms of the target here.",
          math.max(1, math.floor(rc.avg_ms + 0.5))))
      end
    end
  end
end

-- One Apply / Cancel bar for everything pending (spot fixes anywhere in the take, Soften "s").
local function preview_bar()
  if not has_pend() then return end
  ImGui.AlignTextToFramePadding(ctx)
  -- what is waiting, in its colours: spot fixes amber, the Soften level magenta
  local function parts(lead, lead_col, tail)
    ImGui.TextColored(ctx, lead_col, lead)
    local n = #pend_spots()
    if n > 0 then
      ImGui.SameLine(ctx, 0, 6)
      ImGui.TextColored(ctx, PREVIEW_WAVE, string.format("%d spot fix%s", n, n == 1 and "" or "es"))
    end
    if st.pend and st.pend.soften ~= nil then
      ImGui.SameLine(ctx, 0, 6)
      ImGui.TextColored(ctx, SOFT_COL, soften_name(st.pend.soften))
    end
    ImGui.SameLine(ctx, 0, 6)
    ImGui.TextColored(ctx, lead_col, tail)
  end
  if st.pending == "preview" then
    parts("Rendering the preview:", WARN_COL, "… (a few seconds; the last one plays meanwhile)")
  elseif ab_state() == "before" then
    parts("A/B on A: hearing the take as kept. Waiting in the preview:", DIM_COL, "")
  else
    parts("Preview playing:", PREVIEW_WAVE, "Not kept yet.")
  end
  if ab_state() and not S.time_selection() then   -- (with a time selection they sit by the spot slider)
    ImGui.SameLine(ctx)
    ab_buttons()
  end
  ImGui.SameLine(ctx)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, 0x8A6A20FF)
  if ImGui.Button(ctx, "Apply") then apply_preview() end
  ImGui.PopStyleColor(ctx)
  tip("Keep everything in the preview: it becomes the Homo Correctus take (one undo step).")
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Cancel") then
    local what = pend_name()
    drop_previews()
    set_status("Cancelled: " .. what .. ". The take is as it was.", DIM_COL)
  end
  tip("Drop everything in the preview: the Homo Correctus take goes back to how it was.")
end

-- Soften "s": on / off at a level from the list, heard as a preview before it is kept.
local function soften_row()
  local base = takes_soften()                  -- what the takes have now
  local on_db = (st.pend and st.pend.soften ~= nil) and st.pend.soften or base
  local on = on_db > 0
  local can_preview = #st.results > 0
  local function choose(db)
    if can_preview then
      st.pend = st.pend or { spots = {} }
      if db == base then st.pend.soften = nil else st.pend.soften = db end
      queue("preview")
    else
      set.soften = db                          -- for the next Align in this window (not saved)
      set_status(soften_name(db) .. ": used by the next Align.", DIM_COL)
    end
  end
  ImGui.AlignTextToFramePadding(ctx)
  if toggle_button("Soften \"s\"", on, SOFT_BTN) then choose(on and 0 or set.soften_db) end
  tip((on and "ON (lit)" or "Off") .. ": turns down the hiss of \"s\", \"sh\", \"t\" and hard \"c\" above ~5 kHz, " ..
    "only where it hisses, so the lead's consonants cover the double's. Nothing is moved.\n" ..
    "A light touch; a dedicated de-esser is the full tool.\n" ..
    "Click to hear it as a preview first; Apply keeps it, Cancel goes back (A/B compares).\n" ..
    "The places it turns down are lit magenta on the waveform.")
  ImGui.SameLine(ctx)
  ImGui.SetNextItemWidth(ctx, 90)
  if ImGui.BeginCombo(ctx, "##soften_db", string.format("-%d dB", on and on_db or set.soften_db)) then
    for _, db in ipairs(S.SOFTEN_LEVELS) do
      if ImGui.Selectable(ctx, string.format("-%d dB", db), db == (on and on_db or set.soften_db)) then
        set.soften_db = db
        S.save_settings(set)
        if on and db ~= on_db then choose(db) end
      end
    end
    ImGui.EndCombo(ctx)
  end
  tip("How much the hiss is turned down. While Soften \"s\" is on, picking a level plays it as a preview.")
end

-- The waveform view: the guide on top, each ticked track below (the take it plays now, or a spot-fix preview).
local function draw_view()
  local trs = target_tracks()
  if not valid_tr(st.guide_tr) or #trs == 0 then return end
  local lanes = { { items = S.audio_items(st.guide_tr), label = "Guide: " .. S.track_label(st.guide_tr),
    col = GUIDE_WAVE } }
  local previewing = {}
  local before = {}   -- A/B on A: the take plays as kept, so nothing on it is drawn as pending
  for _, r in ipairs(st.results) do
    if r.preview then
      previewing[r.item_guid] = true
      if r.preview.showing == "before" then before[r.item_guid] = true end
    end
  end
  local function guid(item)
    local _, g = reaper.GetSetMediaItemInfo_String(item, "GUID", "", false)
    return g
  end
  local function tag(item)
    local g = guid(item)
    if st.quick[g] then return "Spot fix: not rendered yet (let go of the slider to hear it)" end
    local k = S.playing(item)
    if k == "std" and before[g] then return "A/B on A: the take as kept (B plays the preview)" end
    if k == "std" and previewing[g] then return "Preview: not kept yet (Apply or Cancel)" end
    return k == "orig" and "Original" or (k and "Homo Correctus") or nil
  end
  local by_guid = {}
  for _, r in ipairs(st.results) do by_guid[r.item_guid] = r end
  for _, tr in ipairs(trs) do
    local items = S.audio_items(tr)
    local ln = { items = items, label = S.track_label(tr), col = DUB_WAVE, tag = tag, previews = {}, marks = {},
      pending = {}, kept = {} }
    for _, it in ipairs(items) do
      local g = guid(it)
      local i0, i1 = S.item_span(it)
      if st.quick[g] then ln.previews[it] = st.quick[g] end
      -- a rendered preview with spot fixes: the target as an outline over the real render
      local rp = by_guid[g] and by_guid[g].preview
      if not st.quick[g] and rp and rp.target and S.playing(it) == "std" then
        ln.targets = ln.targets or {}
        ln.targets[it] = { take = S.original_take(it), curve = rp.target }
        -- the outline shows in the pending spots on both A and B (on A: how far the take was from the target)
        ln.outline = ln.outline or {}
        local i0, i1 = S.item_span(it)
        for _, p in ipairs(pend_spots()) do
          if p[2] > i0 and p[1] < i1 then ln.outline[#ln.outline + 1] = { p[1], p[2] } end
        end
        table.sort(ln.outline, function(a, b) return a[1] < b[1] end)
      end
      -- a pending Soften "s" changes all of the take: amber; otherwise only the pending spots are amber
      if (S.playing(it) == "std" and not before[g]) or st.quick[g] then
        for _, p in ipairs(pend_spots()) do
          if p[2] > i0 and p[1] < i1 then ln.pending[#ln.pending + 1] = { p[1], p[2] } end
        end
        if st.quick[g] then ln.pending[#ln.pending + 1] = { st.quick[g].trial[1], st.quick[g].trial[2] } end
        local r0 = by_guid[g]
        for _, sp in ipairs(r0 and r0.spots or {}) do ln.kept[#ln.kept + 1] = { sp[1], sp[2] } end
      end
      -- the "s" places Soften works on, in what plays now: the preview's on B, the kept take's on A or with no preview
      local rs = by_guid[g]
      if rs and S.playing(it) == "std" and not st.quick[g] then
        local soft = (rs.preview and not before[g] and rs.preview.rep.soft)
          or (rs.kinds and rs.kinds.std and rs.kinds.std.soft) or {}
        if rs.preview and not before[g] and not rs.preview.rep.soft then soft = {} end   -- the preview has it off
        ln.soft = ln.soft or {}
        for _, o in ipairs(soft) do ln.soft[#ln.soft + 1] = { o[1], o[2] } end
      end
      -- the places still more than 20 ms off (Show 20 ms+): of what this item shows now
      local r = by_guid[g]
      if r and S.playing(it) == "std" then
        local off = (st.quick[g] and st.quick[g].curve.off) or (r.preview and r.preview.rep.off)
          or (r.kinds and r.kinds.std and r.kinds.std.off) or {}
        for _, o in ipairs(off) do ln.marks[#ln.marks + 1] = { o.s or o.t, o.e or o.t + 0.3 } end
      end
    end
    table.sort(ln.marks, function(a, b) return a[1] < b[1] end)
    table.sort(ln.pending, function(a, b) return a[1] < b[1] end)
    table.sort(ln.kept, function(a, b) return a[1] < b[1] end)
    if ln.soft then table.sort(ln.soft, function(a, b) return a[1] < b[1] end) end
    lanes[#lanes + 1] = ln
  end
  -- ruler labels: kept spot fixes (violet) and pending ones (amber)
  local spots = {}
  for _, r in ipairs(st.results) do
    for _, sp in ipairs(r.spots or {}) do spots[#spots + 1] = { sp[1], sp[2], sp[3], kind = "kept" } end
  end
  for _, p in ipairs(pend_spots()) do spots[#spots + 1] = { p[1], p[2], p[3], kind = "pending" } end
  local _, avail_h = ImGui.GetContentRegionAvail(ctx)
  local reserve = 250 + 24 * #st.results
  local lane_h = math.floor(math.max(90, math.min(220, (avail_h - reserve - WV.RULER_H - 30) / #lanes)))
  ImGui.Separator(ctx)
  WV.draw(ctx, ImGui, st.view, lanes, spots, lane_h)
  preview_bar()
  spot_row()
end

local function settings()
  if not ImGui.CollapsingHeader(ctx, "Settings") then return end
  local released = false
  local function slider(label, key, lo, hi, fmt, help)
    ImGui.SetNextItemWidth(ctx, 220)
    local ch, v = ImGui.SliderInt(ctx, label, math.floor(set[key] + 0.5), lo, hi, fmt)
    if ch then set[key] = v end
    tip(help)
    if ImGui.IsItemDeactivatedAfterEdit(ctx) and key ~= "max_shift" then released = true end
    if ImGui.IsItemDeactivatedAfterEdit(ctx) and key == "tightness" and #st.results == 0 and can_reset() then
      queue("align")
    end
    if ImGui.IsItemDeactivatedAfterEdit(ctx) then S.save_settings(set) end
  end
  slider("Whole take tightness", "tightness", 0, 100, "%d %%",
    "How much of each timing difference is corrected everywhere that has no spot fix. 100 % = all of it; " ..
    "70 % (default) leaves a little of the dub's own feel and needs fewer splices; 0 % = as recorded. " ..
    "The takes are rendered again when you let go.")
  local ts0, ts1 = S.time_selection()
  ImGui.BeginDisabled(ctx, ts0 == nil)
  if toggle_button("Align only the time selection", set.only_ts == true, 0x3C6496FF) then
    set.only_ts = not set.only_ts
  end
  ImGui.EndDisabled(ctx)
  tip((set.only_ts and "ON (lit). " or "Off. ") .."Off: the whole of each take (where it overlaps the guide) is aligned.\n" ..
    "On: the next Align does only the part inside the time selection" ..
    (ts0 and string.format(" (%s to %s)", tpos(ts0), tpos(ts1)) or "") .. "; the rest of the take plays as recorded.")
  slider("Max shift", "max_shift", 50, 500, "%d ms",
    "How far the dub may be from the guide at any point. Bigger values find bigger mistakes but can also " ..
    "match the wrong word. Takes effect when you Align again.")
  slider("Word-start precision", "tol_onset", 2, 20, "%d ms",
    "How far off a word start (after a gap or a consonant) may stay before the engine moves it. " ..
    "Lower = tighter, but more splices.")
  slider("Note-change leeway", "tol_legato", 5, 40, "%d ms",
    "How far off a note change inside a sung line may stay. Higher = fewer splices inside notes and less " ..
    "back-and-forth (flutter); lower = tighter melismas.")
  slider("Smoothing", "smooth", 20, 300, "%d ms",
    "Evens out small wobbles in the measured timing before the engine follows it.")
  slider("Max speed change in notes", "rate_voiced", 2, 15, "%d %%",
    "The most a sung note may be sped up or slowed down while its timing is moved. Lower = smoother notes " ..
    "(less wobble), but big timing differences inside long notes are fixed more slowly.")
  if ImGui.Button(ctx, "Restore defaults") then
    for k, v in pairs(S.defaults) do set[k] = v end
    S.save_settings(set)
    released = true
  end
  if released and #st.results > 0 and st.hearing ~= "orig" then queue("render", "change settings") end
end

local function frame()
  Solo.tick(st.solo, solo_tracks())
  ImGui.SetNextWindowSize(ctx, 980, 640, ImGui.Cond_FirstUseEver)
  -- "##v6": a new window id, so the bigger first size applies once (the old window remembered its auto size)
  local visible, open = ImGui.Begin(ctx, SCRIPT_NAME .. "##v6", true)
  if visible then
    ImGui.BeginDisabled(ctx, st.pending ~= nil)

    ImGui.AlignTextToFramePadding(ctx)
    if valid_tr(st.guide_tr) then
      local n = #S.audio_items(st.guide_tr)
      ImGui.Text(ctx, string.format("Guide: %s  (%d item%s)", S.track_label(st.guide_tr), n, n == 1 and "" or "s"))
      tip("The track the others follow (all its audio items). It is never changed.")
    else
      ImGui.TextColored(ctx, WARN_COL, "Guide: none")
    end
    ImGui.SameLine(ctx)
    local busy = has_pend()
    local wait_tip = "\n\nApply or Cancel the preview first (it would be left playing on these tracks)."
    ImGui.BeginDisabled(ctx, busy)
    if ImGui.Button(ctx, "Use selected track") then pick_guide() end
    ImGui.EndDisabled(ctx)
    tip("Make the track selected in REAPER the guide. The track under it is ticked, and so is every track aligned " ..
      "to it before.\nEverything you Apply is kept on the takes, so you can move on to another guide and come " ..
      "back later to change it." .. (busy and wait_tip or ""), ImGui.HoveredFlags_AllowWhenDisabled)
    -- every guide in the project with aligned takes: jump back to one
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 300)
    ImGui.BeginDisabled(ctx, busy)
    if ImGui.BeginCombo(ctx, "##aligned", "Aligned in this project", ImGui.ComboFlags_HeightLarge) then
      if ImGui.IsWindowAppearing(ctx) then st.aligned = S.aligned_guides() end
      local cur = valid_tr(st.guide_tr) and S.track_guid(st.guide_tr) or ""
      if #(st.aligned or {}) == 0 then ImGui.TextDisabled(ctx, "Nothing aligned yet.") end
      for i, g in ipairs(st.aligned or {}) do
        local gtr = S.track_by_guid(g.guide)
        local names = {}
        for _, t in ipairs(g.tracks) do
          local ttr = S.track_by_guid(t.track)
          names[#names + 1] = ttr and S.track_label(ttr) or "(track gone)"
        end
        local label = string.format("%s  →  %s##g%d", S.track_label(gtr), table.concat(names, ", "), i)
        if ImGui.Selectable(ctx, label, g.guide == cur) and gtr then
          pick_guide(gtr)
          set_status("Guide: " .. S.track_label(gtr) .. ", with the tracks aligned to it.", OK_COL)
        end
      end
      ImGui.EndCombo(ctx)
    end
    ImGui.EndDisabled(ctx)
    tip("Every guide in this project with aligned takes, and the tracks lined up to it. Pick one to go back to it " ..
      "(its tracks are ticked, its spot fixes and Soften \"s\" are shown).\nIt doesn't change REAPER's track " ..
      "selection." .. (busy and wait_tip or ""), ImGui.HoveredFlags_AllowWhenDisabled)

    ImGui.AlignTextToFramePadding(ctx)
    ImGui.Text(ctx, "Line up:")
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 360)
    local trs = target_tracks()
    local preview = #trs == 0 and "choose tracks" or (#trs == 1 and S.track_label(trs[1]) or
      string.format("%d tracks: %s, …", #trs, S.track_label(trs[1])))
    if ImGui.BeginCombo(ctx, "##targets", preview, ImGui.ComboFlags_HeightLarge) then
      if ImGui.IsWindowAppearing(ctx) then refresh_candidates() end
      for i, c in ipairs(st.cands) do
        if valid_tr(c.tr) then
          ImGui.BeginDisabled(ctx, not c.audio)
          local ch, v = ImGui.Checkbox(ctx, c.label .. (c.audio and "" or "   (no audio)") .. "##t" .. i,
            st.targets[c.guid] == true)
          if ch then
            st.targets[c.guid] = v or nil
            ready_status()
          end
          ImGui.EndDisabled(ctx)
        end
      end
      ImGui.EndCombo(ctx)
    end
    tip("Tick every track to line up to the guide. The track under the guide comes first.\n" ..
      "Every audio item on a ticked track is aligned on its own.")

    local ts0 = S.time_selection()
    if not ts0 then set.only_ts = false end

    ImGui.BeginDisabled(ctx, not (valid_tr(st.guide_tr) and #trs > 0))
    -- lit bright green while it is on: the ticked tracks have Homo Correctus takes and those are what plays
    local aligned_on = #st.results > 0 and st.hearing ~= "orig"
    if aligned_on then
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, ALIGN_BTN)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, ALIGN_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, ALIGN_BTN)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0x0B1A0BFF)
    end
    if ImGui.Button(ctx, #st.results > 0 and "Align again" or "Align", 120, 0) then queue("align") end
    if aligned_on then ImGui.PopStyleColor(ctx, 4) end
    ImGui.EndDisabled(ctx)
    tip(aligned_on and "Aligned (lit green): the Homo Correctus takes are what plays.\n" ..
      "Click to align again with the settings as they are now." or
      (#st.results > 0 and "Aligned, but you are hearing the originals (Hear: Original), so the button is not lit.\n" ..
        "Click to align again." or "Line up every audio item on the ticked tracks to the guide."),
      ImGui.HoveredFlags_AllowWhenDisabled)
    ImGui.SameLine(ctx)
    ImGui.BeginDisabled(ctx, not can_reset())
    if ImGui.Button(ctx, "Reset to original") then reset_to_original() end
    ImGui.EndDisabled(ctx)
    tip("Remove the Homo Correctus takes: the original takes (never changed) play again. " ..
      "Works after closing the window or reopening the project too. The rendered files stay in the media folder.")
    ImGui.TextColored(ctx, st.status_col, st.status)

    draw_view()

    if #st.results > 0 then
      ImGui.Separator(ctx)
      for i, r in ipairs(st.results) do
        if i > 1 then ImGui.Spacing(ctx) end
        result_row(i, r)
      end
    end

    -- what the lined-up items have now (also for items aligned before this window was opened)
    local have = {}
    local items = known_items()
    for _, it in ipairs(items) do for k in pairs(S.kinds_on(it)) do have[k] = true end end
    if #st.results == 0 and items[1] and st.pending == nil then st.hearing = S.playing(items[1]) or st.hearing end
    local can_align = valid_tr(st.guide_tr) and #trs > 0

    if can_align or #st.results > 0 then
      ImGui.Separator(ctx)

      soften_row()
    end

    settings()

    if #st.results > 0 or next(have) then
      ImGui.Separator(ctx)
      ImGui.AlignTextToFramePadding(ctx)
      ImGui.Text(ctx, "Hear:")
      for _, opt in ipairs({ { "orig", "Original" }, { "std", "Homo Correctus" } }) do
        ImGui.SameLine(ctx)
        ImGui.BeginDisabled(ctx, opt[1] ~= "orig" and not (have[opt[1]] or any_kind(opt[1])))
        if ImGui.RadioButton(ctx, opt[2], st.hearing == opt[1]) then set_hearing(opt[1]) end
        ImGui.EndDisabled(ctx)
      end
      tip("Switch which take each aligned item plays: the original or the Homo Correctus take.")
      ImGui.SameLine(ctx)
      ImGui.Text(ctx, "  ")
      ImGui.SameLine(ctx)
      ImGui.BeginDisabled(ctx, #st.undo_names == 0)
      if ImGui.Button(ctx, "Undo") then undo() end
      ImGui.EndDisabled(ctx)
      ImGui.SameLine(ctx)
      if ImGui.Button(ctx, "Close") then open = false end
      ImGui.TextColored(ctx, DIM_COL, "Whichever take is active when you close the window is the one that plays.")
    end
    ImGui.EndDisabled(ctx)
    undo_keys()
    host_keys()
    if own_key() then open = false end
    ImGui.End(ctx)
  end

  if st.pending then
    st.wait = st.wait - 1
    if st.wait <= 0 then
      local kind, what = st.pending, st.pending_what
      st.pending = nil
      if kind == "align" then run_align(st.pending_extra)
      elseif kind == "analyse" then
        local good, err = pcall(reanalyse_stale)
        if good then set_status("Ready: move the spot slider.", OK_COL)
        else set_status("Error: " .. tostring(err), ERR_COL) end
      elseif kind == "preview" then run_preview()
      else run_render(what) end
    end
  end
  return open
end

-- REAPER's own undo / redo can put back an earlier render of a take (or a state saved while a preview played, with
-- a preview file that is gone by now). Twice a second: repair such a take, and read the takes again when they changed
-- outside this window, so the buttons (Soften "s", spot fixes) always show what the takes really have.
local function watch_takes()
  local now = reaper.time_precise()
  if st.pending or now - (st.watch_at or 0) < 0.5 then return end
  st.watch_at = now
  local items = dub_items()
  local live = {}
  for _, r in ipairs(st.results) do if r.preview then live[r.item_guid] = true end end
  local repaired = 0
  for _, it in ipairs(S.all_render_items()) do     -- every track: also ones this window is not showing
    local _, g = reaper.GetSetMediaItemInfo_String(it, "GUID", "", false)
    if not live[g] and S.has_preview_marks(it) then repaired = repaired + 1 S.drop_stale_previews({ it }) end
  end
  if repaired > 0 then
    set_status("A take was left on a preview that is gone (after an undo?): it plays its kept render again.", WARN_COL)
  end
  if next(live) then return end           -- a preview is playing: leave the results as they are until Apply / Cancel
  local sig = S.takes_sig(items)
  if st.takes_sig and sig ~= st.takes_sig then
    st.results, st.hearing = S.load_results(items), "std"
    st.quick, st.spot_key = {}, nil
    if repaired == 0 then set_status("The takes changed outside this window (undo / redo?): read again.", DIM_COL) end
  end
  st.takes_sig = sig
end

local function loop()
  if reaper.GetExtState(S.EXT, "instance") ~= INSTANCE then return end
  pcall(watch_takes)
  local good, open = pcall(frame)
  if not good then
    reaper.ShowConsoleMsg("Homo Correctus error: " .. tostring(open) .. "\n")
    return
  end
  if open then reaper.defer(loop) end
end

on_exit[#on_exit + 1] = drop_previews
on_exit[#on_exit + 1] = function() Solo.set_off(st.solo) end
st.view.extra_buttons = solo_button
-- for test launchers only (HC_TEST is never set when the script is run from the action list)
if HC_TEST then
  HC_TEST.st, HC_TEST.run_preview, HC_TEST.apply_preview, HC_TEST.drop = st, run_preview, apply_preview, drop_previews
  HC_TEST.ab_state, HC_TEST.set_ab = ab_state, set_ab
  HC_TEST.run_align, HC_TEST.pick_guide = run_align, pick_guide
  HC_TEST.own_cmd = OWN_CMD
  HC_TEST.on_exit = on_exit
  HC_TEST.solo_tracks, HC_TEST.solo_button_lit = solo_tracks, function() return Solo.lit(solo_tracks()) end
end
pick_guide()
reaper.defer(loop)
