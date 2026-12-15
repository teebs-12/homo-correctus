-- Homo Correctus: a small arrange-style view of the guide and the takes being lined up.
-- Stacked lanes under one ruler; waveforms from REAPER's own peaks; follows playback; mouse works like REAPER's
-- (ruler click/drag, drag a selection, middle- or Alt-drag to scroll, the wheel as set up in REAPER: wheel.lua).
-- Play / Stop and Loop buttons; Space / Return are handled by the window (hostkeys.lua).
-- A lane can show a spot-fix preview before anything is rendered: the original take's waveform moved by the time
-- map (lane.previews[item] = { take = original take, curve = S.preview_curve(...) }).
-- The pure helpers at the top are tested outside REAPER (tests/waveview_test.lua).

local Wh = require("wheel")

local M = {}
M.IS_MAC = reaper and reaper.GetOS and (reaper.GetOS():find("OSX") or reaper.GetOS():find("mac")) and true or false

M.MIN_SPAN = 0.5   -- s: closest zoom
M.RULER_H = 22
M.DRAG_PX = 3      -- a press that moves less than this is a click

-- ---------------------------------------------------------------------------------------------------------------
-- Pure helpers

function M.t2x(t, v0, span, x0, w) return x0 + (t - v0) / span * w end
function M.x2t(x, v0, span, x0, w) return v0 + (x - x0) / w * span end

-- Keep the view inside [lo, hi] with a span between MIN_SPAN and the whole range.
function M.clamp_view(v0, span, lo, hi)
  local total = math.max(hi - lo, M.MIN_SPAN)
  span = math.max(M.MIN_SPAN, math.min(span, total))
  v0 = math.min(v0, hi - span)
  v0 = math.max(v0, lo)
  return v0, span
end

-- Zoom by factor (<1 = in) keeping time t at the same place on screen.
function M.zoom(v0, span, t, factor, lo, hi)
  local ns = math.max(M.MIN_SPAN, math.min(span * factor, math.max(hi - lo, M.MIN_SPAN)))
  local frac = (t - v0) / span
  return M.clamp_view(t - frac * ns, ns, lo, hi)
end

-- Page like REAPER's auto-scroll: the view moves only when the play position leaves it.
function M.follow(v0, span, p, lo, hi)
  if p >= v0 and p < v0 + span then return v0, span end
  return M.clamp_view(p - 0.02 * span, span, lo, hi)
end

-- REAPER's peak buffer (all maxima, then all minima; channels interleaved) to one max and one min per point.
function M.reduce(buf, n, nch)
  local mx, mn = {}, {}
  local off = n * nch
  for i = 0, n - 1 do
    local a, b = -1e9, 1e9
    for c = 1, nch do
      local hi_v, lo_v = buf[i * nch + c], buf[off + i * nch + c]
      if hi_v > a then a = hi_v end
      if lo_v < b then b = lo_v end
    end
    mx[i + 1], mn[i + 1] = a, b
  end
  return mx, mn
end

-- The timing change of a preview curve ({ t0, hop, D, n }) at project time t (linear between frames).
function M.curve_at(c, t)
  local x = (t - c.t0) / c.hop
  if x <= 0 then return c.D[1] end
  if x >= c.n - 1 then return c.D[c.n] end
  local a = math.floor(x)
  local f = x - a
  return c.D[a + 1] + f * (c.D[a + 2] - c.D[a + 1])
end

-- Index (1-based) into peaks fetched from time f0 at `rate` points per second, for the sound that plays at t when it
-- is moved by d (the take plays its original from t + d).
function M.warp_index(t, d, f0, rate)
  return math.floor((t + d - f0) * rate) + 1
end

-- Switching Follow on: the view goes to the cursor cur at the same zoom (stays if cur is already in it); from a
-- view of the whole take it goes back to the zoom used before (last_span).
function M.engage_follow(v0, span, cur, lo, hi, last_span)
  if span >= (hi - lo) - 1e-6 and last_span and last_span < span then
    span = last_span
    return M.clamp_view(cur - 0.02 * span, span, lo, hi)
  end
  return M.follow(v0, span, cur, lo, hi)
end

-- Is time t inside one of the sorted marks ({ {s, e}, ... })? k: where to start looking (times asked in order).
-- Returns inside, k for the next call.
function M.in_marks(t, marks, k)
  k = k or 1
  while marks[k] and marks[k][2] < t do k = k + 1 end
  return marks[k] ~= nil and marks[k][1] <= t, k
end

-- The next (dir > 0) or previous (dir < 0) mark after / before time t, or nil.
function M.next_mark(marks, t, dir)
  if dir > 0 then
    for _, m in ipairs(marks) do if m[1] > t + 1e-6 then return m end end
  else
    for i = #marks, 1, -1 do if marks[i][1] < t - 1e-6 then return marks[i] end end
  end
  return nil
end

-- The colour of a pixel at time t: an "s" Soften works on (magenta) over a pending spot fix (amber) over a kept one
-- (violet) over a red place (Show 20 ms+) over the lane's own colour. lists = { soft = {…} or nil, pending = {…},
-- kept = {…}, marks = {…} or nil } (sorted { {s, e}, … }); ptr = the walking positions for times asked in order (a
-- table, changed). cols = { soft, pending, kept, off }.
function M.pixel_colour(t, lists, ptr, base, cols)
  local inside
  if lists.soft then
    inside, ptr.s = M.in_marks(t, lists.soft, ptr.s)
    if inside then return cols.soft end
  end
  inside, ptr.p = M.in_marks(t, lists.pending or {}, ptr.p)
  if inside then return cols.pending end
  inside, ptr.k = M.in_marks(t, lists.kept or {}, ptr.k)
  if inside then return cols.kept end
  if lists.marks then
    inside, ptr.m = M.in_marks(t, lists.marks, ptr.m)
    if inside then return cols.off end
  end
  return base
end

-- Ruler step (s) so that labels are at least min_px apart.
local STEPS = { 0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600 }
function M.ruler_step(span, w, min_px)
  for _, s in ipairs(STEPS) do
    if s / span * w >= min_px then return s end
  end
  return STEPS[#STEPS]
end

-- ---------------------------------------------------------------------------------------------------------------
-- State

function M.new()
  return { v0 = nil, span = 8, last_span = 8, follow = true, show_off = false, vgain = 1, cache = {}, drag = nil }
end

-- Show t0..t1 (with a little room either side). The view stays there: Follow goes off.
function M.show(view, t0, t1)
  local pad = math.max(0.1, (t1 - t0) * 0.1)
  view.v0, view.span = t0 - pad, (t1 - t0) + 2 * pad
  view.last_span = view.span
  view.follow = false
end

-- Select a marked place (a stretch still more than 20 ms off) for a spot fix: time selection and loop on it with
-- 50 ms either side, the edit cursor at its start, and the view moved there (same zoom) if it is not in view.
local function select_mark(view, m, lo, hi)
  local a, b = m[1] - 0.05, m[2] + 0.05
  reaper.GetSet_LoopTimeRange(true, false, a, b, false)
  reaper.GetSet_LoopTimeRange(true, true, a, b, false)
  reaper.SetEditCurPos(a, false, false)
  view.mark_t, view.mark_cur = m[1], a
  if a < view.v0 or b > view.v0 + view.span then
    view.v0, view.span = M.clamp_view((a + b) / 2 - view.span / 2, view.span, lo, hi)
    view.follow = false
  end
end

-- Does this press scroll the view by hand? Middle-drag, Opt+drag (Alt) or Shift+drag, as in Throw Editor
-- (lib/wave.lua is_hand), so both scripts scroll the same way.
function M.is_hand(ImGui, middle_down, mods)
  return middle_down or (mods & (ImGui.Mod_Alt | ImGui.Mod_Shift)) ~= 0
end

-- A button that is lit (col) while on.
local function toggle(ctx, ImGui, label, on, col, w)
  if on then
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, col)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, col)
  end
  local clicked = ImGui.Button(ctx, label, w or 0, 0)
  if on then ImGui.PopStyleColor(ctx, 2) end
  return clicked
end

local function item_info(it)
  local tk = reaper.GetActiveTake(it)
  if not tk or reaper.TakeIsMIDI(tk) then return nil end
  local pos = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
  local len = reaper.GetMediaItemInfo_Value(it, "D_LENGTH")
  local src = reaper.GetMediaItemTake_Source(tk)
  local nch = math.max(1, math.min(8, src and reaper.GetMediaSourceNumChannels(src) or 1))
  return { item = it, take = tk, pos = pos, len = len, nch = nch }
end

-- The whole range of all lanes' items.
function M.extent(lanes)
  local lo, hi
  for _, ln in ipairs(lanes) do
    for _, it in ipairs(ln.items) do
      if reaper.ValidatePtr(it, "MediaItem*") then
        local p = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
        local e = p + reaper.GetMediaItemInfo_Value(it, "D_LENGTH")
        lo = lo and math.min(lo, p) or p
        hi = hi and math.max(hi, e) or e
      end
    end
  end
  return lo, hi
end

local function fetch(take, a, n, rate, nch)
  local buf = reaper.new_array(n * nch * 2)
  local ret = reaper.GetMediaItemTake_Peaks(take, rate, a, nch, n, 0, buf)
  local got = math.floor(ret) & 0xFFFFF
  if got <= 0 then return nil end
  local mx, mn = M.reduce(buf, math.min(n, got), nch)
  return mx, mn, math.min(n, got)
end

local PREVIEW_MARGIN = 0.6   -- s: a preview may move sound in from this far outside the view (max shift is 0.5 s)

-- The original take's peaks for view times a .. b (n pixels, rate pixels per second), moved by a timing-change
-- curve as the render would move them. Returns mx, mn (n values each), or nil when the peaks are not ready.
local function warped_peaks(pv, inf, a, b, n, rate)
  if not (pv.take and reaper.ValidatePtr(pv.take, "MediaItem_Take*")) then return nil end
  local f0 = math.max(inf.pos, a - PREVIEW_MARGIN)
  local f1 = math.min(inf.pos + inf.len, b + PREVIEW_MARGIN)
  local nf = math.min(8192, math.max(1, math.floor((f1 - f0) * rate + 0.5)))
  local src = reaper.GetMediaItemTake_Source(pv.take)
  local nch = math.max(1, math.min(8, src and reaper.GetMediaSourceNumChannels(src) or 1))
  local smx, smn, got = fetch(pv.take, f0, nf, nf / (f1 - f0), nch)
  if not smx then return nil end
  local r = nf / (f1 - f0)
  local mx, mn = {}, {}
  for i = 1, n do
    local t = a + (i - 0.5) / rate
    local j = M.warp_index(t, M.curve_at(pv.curve, t), f0, r)
    if j >= 1 and j <= got then mx[i], mn[i] = smx[j], smn[j] else mx[i], mn[i] = 0, 0 end
  end
  return mx, mn
end

-- Peaks of one lane for the current view, fetched again only when the view, the width, the takes, their sources or
-- a preview change. A lane's targets[item] (same form as previews) adds the target outline to the real peaks.
local function lane_peaks(view, k, ln, w)
  local infos, sig = {}, {}
  for _, it in ipairs(ln.items) do
    if reaper.ValidatePtr(it, "MediaItem*") then
      local inf = item_info(it)
      if inf then
        inf.preview = ln.previews and ln.previews[it]
        inf.target = ln.targets and ln.targets[it]
        infos[#infos + 1] = inf
        sig[#sig + 1] = string.format("%s:%s:%s:%s@%.6f+%.6f", tostring(inf.take),
          tostring(reaper.GetMediaItemTake_Source(inf.take)), inf.preview and tostring(inf.preview.curve) or "-",
          inf.target and tostring(inf.target.curve) or "-", inf.pos, inf.len)
      end
    end
  end
  local key = string.format("%.6f|%.6f|%d|%s", view.v0, view.span, w, table.concat(sig, ","))
  local c = view.cache[k]
  local now = reaper.time_precise()
  if c and c.key == key and (c.complete or now - c.at < 0.5) then return c end
  c = { key = key, at = now, complete = true, parts = {}, infos = infos }
  local v1 = view.v0 + view.span
  local rate = w / view.span
  for _, inf in ipairs(infos) do
    local a, b = math.max(inf.pos, view.v0), math.min(inf.pos + inf.len, v1)
    if b > a then
      local xa = M.t2x(a, view.v0, view.span, 0, w)
      local n = math.min(4096, math.max(1, math.floor((b - a) * rate + 0.5)))
      local pv = inf.preview
      if pv and pv.take and reaper.ValidatePtr(pv.take, "MediaItem_Take*") then
        -- the original take, moved as the render would move it
        local mx, mn = warped_peaks(pv, inf, a, b, n, rate)
        if mx then
          c.parts[#c.parts + 1] = { xa = xa, mx = mx, mn = mn, n = n, preview = true }
        else
          c.complete = false
        end
      else
        local mx, mn, got = fetch(inf.take, a, n, n / (b - a), inf.nch)
        if mx then
          local part = { xa = xa, mx = mx, mn = mn, n = got }
          if inf.target then
            part.tmx, part.tmn = warped_peaks(inf.target, inf, a, b, n, rate)
            if not part.tmx then c.complete = false end
          end
          c.parts[#c.parts + 1] = part
        else
          c.complete = false   -- peaks not ready yet (REAPER builds them while it is the active app): try again soon
        end
      end
    end
  end
  view.cache[k] = c
  return c
end

-- ---------------------------------------------------------------------------------------------------------------
-- Drawing

local COL = {
  bg = 0x161616FF, ruler = 0x262626FF, tick = 0x6A6A6AFF, text = 0xB0B0B0FF, item = 0x24272BFF,
  edge = 0x50555CFF, mid = 0x3A3A3AFF, sel = 0xFFFFFF22, loop = 0x6FA8DCFF, edit = 0xE0E0E0FF,
  play = 0x7FD17FFF, preview = 0xE8B04BFF, target = 0xFFFFFFC0, off = 0xE06C6CFF, kept = 0xB48CF0FF, soft = 0xF03CC8FF, label = 0xC8C8C8FF, sep = 0x0A0A0AFF,
}

-- lanes: { { items = {...}, label = "…", col = 0xRRGGBBAA, tag = function(item) -> text|nil }, … }
-- spots: { { t0, t1, pct }, … } shown on every lane but the first (the guide).
-- Returns nothing; changes REAPER's cursor / time selection / loop only on mouse actions in the view.
function M.draw(ctx, ImGui, view, lanes, spots, lane_h)
  local lo, hi = M.extent(lanes)
  local w = math.max(100, ImGui.GetContentRegionAvail(ctx))
  if not lo then
    ImGui.TextDisabled(ctx, "No audio items to show.")
    return
  end

  -- view range
  if not view.v0 then
    local cur = reaper.GetCursorPosition()
    view.v0 = (cur >= lo and cur <= hi) and cur - 1 or lo
    view.span = 8
  end
  view.v0, view.span = M.clamp_view(view.v0, view.span, lo, hi)
  local whole = view.span >= (hi - lo) - 1e-6

  -- the marked places of all lanes (for the count and Prev / Next)
  local all_marks = {}
  for _, ln in ipairs(lanes) do for _, m in ipairs(ln.marks or {}) do all_marks[#all_marks + 1] = m end end
  table.sort(all_marks, function(a, b) return a[1] < b[1] end)

  -- toolbar: every button that switches something is lit while it is on
  local BLUE, GREEN, RED = 0x3C6496FF, 0x3E7A3EFF, 0x8A3A3AFF
  local playing_now = (reaper.GetPlayState() & 1) == 1
  if toggle(ctx, ImGui, playing_now and "Stop" or "Play", playing_now, GREEN, 60) then
    if playing_now then reaper.OnStopButton() else reaper.OnPlayButton() end
  end
  if ImGui.IsItemHovered(ctx) then
    ImGui.SetTooltip(ctx, (playing_now and "Playing (lit). Click to stop." or "Stopped. Click to play from the " ..
      "edit cursor (white line).") .. "\nSpace and Return do what they do in REAPER.")
  end
  ImGui.SameLine(ctx)
  local looping = reaper.GetSetRepeat(-1) == 1
  if toggle(ctx, ImGui, "Loop", looping, BLUE, 60) then reaper.GetSetRepeat(2) end
  if ImGui.IsItemHovered(ctx) then
    ImGui.SetTooltip(ctx, (looping and "Loop is ON (lit): playback repeats between the loop points (blue bar in the ruler)."
      or "Loop is off. Click to repeat playback between the loop points (blue bar in the ruler).") ..
      "\nSame as the Repeat button in REAPER's transport. Drag in the ruler or the waveforms to set the loop.")
  end
  if view.extra_buttons then   -- the window's own transport buttons (Homo Correctus: Solo), drawn after Loop
    ImGui.SameLine(ctx)
    view.extra_buttons(ctx, ImGui, toggle)
  end
  ImGui.SameLine(ctx, 0, 16)
  if toggle(ctx, ImGui, "Follow", view.follow, BLUE, 60) then
    view.follow = not view.follow
    if view.follow then
      local cur = (reaper.GetPlayState() & 5) ~= 0 and reaper.GetPlayPosition() or reaper.GetCursorPosition()
      view.v0, view.span = M.engage_follow(view.v0, view.span, cur, lo, hi, view.last_span)
      whole = view.span >= (hi - lo) - 1e-6
    end
  end
  if ImGui.IsItemHovered(ctx) then
    ImGui.SetTooltip(ctx, view.follow and "Follow is ON (lit): while REAPER plays, the view pages along with the " ..
      "play cursor.\nScrolling by hand, Zoom to selection and Whole take switch it off; the wheel zoom keeps it on."
      or "Follow is off: the view stays where you put it.\nClick to go to the play cursor (or the edit cursor) " ..
      "and follow playback.")
  end
  ImGui.SameLine(ctx)
  local ts0, ts1 = reaper.GetSet_LoopTimeRange(false, false, 0, 0, false)
  ImGui.BeginDisabled(ctx, ts1 <= ts0)
  if ImGui.Button(ctx, "Zoom to selection") then M.show(view, ts0, ts1) end
  ImGui.EndDisabled(ctx)
  ImGui.SameLine(ctx)
  if toggle(ctx, ImGui, "Whole take", whole, BLUE) and not whole then
    view.last_span = view.span
    view.v0, view.span, view.follow = lo, hi - lo, false
  end
  if ImGui.IsItemHovered(ctx) then
    ImGui.SetTooltip(ctx, "Show the whole take (lit while it is shown). Follow goes off; switching Follow on " ..
      "goes back to the zoom you had.")
  end
  ImGui.SameLine(ctx, 0, 16)
  if toggle(ctx, ImGui, string.format("Show 20 ms+ (%d)", #all_marks), view.show_off, RED) then
    view.show_off = not view.show_off
  end
  if ImGui.IsItemHovered(ctx) then
    ImGui.SetTooltip(ctx, (view.show_off and "ON (lit): " or "Off. ") ..
      "Colour red the places where your take is still more than 20 ms away from the guide at a word or note " ..
      "start.\nDouble-click a red place (or use Prev / Next) to select it, then use the spot fix below if you " ..
      "want.\nWhile the spot slider moves, the red updates with it.")
  end
  if view.show_off then
    local ref = (view.mark_cur and math.abs(reaper.GetCursorPosition() - view.mark_cur) < 1e-6) and view.mark_t
      or reaper.GetCursorPosition()
    for _, dir in ipairs({ -1, 1 }) do
      ImGui.SameLine(ctx)
      local m = M.next_mark(all_marks, ref, dir)
      ImGui.BeginDisabled(ctx, m == nil)
      if ImGui.Button(ctx, dir < 0 and "Prev" or "Next") then select_mark(view, m, lo, hi) end
      ImGui.EndDisabled(ctx)
      if ImGui.IsItemHovered(ctx) then
        ImGui.SetTooltip(ctx, (dir < 0 and "The red place before" or "The red place after") ..
          " the edit cursor: select and loop it.")
      end
    end
  end
  ImGui.SameLine(ctx)
  ImGui.TextDisabled(ctx, "(?)")
  if ImGui.IsItemHovered(ctx) then
    ImGui.SetTooltip(ctx,
      "Ruler: click = move the edit cursor (seeks while playing); drag = time selection and loop.\n" ..
      "Waveforms: click = move the edit cursor; drag = time selection and loop (then use Spot fix below).\n" ..
      "Double-click a red place (Show 20 ms+) = select it.\n" ..
      "Middle-drag, " .. (M.IS_MAC and "Opt" or "Alt") .. "+drag or Shift+drag = scroll (hand), in the ruler and the waveforms.\nThe wheel zooms and scrolls as in REAPER's arrange view;\n" ..
      (M.IS_MAC and "Cmd" or "Ctrl") .. "+wheel = waveform height.\n" ..
      "Space and Return do what they do in REAPER (play / stop, play / pause).\n" ..
      "Solo = hear the guide and the ticked tracks on their own (click again, or close the window, for your solos back).\n" ..
      (M.IS_MAC and "Cmd+Z / Shift+Cmd+Z" or "Ctrl+Z / Ctrl+Shift+Z") .. " = REAPER's Undo / Redo (a preview waiting " ..
      "is cancelled first).\nThe Homo Correctus shortcut (if it has one) closes the window.\n" ..
      "Colours on your take: amber = in the preview, not kept yet;  violet = spot-fixed (kept);\n" ..
      "red = still more than 20 ms off (Show 20 ms+);  magenta = an \"s\" that Soften \"s\" turns down;\n" ..
      "green = the take as it is.  A thin white outline = where a spot fix asked the sound to go.")
  end

  local playing = (reaper.GetPlayState() & 5) ~= 0
  local ppos = playing and reaper.GetPlayPosition() or nil
  if playing and view.follow then view.v0, view.span = M.follow(view.v0, view.span, ppos, lo, hi) end

  lane_h = lane_h or 90
  local H = M.RULER_H + #lanes * lane_h
  -- a child area of its own, so the wheel zooms the view and does not scroll the window
  if not ImGui.BeginChild(ctx, "##waveview_area", w, H, ImGui.ChildFlags_None,
      ImGui.WindowFlags_NoScrollWithMouse | ImGui.WindowFlags_NoScrollbar) then
    ImGui.EndChild(ctx)
    return
  end
  local x0, y0 = ImGui.GetCursorScreenPos(ctx)
  local dl = ImGui.GetWindowDrawList(ctx)

  -- input area (all of the view)
  ImGui.InvisibleButton(ctx, "##waveview", w, H, ImGui.ButtonFlags_MouseButtonLeft | ImGui.ButtonFlags_MouseButtonMiddle)
  local hovered, active = ImGui.IsItemHovered(ctx), ImGui.IsItemActive(ctx)
  local mx, my = ImGui.GetMousePos(ctx)
  local tm = math.max(lo, math.min(hi, M.x2t(mx, view.v0, view.span, x0, w)))
  local in_ruler = my < y0 + M.RULER_H

  if ImGui.IsItemActivated(ctx) then
    local hand = M.is_hand(ImGui, ImGui.IsMouseDown(ctx, ImGui.MouseButton_Middle), ImGui.GetKeyMods(ctx))
    view.drag = { kind = hand and "hand" or (in_ruler and "ruler" or "wave"), t0 = tm, x = mx, moved = false }
    -- double-click on a red place (Show 20 ms+): select it
    if view.show_off and not hand and not in_ruler and ImGui.IsMouseDoubleClicked(ctx, ImGui.MouseButton_Left) then
      local k = math.floor((my - y0 - M.RULER_H) / (lane_h or 90)) + 1
      for _, m in ipairs(lanes[k] and lanes[k].marks or {}) do
        if tm >= m[1] and tm <= m[2] then
          select_mark(view, m, lo, hi)
          view.drag.done = true
          break
        end
      end
    end
  end
  local d = view.drag
  if d and active then
    if d.kind == "hand" then
      local dx = ImGui.GetMouseDelta(ctx)
      if dx ~= 0 then
        view.v0 = view.v0 - dx / w * view.span
        view.v0, view.span = M.clamp_view(view.v0, view.span, lo, hi)
        view.follow = false
      end
      ImGui.SetMouseCursor(ctx, ImGui.MouseCursor_Hand)
    elseif not d.done and (d.moved or math.abs(mx - d.x) >= M.DRAG_PX) then
      d.moved = true
      local a, b = math.min(d.t0, tm), math.max(d.t0, tm)
      reaper.GetSet_LoopTimeRange(true, false, a, b, false)
      reaper.GetSet_LoopTimeRange(true, true, a, b, false)
      d.a = a
      ImGui.SetMouseCursor(ctx, ImGui.MouseCursor_ResizeEW)
    end
  end
  if d and ImGui.IsItemDeactivated(ctx) then
    if d.kind ~= "hand" and not d.done then
      if d.moved then
        reaper.SetEditCurPos(d.a or d.t0, false, false)
      else
        reaper.SetEditCurPos(d.t0, false, true)
      end
    end
    view.drag = nil
  end

  if hovered then
    local wv, wh = ImGui.GetMouseWheel(ctx)
    if wv ~= 0 or wh ~= 0 then
      local mods = ImGui.GetKeyMods(ctx)
      local at = math.max(0, math.min(1, (mx - x0) / w))
      local n0, n1 = Wh.view(ImGui, mods, wv, wh, view.v0, view.v0 + view.span, at, M.IS_MAC)
      if n0 then
        -- zoom keeps the time under the mouse where it is (also when the closest / widest zoom is reached)
        -- (zooming keeps Follow on; scrolling switches it off)
        if math.abs((n1 - n0) - view.span) > 1e-9 then
          view.v0, view.span = M.zoom(view.v0, view.span, tm, (n1 - n0) / view.span, lo, hi)
          if view.span < (hi - lo) - 1e-6 then view.last_span = view.span end
        else
          view.v0, view.span = M.clamp_view(n0, view.span, lo, hi)
          view.follow = false
        end
      elseif wv ~= 0 and (mods & ImGui.Mod_Ctrl) ~= 0 then
        view.vgain = math.max(0.25, math.min(16, view.vgain * 1.25 ^ wv))
      end
    end
  end

  local v0, span = view.v0, view.span
  local function X(t) return M.t2x(t, v0, span, x0, w) end
  ImGui.DrawList_PushClipRect(dl, x0, y0, x0 + w, y0 + H, true)
  ImGui.DrawList_AddRectFilled(dl, x0, y0, x0 + w, y0 + H, COL.bg)

  -- ruler
  ImGui.DrawList_AddRectFilled(dl, x0, y0, x0 + w, y0 + M.RULER_H, COL.ruler)
  local step = M.ruler_step(span, w, 90)
  local sub = step / 5
  local t = math.floor(v0 / sub) * sub
  while t <= v0 + span do
    local x = X(t)
    local major = math.abs(t / step - math.floor(t / step + 0.5)) < 1e-6
    ImGui.DrawList_AddLine(dl, x, y0 + (major and 4 or 15), x, y0 + M.RULER_H, COL.tick)
    if major then
      ImGui.DrawList_AddText(dl, x + 3, y0 + 2, COL.text, reaper.format_timestr_pos(t, "", -1))
    end
    t = t + sub
  end

  -- lanes
  for k, ln in ipairs(lanes) do
    local ly = y0 + M.RULER_H + (k - 1) * lane_h
    local mid, hh = ly + lane_h / 2, (lane_h / 2 - 2) * view.vgain
    ImGui.DrawList_AddLine(dl, x0, ly, x0 + w, ly, COL.sep)
    local c = lane_peaks(view, k, ln, w)
    for _, inf in ipairs(c.infos) do
      local a, b = X(inf.pos), X(inf.pos + inf.len)
      if b > x0 and a < x0 + w then
        ImGui.DrawList_AddRectFilled(dl, math.max(a, x0), ly + 1, math.min(b, x0 + w), ly + lane_h, COL.item)
        ImGui.DrawList_AddLine(dl, a, ly + 1, a, ly + lane_h, COL.edge)
        ImGui.DrawList_AddLine(dl, b, ly + 1, b, ly + lane_h, COL.edge)
        if ln.tag then
          local tag = ln.tag(inf.item)
          if tag then ImGui.DrawList_AddText(dl, math.max(a, x0) + 4, ly + lane_h - 16, COL.text, tag) end
        end
      end
    end
    ImGui.DrawList_AddLine(dl, x0, mid, x0 + w, mid, COL.mid)
    local top, bot = ly + 1, ly + lane_h
    local lists = { soft = ln.soft, pending = ln.pending, kept = ln.kept, marks = view.show_off and ln.marks or nil }
    local cols = { soft = COL.soft, pending = COL.preview, kept = COL.kept, off = COL.off }
    for _, p in ipairs(c.parts) do
      local xa = x0 + p.xa
      local ptr = {}
      for i = 1, p.n do
        local ya = math.max(top, mid - p.mx[i] * hh)
        local yb = math.min(bot, mid - p.mn[i] * hh)
        if yb - ya < 1 then yb = ya + 1 end
        local x = xa + i - 0.5
        ImGui.DrawList_AddLine(dl, x, ya, x, yb,
          M.pixel_colour(v0 + (x - x0) / w * span, lists, ptr, ln.col, cols))
      end
      -- the target (what the spot fix asked for) as a thin outline over the take, in the pending spots
      -- (lane.outline, else lane.pending)
      local ol = ln.outline or ln.pending
      if p.tmx and ol and #ol > 0 then
        local tp = {}
        local pa, pb
        for i = 1, math.min(p.n, #p.tmx) do
          local x = xa + i - 0.5
          local inside
          inside, tp.p = M.in_marks(v0 + (x - x0) / w * span, ol, tp.p)
          local ya = math.max(top, mid - p.tmx[i] * hh)
          local yb = math.min(bot, mid - p.tmn[i] * hh)
          if inside and pa then
            ImGui.DrawList_AddLine(dl, x - 1, pa, x, ya, COL.target)
            ImGui.DrawList_AddLine(dl, x - 1, pb, x, yb, COL.target)
          end
          if inside then pa, pb = ya, yb else pa, pb = nil, nil end
        end
      end
    end
    ImGui.DrawList_AddText(dl, x0 + 6, ly + 4, COL.label, ln.label)
  end

  -- red places in the ruler (Show 20 ms+)
  if view.show_off then
    for _, m in ipairs(all_marks) do
      local a, b = X(m[1]), X(m[2])
      if b > x0 and a < x0 + w then
        ImGui.DrawList_AddRectFilled(dl, a, y0 + 5, math.max(b, a + 2), y0 + 9, COL.off)
      end
    end
  end

  -- spot labels in the ruler: kept (violet) and pending (amber, "preview")
  for _, sp in ipairs(spots or {}) do
    local a, b = X(sp[1]), X(sp[2])
    if b > x0 and a < x0 + w then
      local col = sp.kind == "pending" and COL.preview or COL.kept
      ImGui.DrawList_AddRectFilled(dl, a, y0 + M.RULER_H - 3, b, y0 + M.RULER_H, col)
      ImGui.DrawList_AddText(dl, math.max(a, x0) + 3, y0 + M.RULER_H - 17, col,
        string.format(sp.kind == "pending" and "spot %d %% (preview)" or "spot %d %%", sp[3]))
    end
  end

  -- time selection, loop, cursors
  if ts1 > ts0 then
    local a, b = X(ts0), X(ts1)
    ImGui.DrawList_AddRectFilled(dl, a, y0 + M.RULER_H, b, y0 + H, COL.sel)
  end
  local l0, l1 = reaper.GetSet_LoopTimeRange(false, true, 0, 0, false)
  if l1 > l0 then
    ImGui.DrawList_AddRectFilled(dl, X(l0), y0, X(l1), y0 + 4, COL.loop)
  end
  local ec = X(reaper.GetCursorPosition())
  ImGui.DrawList_AddLine(dl, ec, y0, ec, y0 + H, COL.edit)
  if ppos then
    local px = X(ppos)
    ImGui.DrawList_AddLine(dl, px, y0, px, y0 + H, COL.play, 2)
  end
  ImGui.DrawList_PopClipRect(dl)
  ImGui.EndChild(ctx)
end

return M
