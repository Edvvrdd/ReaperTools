-- @description QikWhoosh
-- @author Ed
-- @version 2.0.0
-- @provides [main] .
-- [effect] SoundDesignTools/QikWhoosh.jsfx
-- @about
--   # QikWhoosh — Whoosh Envelopes + Granulator
--
--   Select a folder track. QikWhoosh writes a Volume and a Pan envelope on it
--   (over the time selection, or the span of the items in its child tracks)
--   and can add the QikWhoosh Granulator JSFX to every child track.
--
--   Workflow: drop sounds on the child tracks, click "Add Granulator to
--   Children", shape the curve, click "Apply Envelopes", then render.
--
--   Requires ReaImGui.
-- @changelog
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

-- peak/hold: 0..1 of the span; attack/release: -1..1 curve tension;
-- min_db: volume floor; pan: -1 (L->R sweep) .. +1 (R->L sweep)
local D = { peak = 0.5, hold = 0, attack = 0.5, release = 0.5, min_db = -30, pan = 0 }
local S = {}
for k, v in pairs(D) do S[k] = tonumber(r.GetExtState(SECTION, "v2_" .. k)) or v end

local ctx = r.ImGui_CreateContext("QikWhoosh")
local status = ""
local todo -- deferred action (never mutate the project mid-draw)

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function valid(tr) return tr and r.ValidatePtr2(0, tr, "MediaTrack*") end
local function save(k) r.SetExtState(SECTION, "v2_" .. k, tostring(S[k]), true) end

---------------------------------------------------------------------
-- Project helpers
---------------------------------------------------------------------

-- Selected folder track and its leaf (non-folder) descendants.
local function get_target()
  local tr = r.GetSelectedTrack(0, 0)
  if not tr or r.GetMediaTrackInfo_Value(tr, "I_FOLDERDEPTH") ~= 1 then return nil, {} end
  local leaves, depth = {}, 1
  local i, n = r.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER"), r.CountTracks(0)
  while i < n and depth > 0 do
    local c = r.GetTrack(0, i)
    local d = r.GetMediaTrackInfo_Value(c, "I_FOLDERDEPTH")
    if d <= 0 then leaves[#leaves + 1] = c end
    depth = depth + d
    i = i + 1
  end
  return tr, leaves
end

-- Time selection, else the span of the items on the leaf tracks.
local function get_span(leaves)
  local s, e = r.GetSet_LoopTimeRange(false, false, 0, 0, false)
  if e > s then return s, e end
  s, e = math.huge, -math.huge
  for _, tr in ipairs(leaves) do
    for j = 0, r.CountTrackMediaItems(tr) - 1 do
      local it = r.GetTrackMediaItem(tr, j)
      local p = r.GetMediaItemInfo_Value(it, "D_POSITION")
      s = math.min(s, p)
      e = math.max(e, p + r.GetMediaItemInfo_Value(it, "D_LENGTH"))
    end
  end
  if e > s then return s, e end
end

local function with_undo(label, fn)
  r.Undo_BeginBlock()
  r.PreventUIRefresh(1)
  fn()
  r.PreventUIRefresh(-1)
  r.TrackList_AdjustWindows(false)
  r.UpdateArrange()
  r.Undo_EndBlock("QikWhoosh: " .. label, -1)
end

local function has_granulator(tr)
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    local _, name = r.TrackFX_GetFXName(tr, i, "")
    if name:lower():find(FX_KEY, 1, true) then return true end
  end
end

local function add_granulators()
  local parent, leaves = get_target()
  if not parent then status = "Select a folder track first." return end
  local added = 0
  with_undo("add granulator", function()
    for _, tr in ipairs(leaves) do
      if not has_granulator(tr) then
        local fx = r.TrackFX_AddByName(tr, FX_NAME, false, -1)
        if fx < 0 then fx = r.TrackFX_AddByName(tr, "QikWhoosh.jsfx", false, -1) end
        if fx < 0 then status = "QikWhoosh.jsfx not found. Install it with ReaPack and relaunch." return end
        added = added + 1
      end
    end
  end)
  status = string.format("Granulator added to %d of %d child tracks.", added, #leaves)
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

local function write_env(env, v_floor, v_peak, v_end, t0, t1)
  r.DeleteEnvelopePointRange(env, t0 - 0.001, t1 + 0.001)
  local ps, pe = peak_bounds()
  local ts, te = t0 + (t1 - t0) * ps, t0 + (t1 - t0) * pe
  r.InsertEnvelopePoint(env, t0, v_floor, 5, -S.attack, false, true)
  if te - ts > 0.001 then
    r.InsertEnvelopePoint(env, ts, v_peak, 0, 0, false, true)
    r.InsertEnvelopePoint(env, te, v_peak, 5, S.release, false, true)
  else
    r.InsertEnvelopePoint(env, ts, v_peak, 5, S.release, false, true)
  end
  r.InsertEnvelopePoint(env, t1, v_end, 5, 0, false, true)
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

local function apply_envelopes()
  local parent, leaves = get_target()
  if not parent then status = "Select a folder track first." return end
  local t0, t1 = get_span(leaves)
  if not t0 then status = "Make a time selection, or put items on the child tracks." return end
  local sel = {}
  for i = 0, r.CountSelectedTracks(0) - 1 do sel[#sel + 1] = r.GetSelectedTrack(0, i) end
  with_undo("apply envelopes", function()
    r.SetMediaTrackInfo_Value(parent, "I_AUTOMODE", 1) -- read
    local vol = get_env(parent, "Volume", 40406)
    if vol then
      -- point values are in the envelope's own scaling (fader scaling by default)
      local mode = r.GetEnvelopeScalingMode(vol)
      local top = r.ScaleToEnvelopeMode(mode, 1.0)
      local low = S.min_db <= -59 and 0.0 or r.ScaleToEnvelopeMode(mode, 10 ^ (S.min_db / 20))
      write_env(vol, low, top, low, t0, t1)
    end
    local pan = get_env(parent, "Pan", 40407)
    if pan then
      -- REAPER's pan envelope is mirrored: start value has the sign of the knob
      local a, sign = math.abs(S.pan), S.pan < 0 and 1 or -1
      write_env(pan, a * sign, 0, -a * sign, t0, t1)
    end
    r.SetOnlyTrackSelected(parent)
    for _, tr in ipairs(sel) do if valid(tr) then r.SetTrackSelected(tr, true) end end
  end)
  status = string.format("Envelopes written over %.2fs on %s.", t1 - t0, select(2, r.GetTrackName(parent)))
end

---------------------------------------------------------------------
-- UI
---------------------------------------------------------------------

local W, H = 620, 640
local L = { gutter = 8, vol_h = 150, pan_h = 60, apply_h = 40 }

local THEME_VARS, THEME_COLORS = 0, 0
local function push_theme()
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_WindowPadding(), 14, 12)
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

-- full-width slider, label inside the format; right-click resets
local function slider(key, label, lo, hi, scale, fmt)
  r.ImGui_SetNextItemWidth(ctx, -1)
  local ch, v = r.ImGui_SliderDouble(ctx, "##" .. key, S[key] * scale, lo, hi, label .. "   " .. fmt)
  if r.ImGui_IsItemClicked(ctx, 1) then S[key] = D[key]; save(key) return end
  if ch then S[key] = v / scale; save(key) end
end

local function curve_line(dl, x0, y0, w, h, fn, col)
  local px, py
  for i = 0, 100 do
    local t = i / 100
    local x, y = x0 + t * w, y0 + h - clamp(fn(t), 0, 1) * h
    if px then r.ImGui_DrawList_AddLine(dl, px, py, x, y, col, 2) end
    px, py = x, y
  end
end

-- Volume curve on top, pan sweep below. Drag anywhere on it to move the peak.
local function panel_plot()
  r.ImGui_SeparatorText(ctx, "Curve (drag to move the peak)")
  local w = r.ImGui_GetContentRegionAvail(ctx)
  local x0, y0 = r.ImGui_GetCursorScreenPos(ctx)
  local total = L.vol_h + L.gutter + L.pan_h
  r.ImGui_InvisibleButton(ctx, "##plot", w, total)
  if r.ImGui_IsItemActive(ctx) then
    local mx = r.ImGui_GetMousePos(ctx)
    S.peak = clamp((mx - x0) / w, 0, 1); save("peak")
  end
  local dl = r.ImGui_GetWindowDrawList(ctx)
  local py0 = y0 + L.vol_h + L.gutter
  r.ImGui_DrawList_AddRectFilled(dl, x0, y0, x0 + w, y0 + L.vol_h, C.FrameBg, 0)
  r.ImGui_DrawList_AddRectFilled(dl, x0, py0, x0 + w, py0 + L.pan_h, C.FrameBg, 0)
  local ps, pe = peak_bounds()
  r.ImGui_DrawList_AddRectFilled(dl, x0 + ps * w, y0, x0 + math.max(pe, ps + 0.003) * w, y0 + total, 0xFFFFFF10, 0)
  r.ImGui_DrawList_AddLine(dl, x0 + S.peak * w, y0, x0 + S.peak * w, y0 + total, C.TextDim)
  r.ImGui_DrawList_AddLine(dl, x0, py0 + L.pan_h / 2, x0 + w, py0 + L.pan_h / 2, 0xFFFFFF18)
  r.ImGui_DrawList_AddText(dl, x0 + 4, y0 + 2, C.TextDim, string.format("Volume (floor %.0f dB)", S.min_db))
  r.ImGui_DrawList_AddText(dl, x0 + 4, py0 + 2, C.TextDim, "Pan  L")
  r.ImGui_DrawList_AddText(dl, x0 + 4, py0 + L.pan_h - 16, C.TextDim, "R")
  curve_line(dl, x0, y0, w, L.vol_h, function(t) return shape(t, 0, 1, 0) end, C.Accent)
  local a, sign = math.abs(S.pan), S.pan < 0 and 1 or -1
  curve_line(dl, x0, py0, w, L.pan_h, function(t) return 0.5 + 0.5 * shape(t, a * sign, 0, -a * sign) end, C.Pan)
end

local function panel_header()
  local parent, leaves = get_target()
  r.ImGui_AlignTextToFramePadding(ctx)
  if not parent then
    r.ImGui_TextColored(ctx, C.Warn, "Select a folder track.")
    return
  end
  local _, name = r.GetTrackName(parent)
  local t0, t1 = get_span(leaves)
  r.ImGui_Text(ctx, "Target: " .. name)
  r.ImGui_SameLine(ctx)
  r.ImGui_TextDisabled(ctx, string.format("(%d child tracks, %s)", #leaves,
    t0 and string.format("%.2fs", t1 - t0) or "no time selection / items"))
end

local function loop()
  push_theme()
  r.ImGui_SetNextWindowSize(ctx, W, H, r.ImGui_Cond_FirstUseEver())
  r.ImGui_SetNextWindowSizeConstraints(ctx, 480, 520, 4000, 4000)
  local vis, open = r.ImGui_Begin(ctx, "QikWhoosh v2.0.0", true, r.ImGui_WindowFlags_NoCollapse())
  if vis then
    panel_header()
    local bw = r.ImGui_GetContentRegionAvail(ctx)
    if r.ImGui_Button(ctx, "Add Granulator to Children", bw, 0) then todo = add_granulators end

    panel_plot()

    r.ImGui_SeparatorText(ctx, "Shape")
    slider("peak", "Peak Position", 0, 100, 100, "%.0f%%")
    slider("hold", "Hold", 0, 100, 100, "%.0f%%")
    slider("attack", "Attack Curve", -100, 100, 100, "%.0f%%")
    slider("release", "Release Curve", -100, 100, 100, "%.0f%%")
    slider("min_db", "Volume Floor", -60, -6, 1, "%.0f dB")
    slider("pan", "Pan Sweep (- = L to R, + = R to L)", -100, 100, 100, "%.0f%%")

    r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), 0x2E7FB4FF)
    r.ImGui_PushStyleColor(ctx, r.ImGui_Col_ButtonHovered(), 0x3A97D4FF)
    if r.ImGui_Button(ctx, "Apply Envelopes", -1, L.apply_h) then todo = apply_envelopes end
    r.ImGui_PopStyleColor(ctx, 2)
    if status ~= "" then r.ImGui_TextWrapped(ctx, status) end

    if r.ImGui_IsWindowFocused(ctx) and not r.ImGui_IsAnyItemActive(ctx)
        and r.ImGui_IsKeyPressed(ctx, r.ImGui_Key_Escape()) then open = false end
    r.ImGui_End(ctx)
  end
  pop_theme()

  if todo then local f = todo; todo = nil; f() end
  if open then r.defer(loop) end
end

r.defer(loop)
