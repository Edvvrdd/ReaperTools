-- @description QikWhoosh
-- @author Ed
-- @version 2.2.0
-- @provides [main] .
-- [effect] SoundDesignTools/QikWhoosh.jsfx
-- @about
--   # QikWhoosh — Whoosh Envelopes + Granulator
--
--   Select any track and make a time selection. QikWhoosh writes a Volume and
--   a Pan envelope on it over the time selection, and (when a folder track is
--   selected) can add the QikWhoosh Granulator JSFX to its first-layer child
--   tracks.
--
--   Workflow: make a time selection, shape the curve, click "Apply Envelopes",
--   then render.
--
--   Requires ReaImGui.
-- @changelog
--   v2.2.0
--   - Added per-parameter ± randomization sliders in Granulator Options (right-click any slider to reset).
--   - Added Apply Trim Only button (writes Trim Volume envelope without Pan).
--   - Added 5 ms neutral edge breakpoints outside the time selection for Volume and Pan envelopes.
--   - Wrapped undo blocks in pcall so UI refresh/undo state always closes cleanly.
--   v2.1.1
--   - Removed folder-track requirement: Volume and Pan envelopes now write to
--     any selected track as long as a valid time selection exists.
--   - Granulator actions stay enabled when a folder track with children is
--     selected.
--   v2.1.0
--   - Peak volume slider; button to pass the pan through center at the peak.
--   - Granulator Options window with Apply to Children.
--   - Granulator goes only on the first layer of child tracks (e.g. ReaBlender
--     band folders, after the filter), not on bucket tracks.
--   v2.0.0
--   - Rewritten: the item-scattering engine is gone. A small granulator JSFX
--     (QikWhoosh.jsfx) does the granular work in real time; this script only
--     writes Volume and Pan envelopes on the folder track.

local r = reaper

if not r.ImGui_CreateContext then
  r.ShowMessageBox("QikWhoosh requires the ReaImGui extension.", "ReaImGui not found", 0)
  return
end

---------------------------------------------------------------------
-- Constants / state
---------------------------------------------------------------------

local SECTION = "QikWhoosh"
local FX_NAME = "QikWhoosh Granulator"
local FX_KEY  = "qikwhoosh"

-- ReaperTools palette, 0xRRGGBBAA
local C = {
  WindowBg = 0x1C1C21FF, ChildBg = 0x292930FF, FrameBg = 0x17171BFF,
  Button = 0x3D4757FF, ButtonHovered = 0x4A5566FF, ButtonActive = 0x2E7FB4FF,
  Accent = 0x59BFFFFF, Text = 0xB3B3BFFF, TextDim = 0x6E6E7AFF,
  Pan = 0xE0A030FF, Warn = 0xE06060FF,
}

-- peak: 0..1 of the span; hold: 0..0.5 of the span; attack/release: -1..1 curve
-- tension; min_db: volume floor; pan0/pan1: pan at the start/end of the span,
-- -1..1 in REAPER's pan-envelope domain (+ = left/up, - = right/down, 0 = center)
-- peak_db: volume at the peak; pan_peak: 1 = pan passes through center across the peak/hold
local D = { peak = 0.5, hold = 0, attack = 0.5, release = 0.5, min_db = -30, peak_db = 0, pan0 = 0, pan1 = 0, pan_peak = 0 }
-- granulator params (JSFX slider index = position, 0-based): key, label, min, max, default, format
local G = {
  { "g_size",    "Grain Size",      5,   500, 80,  "%.0f ms" },
  { "g_density", "Density",         1,   200, 40,  "%.0f /s" },
  { "g_pos",     "Position Spread", 0,   100, 50,  "%.0f %%" },
  { "g_pitch",   "Pitch Spread",    0,   12,  0,   "%.1f st" },
  { "g_mix",     "Mix",             0,   100, 100, "%.0f %%" },
  { "g_buf",     "Buffer Length",   0.1, 10,  2,   "%.1f s" },
  { "g_gain",    "Gain",            -24, 12,  0,   "%.1f dB" },
}
for _, g in ipairs(G) do D[g[1]] = g[5]; D[g[1] .. "_dev"] = 0 end
local S = {}
for k, v in pairs(D) do S[k] = tonumber(r.GetExtState(SECTION, "v2_" .. k)) or v end
math.randomseed(math.floor(r.time_precise() * 1000))

local ctx = r.ImGui_CreateContext("QikWhoosh")
local status = ""
local todo -- deferred action (never mutate the project mid-draw)

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function valid(tr) return tr and r.ValidatePtr2(0, tr, "MediaTrack*") end
local function save(k) r.SetExtState(SECTION, "v2_" .. k, tostring(S[k]), true) end

---------------------------------------------------------------------
-- Project helpers
---------------------------------------------------------------------

-- Selected track, plus its direct children if it is a folder track.
local function get_target()
  local tr = r.GetSelectedTrack(0, 0)
  if not tr then return nil, {} end
  local kids = {}
  if r.GetMediaTrackInfo_Value(tr, "I_FOLDERDEPTH") == 1 then
    local depth = 1
    local i, n = r.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER"), r.CountTracks(0)
    while i < n and depth > 0 do
      local c = r.GetTrack(0, i)
      local d = r.GetMediaTrackInfo_Value(c, "I_FOLDERDEPTH")
      if depth == 1 then kids[#kids + 1] = c end
      depth = depth + d
      i = i + 1
    end
  end
  return tr, kids
end

local function get_span()
  local s, e = r.GetSet_LoopTimeRange(false, false, 0, 0, false)
  if e > s then return s, e end
end

local function with_undo(label, fn)
  r.Undo_BeginBlock()
  r.PreventUIRefresh(1)
  local ok, err = pcall(fn)
  r.PreventUIRefresh(-1)
  r.TrackList_AdjustWindows(false)
  r.UpdateArrange()
  r.Undo_EndBlock("QikWhoosh: " .. label, -1)
  if not ok then error(err, 0) end
end

local function has_granulator(tr)
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    local _, name = r.TrackFX_GetFXName(tr, i, "")
    if name:lower():find(FX_KEY, 1, true) then return i end
  end
end

local function set_params(tr, fx)
  for i, g in ipairs(G) do
    local dev = S[g[1] .. "_dev"]
    local v = dev > 0 and clamp(S[g[1]] + (math.random() * 2 - 1) * dev, g[3], g[4]) or S[g[1]]
    r.TrackFX_SetParam(tr, fx, i - 1, v)
  end
end

local function apply_to_children()
  local parent, kids = get_target()
  if not parent or #kids == 0 then status = "Select a folder track with child tracks first." return end
  local n = 0
  with_undo("granulator options", function()
    for _, tr in ipairs(kids) do
      local fx = has_granulator(tr)
      if fx then set_params(tr, fx); n = n + 1 end
    end
  end)
  status = string.format("Granulator options applied to %d of %d child tracks.", n, #kids)
end

local function add_granulators()
  local parent, kids = get_target()
  if not parent or #kids == 0 then status = "Select a folder track with child tracks first." return end
  local added = 0
  with_undo("add granulator", function()
    for _, tr in ipairs(kids) do
      if not has_granulator(tr) then
        local fx = r.TrackFX_AddByName(tr, FX_NAME, false, -1)
        if fx < 0 then fx = r.TrackFX_AddByName(tr, "QikWhoosh.jsfx", false, -1) end
        if fx < 0 then status = "QikWhoosh.jsfx not found. Install it with ReaPack and relaunch." return end
        set_params(tr, fx)
        added = added + 1
      end
    end
  end)
  status = string.format("Granulator added to %d of %d child tracks.", added, #kids)
end

---------------------------------------------------------------------
-- Curve (shared by the plot and the written envelopes)
---------------------------------------------------------------------

local function bez(t, v0, v1, ta, tb)
  local c0 = v0 + (v1 - v0) * (0.33 + ta * 0.33)
  local c1 = v1 - (v1 - v0) * (0.33 - tb * 0.33)
  local u = 1 - t
  return u * u * u * v0 + 3 * u * u * t * c0 + 3 * u * t * t * c1 + t * t * t * v1
end

local function peak_bounds() -- normalized 0..1
  local ps = clamp(S.peak - S.hold / 2, 0, 1 - S.hold)
  return ps, ps + S.hold
end

-- floor -> peak -> end, same bezier tensions as the written envelope points
local function shape(t, floor_v, peak_v, end_v)
  local ps, pe = peak_bounds()
  if t <= ps then
    return bez(ps > 0 and t / ps or 0, floor_v, peak_v, S.attack, S.attack)
  elseif t >= pe then
    return bez(pe < 1 and (t - pe) / (1 - pe) or 0, peak_v, end_v, -S.release, -S.release)
  end
  return peak_v
end

local EDGE = 0.005 -- neutral breakpoint offset outside the time selection (s)

local function write_env(env, v_floor, v_peak, v_end, v_neutral, t0, t1)
  r.DeleteEnvelopePointRange(env, math.max(0, t0 - EDGE - 0.001), t1 + EDGE + 0.001)
  if t0 > 0 then
    r.InsertEnvelopePoint(env, math.max(0, t0 - EDGE), v_neutral, 0, 0, false, true)
  end
  local ps, pe = peak_bounds()
  local ts, te = t0 + (t1 - t0) * ps, t0 + (t1 - t0) * pe
  r.InsertEnvelopePoint(env, t0, v_floor, 5, -S.attack, false, true)
  if te - ts > 0.001 then
    r.InsertEnvelopePoint(env, ts, v_peak, 0, 0, false, true)
    r.InsertEnvelopePoint(env, te, v_peak, 5, S.release, false, true)
  else
    r.InsertEnvelopePoint(env, ts, v_peak, 5, S.release, false, true)
  end
  r.InsertEnvelopePoint(env, t1, v_end, 0, 0, false, true)
  r.InsertEnvelopePoint(env, t1 + EDGE, v_neutral, 0, 0, false, true)
  r.Envelope_SortPoints(env)
end

local function get_env(tr, name, cmd)
  local env = r.GetTrackEnvelopeByName(tr, name)
  if not env then
    r.SetOnlyTrackSelected(tr)
    r.Main_OnCommand(cmd, 0) -- 40406 volume / 40407 pan: show track envelope
    env = r.GetTrackEnvelopeByName(tr, name)
  end
  if env then r.GetSetEnvelopeInfo_String(env, "VISIBLE", "1", true) end
  return env
end

local function apply_envelopes(trim_only)
  local tr = get_target()
  if not tr then status = "Select a track first." return end
  local t0, t1 = get_span()
  if not t0 then status = "Make a time selection first." return end
  local sel = {}
  for i = 0, r.CountSelectedTracks(0) - 1 do sel[#sel + 1] = r.GetSelectedTrack(0, i) end
  with_undo(trim_only and "apply trim volume" or "apply envelopes", function()
    r.SetMediaTrackInfo_Value(tr, "I_AUTOMODE", 1) -- read
    local vol = trim_only and get_env(tr, "Trim Volume", 42020) or get_env(tr, "Volume", 40406)
    if vol then
      -- point values are in the envelope's own scaling (fader scaling by default)
      local mode = r.GetEnvelopeScalingMode(vol)
      local top = r.ScaleToEnvelopeMode(mode, 10 ^ (S.peak_db / 20))
      local floor_db = math.min(S.min_db, S.peak_db - 6)
      local low = floor_db <= -59 and 0.0 or r.ScaleToEnvelopeMode(mode, 10 ^ (floor_db / 20))
      local neutral = r.ScaleToEnvelopeMode(mode, 1.0)
      write_env(vol, low, top, low, neutral, t0, t1)
    end
    if not trim_only and (S.pan0 ~= 0 or S.pan1 ~= 0 or r.GetTrackEnvelopeByName(tr, "Pan")) then
      local pan = get_env(tr, "Pan", 40407)
      if pan then -- straight line start -> end, optionally through center across the peak
        r.DeleteEnvelopePointRange(pan, math.max(0, t0 - EDGE - 0.001), t1 + EDGE + 0.001)
        if t0 > 0 then
          r.InsertEnvelopePoint(pan, math.max(0, t0 - EDGE), 0, 0, 0, false, true)
        end
        r.InsertEnvelopePoint(pan, t0, S.pan0, 0, 0, false, true)
        if S.pan_peak == 1 then
          local ps, pe = peak_bounds()
          r.InsertEnvelopePoint(pan, t0 + (t1 - t0) * ps, 0, 0, 0, false, true)
          if pe > ps then r.InsertEnvelopePoint(pan, t0 + (t1 - t0) * pe, 0, 0, 0, false, true) end
        end
        r.InsertEnvelopePoint(pan, t1, S.pan1, 0, 0, false, true)
        r.InsertEnvelopePoint(pan, t1 + EDGE, 0, 0, 0, false, true)
        r.Envelope_SortPoints(pan)
      end
    end
    r.SetOnlyTrackSelected(tr)
    for _, s in ipairs(sel) do if valid(s) then r.SetTrackSelected(s, true) end end
  end)
  status = string.format("%s written over %.2fs on %s.",
    trim_only and "Trim Volume" or "Envelopes", t1 - t0, select(2, r.GetTrackName(tr)))
end

---------------------------------------------------------------------
-- UI
---------------------------------------------------------------------

local W, H = 640, 780
local L = { gutter = 8, canvas_h = 300, info_h = 44, apply_h = 40, pad = 14, edge = 40 }

local THEME_VARS, THEME_COLORS = 0, 0
local function push_theme()
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_WindowPadding(), L.pad, 12)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_FramePadding(), 8, 5)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_ItemSpacing(), L.gutter, 7)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_WindowRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_FrameRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_GrabRounding(), 0)
  THEME_VARS = 6
  local cols = {
    { r.ImGui_Col_WindowBg(), C.WindowBg }, { r.ImGui_Col_PopupBg(), C.ChildBg },
    { r.ImGui_Col_Border(), 0x00000000 }, { r.ImGui_Col_Text(), C.Text },
    { r.ImGui_Col_TextDisabled(), C.TextDim }, { r.ImGui_Col_Button(), C.Button },
    { r.ImGui_Col_ButtonHovered(), C.ButtonHovered }, { r.ImGui_Col_ButtonActive(), C.ButtonActive },
    { r.ImGui_Col_SliderGrab(), C.Accent }, { r.ImGui_Col_FrameBg(), C.FrameBg },
    { r.ImGui_Col_FrameBgHovered(), C.Button }, { r.ImGui_Col_FrameBgActive(), C.ButtonHovered },
  }
  for _, kv in ipairs(cols) do r.ImGui_PushStyleColor(ctx, kv[1], kv[2]) end
  THEME_COLORS = #cols
end

local function pop_theme()
  r.ImGui_PopStyleColor(ctx, THEME_COLORS)
  r.ImGui_PopStyleVar(ctx, THEME_VARS)
end

local drag -- "peak" | "rise" | "fall" | "pan0" | "pan1" while a handle is held
local drag_y0, drag_hold0 -- mouse y / hold value when a peak drag started
local hover_msg = ""

local function save_all() for k in pairs(D) do save(k) end end

local function near(mx, my, x, y, rx, ry) return math.abs(mx - x) < rx and math.abs(my - y) < ry end

-- Diamond = the volume curve mirrored around the midline. Handles on it:
--   dot (peak position / hold), triangles (attack / release curve),
--   amber line ends (pan at the start / end of the span; up = left, down = right).
local function panel_canvas()
  r.ImGui_SeparatorText(ctx, "Whoosh")
  local w = r.ImGui_GetContentRegionAvail(ctx)
  local h = L.canvas_h
  local x0, y0 = r.ImGui_GetCursorScreenPos(ctx)
  r.ImGui_InvisibleButton(ctx, "##canvas", w, h)
  local hovered = r.ImGui_IsItemHovered(ctx)
  local mx, my = r.ImGui_GetMousePos(ctx)
  local down, clicked = r.ImGui_IsMouseDown(ctx, 0), r.ImGui_IsMouseClicked(ctx, 0)
  local dl = r.ImGui_GetWindowDrawList(ctx)
  local ymid = y0 + h / 2
  local pan_r = h / 2 - 12 -- pan travel above/below the midline
  local pan_x0, pan_x1 = x0 + 14, x0 + w - 14
  local pan_y0 = ymid - S.pan0 * pan_r
  local pan_y1 = ymid - S.pan1 * pan_r

  local px = x0 + S.peak * w
  local rx = 8 + S.hold * 80
  local rise_x0 = x0 + L.edge
  local rise_w = math.max(10, (px - rx - 20) - rise_x0)
  local fall_x0 = px + rx + 20
  local fall_w = math.max(10, (x0 + w - L.edge) - fall_x0)

  if not down and drag then drag = nil; save_all() end
  if clicked and hovered and not drag then
    if near(mx, my, pan_x0, pan_y0, 12, 12) then drag = "pan0"
    elseif near(mx, my, pan_x1, pan_y1, 12, 12) then drag = "pan1"
    elseif near(mx, my, px, ymid, rx + 4, 12) then drag = "peak"; drag_y0, drag_hold0 = my, S.hold
    elseif near(mx, my, rise_x0 + (1 - S.attack) / 2 * rise_w, ymid, 12, 12) then drag = "rise"
    elseif near(mx, my, fall_x0 + (S.release + 1) / 2 * fall_w, ymid, 12, 12) then drag = "fall"
    end
  end
  if drag == "peak" then
    S.peak = clamp((mx - x0) / w, 0.01, 0.99)
    S.hold = clamp(drag_hold0 + (drag_y0 - my) / h * 0.5, 0, 0.5)
    px, rx = x0 + S.peak * w, 8 + S.hold * 80
  elseif drag == "rise" then
    S.attack = 1 - 2 * clamp((mx - rise_x0) / rise_w, 0, 1)
  elseif drag == "fall" then
    S.release = 2 * clamp((mx - fall_x0) / fall_w, 0, 1) - 1
  elseif drag == "pan0" or drag == "pan1" then
    local v = clamp((ymid - my) / pan_r, -1, 1)
    if math.abs(v) < 0.06 then v = 0 end
    S[drag] = v
  end
  pan_y0, pan_y1 = ymid - S.pan0 * pan_r, ymid - S.pan1 * pan_r
  local rise_x = rise_x0 + (1 - S.attack) / 2 * rise_w
  local fall_x = fall_x0 + (S.release + 1) / 2 * fall_w
  if drag == "peak" then
    rise_w = math.max(10, (px - rx - 20) - rise_x0)
    fall_x0 = px + rx + 20
    fall_w = math.max(10, (x0 + w - L.edge) - fall_x0)
    rise_x = rise_x0 + (1 - S.attack) / 2 * rise_w
    fall_x = fall_x0 + (S.release + 1) / 2 * fall_w
  end

  -- hover description (reserved pane below, so layout never shifts)
  local active = drag or (hovered and (
    near(mx, my, pan_x0, pan_y0, 12, 12) and "pan0" or near(mx, my, pan_x1, pan_y1, 12, 12) and "pan1"
    or near(mx, my, px, ymid, rx + 4, 12) and "peak" or near(mx, my, rise_x, ymid, 12, 12) and "rise"
    or near(mx, my, fall_x, ymid, 12, 12) and "fall"))
  local function pan_txt(v)
    return v == 0 and "center" or string.format("%.0f%% %s", math.abs(v) * 100, v > 0 and "left" or "right")
  end
  if active == "peak" then
    hover_msg = string.format("Peak at %.0f%%, hold %.0f%%.\nDrag left/right to move the peak, up/down for hold.", S.peak * 100, S.hold * 100)
  elseif active == "rise" then
    hover_msg = "Attack curve.\nLeft = sharp rise, right = gradual rise."
  elseif active == "fall" then
    hover_msg = "Release curve.\nRight = sharp fall, left = gradual fall."
  elseif active == "pan0" then
    hover_msg = "Pan at the start: " .. pan_txt(S.pan0) .. ".\nDrag up = left, down = right. Keep at center to pan from the center."
  elseif active == "pan1" then
    hover_msg = "Pan at the end: " .. pan_txt(S.pan1) .. ".\nDrag up = left, down = right. Keep at center to pan to the center."
  else
    hover_msg = "Dot: peak and hold. Triangles: attack and release.\nAmber line ends: pan at the start and end (up = left, down = right)."
  end

  -- background, midline, L / R hints
  r.ImGui_DrawList_AddRectFilled(dl, x0, y0, x0 + w, y0 + h, C.FrameBg, 0)
  r.ImGui_DrawList_AddLine(dl, x0, ymid, x0 + w, ymid, 0xFFFFFF14)
  r.ImGui_DrawList_AddText(dl, x0 + 6, y0 + 4, C.TextDim, "L")
  r.ImGui_DrawList_AddText(dl, x0 + 6, y0 + h - 18, C.TextDim, "R")

  -- diamond body: top edge = +vol, bottom edge = -vol
  local SEG, half_h = 64, h / 2 - 24
  local top, bot = {}, {}
  for i = 0, SEG do
    local t = i / SEG
    local v = clamp(shape(t, 0, 1, 0), 0, 1)
    top[#top + 1] = x0 + t * w; top[#top + 1] = ymid - v * half_h
    bot[#bot + 1] = x0 + t * w; bot[#bot + 1] = ymid + v * half_h
  end
  for i = 1, SEG do
    local a, b = i * 2 - 1, i * 2
    r.ImGui_DrawList_AddTriangleFilled(dl, top[a], top[b], bot[a], bot[b], top[a + 2], top[b + 2], 0x59BFFF30)
    r.ImGui_DrawList_AddTriangleFilled(dl, top[a + 2], top[b + 2], bot[a], bot[b], bot[a + 2], bot[b + 2], 0x59BFFF30)
  end
  local outline = {}
  for i = 1, #top do outline[#outline + 1] = top[i] end
  for i = #bot - 1, 1, -2 do outline[#outline + 1] = bot[i]; outline[#outline + 1] = bot[i + 1] end
  outline[#outline + 1] = top[1]; outline[#outline + 1] = top[2]
  r.ImGui_DrawList_AddPolyline(dl, r.new_array(outline), 0x59BFFFCC, 0, 2)

  -- pan line through the middle, straight between its two ends
  local pp = { pan_x0, pan_y0 }
  if S.pan_peak == 1 then
    local ps, pe = peak_bounds()
    pp[#pp + 1] = x0 + ps * w; pp[#pp + 1] = ymid
    if pe > ps then pp[#pp + 1] = x0 + pe * w; pp[#pp + 1] = ymid end
  end
  pp[#pp + 1] = pan_x1; pp[#pp + 1] = pan_y1
  local pa = r.new_array(pp)
  r.ImGui_DrawList_AddPolyline(dl, pa, 0xE0A03044, 0, 4)
  r.ImGui_DrawList_AddPolyline(dl, pa, C.Pan, 0, 1.5)
  r.ImGui_DrawList_AddCircleFilled(dl, pan_x0, pan_y0, 6, C.Pan)
  r.ImGui_DrawList_AddCircleFilled(dl, pan_x1, pan_y1, 6, C.Pan)

  -- peak dot + hint triangles
  r.ImGui_DrawList_AddEllipseFilled(dl, px, ymid, rx, 8, 0x2E7FB4FF)
  r.ImGui_DrawList_AddEllipse(dl, px, ymid, rx + 2, 10, C.Accent, 0, 0, 1.5)
  local s, off = 4, 8 + 6
  r.ImGui_DrawList_AddTriangleFilled(dl, px, ymid - off - s, px - s, ymid - off + s, px + s, ymid - off + s, C.Accent)
  r.ImGui_DrawList_AddTriangleFilled(dl, px, ymid + off + s, px - s, ymid + off - s, px + s, ymid + off - s, C.Accent)

  -- attack (<) and release (>) triangles
  local ts = 8
  r.ImGui_DrawList_AddTriangleFilled(dl, rise_x - ts, ymid, rise_x + ts, ymid - ts, rise_x + ts, ymid + ts, 0x2E7FB4FF)
  r.ImGui_DrawList_AddTriangleFilled(dl, rise_x - ts + 3, ymid, rise_x + ts - 3, ymid - ts + 4, rise_x + ts - 3, ymid + ts - 4, C.Accent)
  r.ImGui_DrawList_AddTriangleFilled(dl, fall_x + ts, ymid, fall_x - ts, ymid - ts, fall_x - ts, ymid + ts, 0x2E7FB4FF)
  r.ImGui_DrawList_AddTriangleFilled(dl, fall_x + ts - 3, ymid, fall_x - ts + 3, ymid - ts + 4, fall_x - ts + 3, ymid + ts - 4, C.Accent)
end

local function panel_header(tr, kids, t0, t1)
  r.ImGui_AlignTextToFramePadding(ctx)
  if not tr then
    r.ImGui_TextColored(ctx, C.Warn, "Select a track.")
    return
  end
  local _, name = r.GetTrackName(tr)
  r.ImGui_Text(ctx, "Target: " .. name)
  r.ImGui_SameLine(ctx)
  local span_txt = t0 and string.format("%.2fs", t1 - t0) or "no time selection"
  if #kids > 0 then
    r.ImGui_TextDisabled(ctx, string.format("(%d child tracks, %s)", #kids, span_txt))
  else
    r.ImGui_TextDisabled(ctx, "(" .. span_txt .. ")")
  end
end

local show_opts = false
local function panel_options(kids)
  r.ImGui_SetNextWindowSize(ctx, 460, 350, r.ImGui_Cond_FirstUseEver())
  local vis, o = r.ImGui_Begin(ctx, "Granulator Options##qw", true, r.ImGui_WindowFlags_NoCollapse())
  if vis then
    local dev_w = 120
    local val_w = r.ImGui_GetContentRegionAvail(ctx) - dev_w - L.gutter
    for _, g in ipairs(G) do
      local dk = g[1] .. "_dev"
      r.ImGui_SetNextItemWidth(ctx, val_w)
      local ch, v = r.ImGui_SliderDouble(ctx, "##" .. g[1], S[g[1]], g[3], g[4], g[2] .. "   " .. g[6])
      if r.ImGui_IsItemClicked(ctx, 1) then S[g[1]] = D[g[1]]; save(g[1]) end
      if ch then S[g[1]] = v; save(g[1]) end
      r.ImGui_SameLine(ctx)
      r.ImGui_SetNextItemWidth(ctx, dev_w)
      local chd, vd = r.ImGui_SliderDouble(ctx, "##" .. dk, S[dk], 0, (g[4] - g[3]) * 0.5, "± " .. g[6])
      if r.ImGui_IsItemClicked(ctx, 1) then S[dk] = 0; save(dk) end
      if chd then S[dk] = vd; save(dk) end
    end
    r.ImGui_BeginDisabled(ctx, #kids == 0)
    r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), 0x2E7FB4FF)
    r.ImGui_PushStyleColor(ctx, r.ImGui_Col_ButtonHovered(), 0x3A97D4FF)
    if r.ImGui_Button(ctx, "Apply to Children", -1, L.apply_h) then todo = apply_to_children end
    r.ImGui_PopStyleColor(ctx, 2)
    r.ImGui_EndDisabled(ctx)
    r.ImGui_TextDisabled(ctx, "Right-click any slider to reset. ± randomizes each child on apply/add.")
    r.ImGui_End(ctx)
  end
  if not o then show_opts = false end
end

local function loop()
  push_theme()
  r.ImGui_SetNextWindowSize(ctx, W, H, r.ImGui_Cond_FirstUseEver())
  r.ImGui_SetNextWindowSizeConstraints(ctx, 480, 600, 4000, 4000)
  local vis, open = r.ImGui_Begin(ctx, "QikWhoosh v2.2.0", true, r.ImGui_WindowFlags_NoCollapse())
  local tr, kids = get_target()
  local t0, t1 = get_span()
  if vis then
    panel_header(tr, kids, t0, t1)
    local bw = (r.ImGui_GetContentRegionAvail(ctx) - 8) / 2
    r.ImGui_BeginDisabled(ctx, #kids == 0)
    if r.ImGui_Button(ctx, "Add Granulator to Children", bw, 0) then todo = add_granulators end
    r.ImGui_EndDisabled(ctx)
    r.ImGui_SameLine(ctx)
    if r.ImGui_Button(ctx, "Granulator Options...", -1, 0) then show_opts = not show_opts end

    panel_canvas()

    -- reserved-height description pane
    local y = r.ImGui_GetCursorPosY(ctx)
    r.ImGui_TextDisabled(ctx, hover_msg)
    r.ImGui_SetCursorPosY(ctx, y + L.info_h)

    r.ImGui_SeparatorText(ctx, "Volume")
    for _, sl in ipairs({ { "peak_db", -24, 6, "Peak    %.1f dB" }, { "min_db", -60, -6, "Floor   %.0f dB" } }) do
      r.ImGui_SetNextItemWidth(ctx, -1)
      local ch, v = r.ImGui_SliderDouble(ctx, "##" .. sl[1], S[sl[1]], sl[2], sl[3], sl[4])
      if r.ImGui_IsItemClicked(ctx, 1) then S[sl[1]] = D[sl[1]]; save(sl[1]) end
      if ch then S[sl[1]] = v; save(sl[1]) end
    end

    r.ImGui_SeparatorText(ctx, "Pan")
    local on = S.pan_peak == 1
    if on then r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), 0x2E7FB4FF) end
    if r.ImGui_Button(ctx, "Pass through center at the peak", -1, 0) then S.pan_peak = on and 0 or 1; save("pan_peak") end
    if on then r.ImGui_PopStyleColor(ctx) end

    r.ImGui_BeginDisabled(ctx, not tr or not t0)
    local aw = (r.ImGui_GetContentRegionAvail(ctx) - L.gutter) / 2
    r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), 0x2E7FB4FF)
    r.ImGui_PushStyleColor(ctx, r.ImGui_Col_ButtonHovered(), 0x3A97D4FF)
    if r.ImGui_Button(ctx, "Apply Envelopes", aw, L.apply_h) then todo = function() apply_envelopes(false) end end
    r.ImGui_PopStyleColor(ctx, 2)
    r.ImGui_SameLine(ctx)
    if r.ImGui_Button(ctx, "Apply Trim Only", -1, L.apply_h) then todo = function() apply_envelopes(true) end end
    r.ImGui_EndDisabled(ctx)
    if status ~= "" then r.ImGui_TextWrapped(ctx, status) end

    if r.ImGui_IsWindowFocused(ctx) and not r.ImGui_IsAnyItemActive(ctx)
        and r.ImGui_IsKeyPressed(ctx, r.ImGui_Key_Escape()) then open = false end
    r.ImGui_End(ctx)
  end
  if show_opts then panel_options(kids) end
  pop_theme()

  if todo then local f = todo; todo = nil; f() end
  if open then r.defer(loop) end
end

r.defer(loop)
