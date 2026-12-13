-- @description ReaBlender
-- @author Ed
-- @version 2.0.1
-- @provides [main] .
-- [effect] SoundDesignTools/ReaBlenderFilter.jsfx
-- @about
--   # ReaBlender — Multiband Rig Manager
--
--   Select a track and run the script: it becomes the rig parent, with one
--   filter band folder per band and three empty sample-bucket tracks inside
--   each band. Each band folder carries a ReaBlender Filter (LP / BP / HP),
--   so it filters the sum of its buckets.
--
--   - Folder tree: add / delete / rename / reorder bands, bucket counter
--     (+ / -), mute, solo, select. Live level bar per band.
--   - Crossovers: frequency + overlap per crossover; one edit
--     updates both neighbouring bands. Up to 6 bands.
--   - Visualizer: pick any installed FX; it is added as the last FX on the
--     parent track so you can see the result of the whole rig.
--
--   Requires ReaImGui. Visualizer picker needs REAPER 7+.
-- @changelog
--   v2.0.1
--   - Added undo blocks/state changes for mute, solo, rename, band gain, and crossover/overlap edits and resets.
--   - Sync crossover sliders with project state after undo/redo; wrap undo blocks in pcall.
--   v2.0.0
--   - Multiband rig manager: bands + sample buckets on the selected track,
--     linked crossover frequency/overlap, filter response plot, per-band
--     level, bucket counters, visualizer picker, tear down on close.
--   - Whoosh generation lives in QikWhoosh; this release replaces the old suite.

local r = reaper

if not r.ImGui_CreateContext then
  r.ShowMessageBox("ReaBlender requires the ReaImGui extension.", "ReaImGui not found", 0)
  return
end

---------------------------------------------------------------------
-- Constants
---------------------------------------------------------------------

local MAX_BANDS, MIN_BANDS, DEF_BUCKETS = 6, 2, 3
local DEF_NAMES = { "Sub", "Low-Mid", "High-Mid", "Air" }
local DEF_XF    = { 150, 2000, 8000 }

local SECTION    = "ReaBlender"
local EXT_PARENT = "P_EXT:RB_PARENT" -- "1" on the rig parent
local EXT_OUTER  = "P_EXT:RB_OUTER"  -- folder depth the parent had before the rig
local EXT_XF     = "P_EXT:RB_XF"     -- crossover frequencies, csv (Hz)
local EXT_XW     = "P_EXT:RB_XW"     -- crossover widths, csv (0..1)
local EXT_VIS    = "P_EXT:RB_VIS"    -- GUID of the visualizer FX on the parent

-- ReaBlenderFilter.jsfx parameter indices (0-based, fixed; see AGENTS.md)
local P_TYPE, P_LOW_HZ, P_LOW_Q, P_HIGH_HZ, P_HIGH_Q, P_GAIN = 0, 1, 2, 3, 4, 5

-- ReaperTools palette, 0xRRGGBBAA
local C = {
  WindowBg = 0x1C1C21FF, ChildBg = 0x292930FF, FrameBg = 0x17171BFF,
  Button = 0x3D4757FF, ButtonHovered = 0x4A5566FF, ButtonActive = 0x2E7FB4FF,
  Accent = 0x59BFFFFF, Text = 0xB3B3BFFF, TextDim = 0x6E6E7AFF,
  Warn = 0xE0A030FF, Clip = 0xE05050FF,
}

---------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------

local function get_ext(tr, key)
  local _, v = r.GetSetMediaTrackInfo_String(tr, key, "", false)
  return v
end

local function set_ext(tr, key, val) r.GetSetMediaTrackInfo_String(tr, key, val, true) end

local function valid(tr) return tr and r.ValidatePtr2(0, tr, "MediaTrack*") end
local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function track_idx(tr) return r.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER") - 1 end
local function track_name(tr) local _, n = r.GetTrackName(tr) return n end

local function strip(s) return (s:lower():gsub("[^%w]", "")) end
-- the description of THIS filter; the old "ReaBlender Filter Band" must not match
local FILTER_KEY = strip("ReaBlender Filter (LP / BP / HP")

local function csv_nums(s)
  local t = {}
  for v in s:gmatch("[^,]+") do t[#t + 1] = tonumber(v) end
  return t
end


---------------------------------------------------------------------
-- State
---------------------------------------------------------------------

local ctx = r.ImGui_CreateContext("ReaBlender")
local parent, parent_guid
local rig                      -- last scan(parent)
local xf, xw = {}, {}          -- crossover freq (Hz) / overlap (0..1)
-- Q 0.7071 = Butterworth sections (LR4, flat-summing). Overlap 0..1 moves the two
-- edges of crossover k apart by up to 1 octave each: band k's top edge goes up,
-- band k+1's bottom edge goes down.
local Q = 0.7071
local function hi_edge(k) return clamp(xf[k] * 2 ^ xw[k], 20, 20000) end
local function lo_edge(k) return clamp(xf[k] / 2 ^ xw[k], 20, 20000) end
local status = ""
local last_sig
local levels = {}              -- smoothed dB per band track
local fx_list, vis_pick, vis_filter = nil, r.GetExtState(SECTION, "vis_pick"), ""
local rename = { tr = nil, buf = "", open = false }
local todo                     -- deferred structural action (never mutate mid-draw)
local quit                     -- stop the loop (set by tear_down or the close prompt)
local close_ask                 -- window X / Esc pressed: ask keep vs tear down

---------------------------------------------------------------------
-- Rig model. Structure comes from folder depth under the parent:
--   level 1 = band, level 2 = bucket (deeper tracks belong to their bucket)
---------------------------------------------------------------------

local function scan(p)
  local m = { parent = p, bands = {}, last = track_idx(p) }
  if r.GetMediaTrackInfo_Value(p, "I_FOLDERDEPTH") ~= 1 then return m end
  local level, i, n = 1, track_idx(p) + 1, r.CountTracks(0)
  while i < n and level > 0 do
    local tr = r.GetTrack(0, i)
    if level == 1 then
      m.bands[#m.bands + 1] = { tr = tr, buckets = {} }
    elseif level == 2 then
      local b = m.bands[#m.bands]
      b.buckets[#b.buckets + 1] = tr
    end
    level = level + r.GetMediaTrackInfo_Value(tr, "I_FOLDERDEPTH")
    i = i + 1
  end
  m.last = i - 1
  return m
end

-- Write folder depths from the model (project order must already match it).
-- The last rig track also closes the parent plus whatever the parent closed before.
local function apply_depths(m, outer)
  r.SetMediaTrackInfo_Value(m.parent, "I_FOLDERDEPTH", 1)
  for bi, b in ipairs(m.bands) do
    local last_band, nb = bi == #m.bands, #b.buckets
    local bd = 0
    if nb > 0 then bd = 1 elseif last_band then bd = outer - 1 end
    r.SetMediaTrackInfo_Value(b.tr, "I_FOLDERDEPTH", bd)
    for k, bt in ipairs(b.buckets) do
      local d = 0
      if k == nb then d = last_band and (outer - 2) or -1 end
      r.SetMediaTrackInfo_Value(bt, "I_FOLDERDEPTH", d)
    end
  end
end

local function outer_depth() return tonumber(get_ext(parent, EXT_OUTER)) or 0 end

local function new_track(idx, name)
  r.InsertTrackAtIndex(idx, false)
  local tr = r.GetTrack(0, idx)
  r.GetSetMediaTrackInfo_String(tr, "P_NAME", name, true)
  return tr
end

local function band_name(i, n)
  return "[" .. ((n == #DEF_NAMES and DEF_NAMES[i]) or ("Band " .. i)) .. "]"
end

local function sig_of(m)
  local t = { #m.bands }
  for _, b in ipairs(m.bands) do
    t[#t + 1] = r.GetTrackGUID(b.tr) .. #b.buckets
  end
  return table.concat(t, "|")
end

local function item_count(trs)
  local n = 0
  for _, tr in ipairs(trs) do n = n + r.CountTrackMediaItems(tr) end
  return n
end

---------------------------------------------------------------------
-- Crossovers and filter FX
---------------------------------------------------------------------

local function save_xover()
  local f, w = {}, {}
  for i = 1, #xf do f[i] = string.format("%.3f", xf[i]); w[i] = string.format("%.4f", xw[i]) end
  set_ext(parent, EXT_XF, table.concat(f, ","))
  set_ext(parent, EXT_XW, table.concat(w, ","))
end

-- keep exactly nbands-1 crossovers, ordered and in range
local function fit_xover(nbands)
  while #xf < nbands - 1 do
    local last = xf[#xf] or 500
    xf[#xf + 1] = math.min(20000, math.sqrt(last * 20000))
    xw[#xw + 1] = 0
  end
  while #xf > nbands - 1 do xf[#xf] = nil; xw[#xw] = nil end
  for i = 1, #xf do
    xf[i] = clamp(xf[i], (xf[i - 1] or 20), 20000)
    xw[i] = clamp(xw[i] or 0, 0, 1)
  end
end

local function load_xover(nbands)
  xf, xw = csv_nums(get_ext(parent, EXT_XF)), csv_nums(get_ext(parent, EXT_XW))
  if #xf == 0 then for i = 1, nbands - 1 do xf[i] = DEF_XF[i] or 8000 end end
  fit_xover(nbands)
  save_xover()
end

local function find_fx(tr)
  for i = 0, r.TrackFX_GetCount(tr) - 1 do
    local _, name = r.TrackFX_GetFXName(tr, i, "")
    if strip(name):find(FILTER_KEY, 1, true) then return i end
  end
  return -1
end

local function ensure_fx(tr)
  local fx = find_fx(tr)
  if fx < 0 then fx = r.TrackFX_AddByName(tr, "ReaBlenderFilter", false, -1) end
  if fx < 0 then fx = r.TrackFX_AddByName(tr, "ReaBlenderFilter.jsfx", false, -1) end
  return fx
end

-- TrackFX_SetParam takes NATIVE values (Hz, dB, 0/1/2), not 0..1
local function set_param(tr, fx, idx, val)
  if math.abs(r.TrackFX_GetParam(tr, fx, idx) - val) > 0.0005 then r.TrackFX_SetParam(tr, fx, idx, val) end
end

-- Push crossover state into every band filter (band i sits between crossovers i-1 and i).
local function sync(m)
  local n = #m.bands
  fit_xover(n)
  for i, b in ipairs(m.bands) do
    local fx = ensure_fx(b.tr)
    if fx < 0 then
      status = "ReaBlenderFilter.jsfx not found. Install it with ReaPack and relaunch."
      return
    end
    set_param(b.tr, fx, P_TYPE, i == 1 and 0 or (i == n and 2 or 1))
    set_param(b.tr, fx, P_LOW_HZ, i > 1 and lo_edge(i - 1) or 20)
    set_param(b.tr, fx, P_LOW_Q, Q)
    set_param(b.tr, fx, P_HIGH_HZ, i < n and hi_edge(i) or 20000)
    set_param(b.tr, fx, P_HIGH_Q, Q)
  end
end

---------------------------------------------------------------------
-- Structural actions (all undoable)
---------------------------------------------------------------------

local function with_undo(label, fn)
  r.Undo_BeginBlock()
  r.PreventUIRefresh(1)
  local ok, err = pcall(fn)
  r.PreventUIRefresh(-1)
  r.TrackList_AdjustWindows(false)
  r.UpdateArrange()
  r.Undo_EndBlock("ReaBlender: " .. label, -1)
  if not ok then error(err, 0) end
end

local function create_rig(p)
  local d0 = r.GetMediaTrackInfo_Value(p, "I_FOLDERDEPTH")
  if d0 > 0 then
    r.ShowMessageBox("Select a track that is not already a folder.", "ReaBlender", 0)
    return false
  end
  parent = p
  with_undo("create rig", function()
    local m, idx, nb = { parent = p, bands = {} }, track_idx(p) + 1, #DEF_NAMES
    for bi = 1, nb do
      local b = { tr = new_track(idx, band_name(bi, nb)), buckets = {} }
      idx = idx + 1
      for k = 1, DEF_BUCKETS do
        b.buckets[k] = new_track(idx, "Bucket " .. k)
        idx = idx + 1
      end
      m.bands[bi] = b
    end
    set_ext(p, EXT_PARENT, "1")
    set_ext(p, EXT_OUTER, tostring(d0))
    apply_depths(m, d0)
    xf, xw = {}, {}
    load_xover(nb)
    sync(m)
  end)
  return true
end

local function add_band()
  with_undo("add band", function()
    local m = scan(parent)
    local n = #m.bands + 1
    if n > MAX_BANDS then return end
    local idx = m.last + 1
    local b = { tr = new_track(idx, "[Band " .. n .. "]"), buckets = {} }
    for k = 1, DEF_BUCKETS do b.buckets[k] = new_track(idx + k, "Bucket " .. k) end
    m.bands[n] = b
    apply_depths(m, outer_depth())
    fit_xover(n)
    save_xover()
    sync(m)
  end)
end

local function delete_band(bi)
  local m = scan(parent)
  if #m.bands <= MIN_BANDS then return end
  local b = m.bands[bi]
  local trs = { b.tr, table.unpack(b.buckets) }
  if item_count(trs) > 0 and r.ShowMessageBox("This band has media items. Delete it anyway?", "ReaBlender", 4) ~= 6 then return end
  with_undo("delete band", function()
    for i = #trs, 1, -1 do r.DeleteTrack(trs[i]) end
    table.remove(m.bands, bi)
    table.remove(xf, math.min(bi, #xf)); table.remove(xw, math.min(bi, #xw))
    apply_depths(m, outer_depth())
    save_xover()
    sync(m)
  end)
end

local function move_band(bi, dir)
  local m = scan(parent)
  local to = bi + dir
  if to < 1 or to > #m.bands then return end
  with_undo("move band", function()
    local sel = {}
    for i = 0, r.CountSelectedTracks(0) - 1 do sel[#sel + 1] = r.GetSelectedTrack(0, i) end
    r.SetOnlyTrackSelected(m.bands[bi].tr)
    for _, bt in ipairs(m.bands[bi].buckets) do r.SetTrackSelected(bt, true) end
    local before
    if dir < 0 then before = track_idx(m.bands[to].tr)
    elseif m.bands[to + 1] then before = track_idx(m.bands[to + 1].tr)
    else before = m.last + 1 end
    r.ReorderSelectedTracks(before, 0)
    m.bands[bi], m.bands[to] = m.bands[to], m.bands[bi]
    apply_depths(m, outer_depth())
    r.SetOnlyTrackSelected(sel[1] or m.bands[to].tr)
    for i = 2, #sel do r.SetTrackSelected(sel[i], true) end
    sync(m)
  end)
end

local function add_bucket(bi)
  with_undo("add bucket", function()
    local m = scan(parent)
    local b = m.bands[bi]
    local prev = b.buckets[#b.buckets] or b.tr
    b.buckets[#b.buckets + 1] = new_track(track_idx(prev) + 1, "Bucket " .. (#b.buckets + 1))
    apply_depths(m, outer_depth())
  end)
end

local function delete_bucket(bi) -- removes the band's last bucket
  local m = scan(parent)
  local ki = #m.bands[bi].buckets
  local bt = m.bands[bi].buckets[ki]
  if not bt then return end
  if r.CountTrackMediaItems(bt) > 0 and r.ShowMessageBox("This bucket has media items. Delete it anyway?", "ReaBlender", 4) ~= 6 then return end
  with_undo("delete bucket", function()
    r.DeleteTrack(bt)
    table.remove(m.bands[bi].buckets, ki)
    apply_depths(m, outer_depth())
  end)
end

---------------------------------------------------------------------
-- Visualizer picker (any installed FX, added last on the parent)
---------------------------------------------------------------------

local function load_fx_list()
  fx_list = {}
  if not r.EnumInstalledFX then return end -- REAPER 7+
  local i = 0
  while true do
    local ok, name = r.EnumInstalledFX(i)
    if not ok then break end
    fx_list[#fx_list + 1] = name
    i = i + 1
  end
end

local function find_vis()
  local g = get_ext(parent, EXT_VIS)
  if g == "" then return -1 end
  for i = 0, r.TrackFX_GetCount(parent) - 1 do
    if r.TrackFX_GetFXGUID(parent, i) == g then return i end
  end
  return -1
end

local function add_vis()
  with_undo("add visualizer", function()
    local fx = r.TrackFX_AddByName(parent, vis_pick, false, -1)
    if fx < 0 then status = "Could not add " .. vis_pick return end
    set_ext(parent, EXT_VIS, r.TrackFX_GetFXGUID(parent, fx))
    r.TrackFX_Show(parent, fx, 3)
  end)
end

local function remove_vis()
  local fx = find_vis()
  with_undo("remove visualizer", function()
    if fx >= 0 then r.TrackFX_Delete(parent, fx) end
    set_ext(parent, EXT_VIS, "")
  end)
end

local function tear_down()
  local m = scan(parent)
  local trs = {}
  for _, b in ipairs(m.bands) do
    trs[#trs + 1] = b.tr
    for _, bt in ipairs(b.buckets) do trs[#trs + 1] = bt end
  end
  local items = item_count(trs)
  local msg = string.format("Delete %d band/bucket tracks%s and restore the parent track?", #trs,
    items > 0 and (" including " .. items .. " media items") or "")
  if r.ShowMessageBox(msg, "ReaBlender: tear down rig", 4) ~= 6 then return end
  with_undo("tear down rig", function()
    local vf = find_vis()
    if vf >= 0 then r.TrackFX_Delete(parent, vf) end
    for i = #trs, 1, -1 do r.DeleteTrack(trs[i]) end
    r.SetMediaTrackInfo_Value(parent, "I_FOLDERDEPTH", outer_depth())
    for _, k in ipairs({ EXT_PARENT, EXT_OUTER, EXT_XF, EXT_XW, EXT_VIS }) do set_ext(parent, k, "") end
  end)
  quit = true
end

---------------------------------------------------------------------
-- UI
---------------------------------------------------------------------

local W, H = 640, 760
local L = { gutter = 8, level_w = 150, gain_w = 120, ms_w = 26, footer_h = 96, resp_h = 130 }

local THEME_VARS, THEME_COLORS = 0, 0
local function push_theme()
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_WindowPadding(), 10, 8)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_FramePadding(), 6, 4)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_ItemSpacing(), L.gutter, 7)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_WindowRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_FrameRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_GrabRounding(), 0)
  THEME_VARS = 6
  local cols = {
    { r.ImGui_Col_WindowBg(), C.WindowBg }, { r.ImGui_Col_ChildBg(), C.ChildBg },
    { r.ImGui_Col_PopupBg(), C.ChildBg }, { r.ImGui_Col_Border(), 0x00000000 },
    { r.ImGui_Col_Text(), C.Text }, { r.ImGui_Col_TextDisabled(), C.TextDim },
    { r.ImGui_Col_Button(), C.Button }, { r.ImGui_Col_ButtonHovered(), C.ButtonHovered },
    { r.ImGui_Col_ButtonActive(), C.ButtonActive }, { r.ImGui_Col_SliderGrab(), C.Accent },
    { r.ImGui_Col_FrameBg(), C.FrameBg }, { r.ImGui_Col_FrameBgHovered(), C.Button },
    { r.ImGui_Col_FrameBgActive(), C.ButtonHovered }, { r.ImGui_Col_Header(), C.Button },
    { r.ImGui_Col_HeaderHovered(), C.ButtonHovered }, { r.ImGui_Col_HeaderActive(), C.ButtonActive },
    { r.ImGui_Col_TableRowBgAlt(), 0xFFFFFF08 },
  }
  for _, kv in ipairs(cols) do r.ImGui_PushStyleColor(ctx, kv[1], kv[2]) end
  THEME_COLORS = #cols
end

local function pop_theme()
  r.ImGui_PopStyleColor(ctx, THEME_COLORS)
  r.ImGui_PopStyleVar(ctx, THEME_VARS)
end

-- Live peak bar for a track, -60..+6 dB, 40 dB/s fall.
local function level_bar(tr, w)
  local pk = math.max(r.Track_GetPeakInfo(tr, 0), r.Track_GetPeakInfo(tr, 1))
  local db = pk > 1e-5 and 20 * math.log(pk, 10) or -100
  db = math.max(db, (levels[tr] or -100) - 40 * r.ImGui_GetDeltaTime(ctx))
  levels[tr] = db
  local h = r.ImGui_GetTextLineHeight(ctx)
  local x, y = r.ImGui_GetCursorScreenPos(ctx)
  local dl = r.ImGui_GetWindowDrawList(ctx)
  r.ImGui_DrawList_AddRectFilled(dl, x, y, x + w, y + h, C.FrameBg, 0)
  local col = db > 0 and C.Clip or (db > -6 and C.Warn or C.Accent)
  local fill = clamp((db + 60) / 66, 0, 1) * w
  if fill > 0 then r.ImGui_DrawList_AddRectFilled(dl, x, y, x + fill, y + h, col, 0) end
  r.ImGui_Dummy(ctx, w, h)
end

-- small M / S toggle button
local function toggle_btn(label, on, on_col)
  if on then r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), on_col) end
  local clicked = r.ImGui_Button(ctx, label, L.ms_w, 0)
  if on then r.ImGui_PopStyleColor(ctx) end
  return clicked
end

local function mute_solo(tr, id)
  r.ImGui_TableSetColumnIndex(ctx, 4)
  if toggle_btn("M##m" .. id, r.GetMediaTrackInfo_Value(tr, "B_MUTE") > 0, C.Warn) then
    with_undo("toggle mute", function()
      r.SetMediaTrackInfo_Value(tr, "B_MUTE", r.GetMediaTrackInfo_Value(tr, "B_MUTE") > 0 and 0 or 1)
    end)
  end
  r.ImGui_TableSetColumnIndex(ctx, 5)
  if toggle_btn("S##s" .. id, r.GetMediaTrackInfo_Value(tr, "I_SOLO") > 0, C.ButtonActive) then
    with_undo("toggle solo", function()
      r.SetMediaTrackInfo_Value(tr, "I_SOLO", r.GetMediaTrackInfo_Value(tr, "I_SOLO") > 0 and 0 or 2)
    end)
  end
end

local function panel_crossovers()
  r.ImGui_SeparatorText(ctx, "Crossovers")
  if #xf == 0 then r.ImGui_TextDisabled(ctx, "No crossovers.") return end
  local avail = r.ImGui_GetContentRegionAvail(ctx)
  local lbl_w = 150
  local sw = (avail - lbl_w - L.gutter * 2) / 2
  for k = 1, #xf do
    local lo, hi = xf[k - 1] or 20, xf[k + 1] or 20000
    local a, b = rig.bands[k], rig.bands[k + 1]
    r.ImGui_AlignTextToFramePadding(ctx)
    r.ImGui_Text(ctx, (a and track_name(a.tr) or "?") .. " | " .. (b and track_name(b.tr) or "?"))
    r.ImGui_SameLine(ctx, lbl_w + 10)
    r.ImGui_SetNextItemWidth(ctx, sw)
    local chf, vf = r.ImGui_SliderDouble(ctx, "##xf" .. k, xf[k], 20, 20000, "%.0f Hz", r.ImGui_SliderFlags_Logarithmic())
    if r.ImGui_IsItemClicked(ctx, 1) then
      with_undo("reset crossover", function() xf[k] = clamp(DEF_XF[k] or 1000, lo, hi); save_xover(); sync(rig) end)
      chf = false
    end
    if chf then xf[k] = clamp(vf, lo, hi); save_xover(); sync(rig) end
    if r.ImGui_IsItemDeactivatedAfterEdit(ctx) then r.Undo_OnStateChangeEx2(0, "ReaBlender: edit crossover", -1, -1) end
    r.ImGui_SameLine(ctx)
    r.ImGui_SetNextItemWidth(ctx, sw)
    local chw, vw = r.ImGui_SliderDouble(ctx, "##xw" .. k, xw[k] * 100, 0, 100, "Overlap %.0f%%")
    if r.ImGui_IsItemClicked(ctx, 1) then
      with_undo("reset overlap", function() xw[k] = 0; save_xover(); sync(rig) end)
      chw = false
    end
    if chw then xw[k] = vw / 100; save_xover(); sync(rig) end
    if r.ImGui_IsItemDeactivatedAfterEdit(ctx) then r.Undo_OnStateChangeEx2(0, "ReaBlender: edit overlap", -1, -1) end
  end
end

-- Filter response: per-band magnitude (RBJ 2nd-order sections, two cascaded per
-- edge, same maths as ReaBlenderFilter.jsfx). Static view of the settings, not audio.
local RESP_COLS = { 0x59BFFFFF, 0x5CD68AFF, 0xE0C050FF, 0xE08A50FF, 0xD65C8AFF, 0xA070E0FF }
local DB_TOP, DB_BOT = 12, -48

local function edge_db(f, f0, q, is_lp, sr)
  f0 = clamp(f0, 20, sr * 0.45)
  local w0, w = 2 * math.pi * f0 / sr, 2 * math.pi * f / sr
  local cw, al = math.cos(w0), math.sin(w0) / (2 * q)
  local b0 = (is_lp and (1 - cw) or (1 + cw)) * 0.5
  local b1 = is_lp and (1 - cw) or -(1 + cw)
  local a0, a1, a2 = 1 + al, -2 * cw, 1 - al
  local c1, c2 = math.cos(w), math.cos(2 * w)
  local nb = b0 * b0 * 2 + b1 * b1 + 2 * (2 * b0 * b1) * c1 + 2 * b0 * b0 * c2
  local na = a0 * a0 + a1 * a1 + a2 * a2 + 2 * (a0 * a1 + a1 * a2) * c1 + 2 * a0 * a2 * c2
  return 20 * math.log(nb / na, 10) -- 10*log10(nb/na) per section, two cascaded sections
end

local function panel_response()
  r.ImGui_SeparatorText(ctx, "Filter Response")
  local w = r.ImGui_GetContentRegionAvail(ctx)
  local h = L.resp_h
  local x0, y0 = r.ImGui_GetCursorScreenPos(ctx)
  r.ImGui_Dummy(ctx, w, h)
  local dl = r.ImGui_GetWindowDrawList(ctx)
  r.ImGui_DrawList_AddRectFilled(dl, x0, y0, x0 + w, y0 + h, C.FrameBg, 0)
  local lmin, lmax = math.log(20, 10), math.log(20000, 10)
  local function fx_x(f) return x0 + (math.log(f, 10) - lmin) / (lmax - lmin) * w end
  local function db_y(db) return y0 + (DB_TOP - clamp(db, DB_BOT, DB_TOP)) / (DB_TOP - DB_BOT) * h end
  for _, f in ipairs({ 100, 1000, 10000 }) do
    r.ImGui_DrawList_AddLine(dl, fx_x(f), y0, fx_x(f), y0 + h, 0xFFFFFF14)
    r.ImGui_DrawList_AddText(dl, fx_x(f) + 3, y0 + h - 14, C.TextDim, f >= 1000 and string.format("%dk", f // 1000) or tostring(f))
  end
  for _, db in ipairs({ 0, -12, -24, -36 }) do
    r.ImGui_DrawList_AddLine(dl, x0, db_y(db), x0 + w, db_y(db), 0xFFFFFF14)
    r.ImGui_DrawList_AddText(dl, x0 + 3, db_y(db) - 14, C.TextDim, tostring(db))
  end
  local sr = r.GetSetProjectInfo(0, "PROJECT_SRATE", 0, false)
  if sr < 8000 then sr = 48000 end
  local n, steps = #rig.bands, 160
  for k = 1, #xf do
    r.ImGui_DrawList_AddLine(dl, fx_x(xf[k]), y0, fx_x(xf[k]), y0 + h, 0xFFFFFF40)
  end
  for i, b in ipairs(rig.bands) do
    local fx = find_fx(b.tr)
    local gain = fx >= 0 and r.TrackFX_GetParam(b.tr, fx, P_GAIN) or 0
    local hp = i > 1 and lo_edge(i - 1)
    local lp = i < n and hi_edge(i)
    local px, py
    for s = 0, steps do
      local f = 10 ^ (lmin + (lmax - lmin) * s / steps)
      local db = gain
      if hp then db = db + edge_db(f, hp, Q, false, sr) end
      if lp then db = db + edge_db(f, lp, Q, true, sr) end
      local x, y = fx_x(f), db_y(db)
      if px then r.ImGui_DrawList_AddLine(dl, px, py, x, y, RESP_COLS[(i - 1) % #RESP_COLS + 1], 2) end
      px, py = x, y
    end
  end
end

local function band_row(bi, b)
  local nb = #rig.bands
  r.ImGui_TableNextRow(ctx)
  r.ImGui_TableSetColumnIndex(ctx, 0)
  if r.ImGui_Selectable(ctx, track_name(b.tr) .. "##band" .. bi, r.IsTrackSelected(b.tr)) then r.SetOnlyTrackSelected(b.tr) end
  if r.ImGui_BeginPopupContextItem(ctx) then
    if r.ImGui_MenuItem(ctx, "Rename...") then rename.tr, rename.buf, rename.open = b.tr, track_name(b.tr), true end
    if r.ImGui_MenuItem(ctx, "Move up", nil, false, bi > 1) then todo = function() move_band(bi, -1) end end
    if r.ImGui_MenuItem(ctx, "Move down", nil, false, bi < nb) then todo = function() move_band(bi, 1) end end
    if r.ImGui_MenuItem(ctx, "Delete band", nil, false, nb > MIN_BANDS) then todo = function() delete_band(bi) end end
    r.ImGui_EndPopup(ctx)
  end

  r.ImGui_TableSetColumnIndex(ctx, 1)
  local nk = #b.buckets
  r.ImGui_BeginDisabled(ctx, nk == 0)
  if r.ImGui_Button(ctx, "-##km" .. bi, L.ms_w, 0) then todo = function() delete_bucket(bi) end end
  r.ImGui_EndDisabled(ctx)
  r.ImGui_SameLine(ctx, 0, 4)
  r.ImGui_AlignTextToFramePadding(ctx)
  r.ImGui_Text(ctx, tostring(nk))
  r.ImGui_SameLine(ctx, 0, 4)
  if r.ImGui_Button(ctx, "+##kp" .. bi, L.ms_w, 0) then todo = function() add_bucket(bi) end end

  r.ImGui_TableSetColumnIndex(ctx, 2)
  level_bar(b.tr, L.level_w)

  r.ImGui_TableSetColumnIndex(ctx, 3)
  local fx = find_fx(b.tr)
  if fx >= 0 then
    r.ImGui_SetNextItemWidth(ctx, -1)
    local ch, v = r.ImGui_SliderDouble(ctx, "##gain" .. bi, r.TrackFX_GetParam(b.tr, fx, P_GAIN), -24, 24, "%.1f dB")
    if r.ImGui_IsItemClicked(ctx, 1) then
      with_undo("reset band gain", function() r.TrackFX_SetParam(b.tr, fx, P_GAIN, 0) end)
    end
    if ch then r.TrackFX_SetParam(b.tr, fx, P_GAIN, v) end
    if r.ImGui_IsItemDeactivatedAfterEdit(ctx) then r.Undo_OnStateChangeEx2(0, "ReaBlender: band gain", -1, -1) end
  end
  mute_solo(b.tr, "b" .. bi)
end

local function panel_tree()
  r.ImGui_SeparatorText(ctx, "Tracks")
  local h = -(L.footer_h)
  if r.ImGui_BeginChild(ctx, "tree", 0, h, r.ImGui_ChildFlags_Border and r.ImGui_ChildFlags_Border() or 1) then
    if #rig.bands == 0 then
      r.ImGui_TextDisabled(ctx, "Rig has no bands. Select the parent track and relaunch.")
    elseif r.ImGui_BeginTable(ctx, "tree_t", 6, r.ImGui_TableFlags_RowBg()) then
      local fixed = r.ImGui_TableColumnFlags_WidthFixed()
      r.ImGui_TableSetupColumn(ctx, "Track", r.ImGui_TableColumnFlags_WidthStretch())
      r.ImGui_TableSetupColumn(ctx, "Buckets", fixed, L.ms_w * 2 + 30)
      r.ImGui_TableSetupColumn(ctx, "Level", fixed, L.level_w)
      r.ImGui_TableSetupColumn(ctx, "Gain", fixed, L.gain_w)
      r.ImGui_TableSetupColumn(ctx, "M", fixed, L.ms_w)
      r.ImGui_TableSetupColumn(ctx, "S", fixed, L.ms_w)
      r.ImGui_TableHeadersRow(ctx)
      for bi, b in ipairs(rig.bands) do band_row(bi, b) end
      r.ImGui_EndTable(ctx)
    end
    r.ImGui_EndChild(ctx)
  end
end

local function panel_vis()
  r.ImGui_SeparatorText(ctx, "Visualizer (added last on the parent track)")
  local fx = find_vis()
  if fx >= 0 then
    local _, nm = r.TrackFX_GetFXName(parent, fx, "")
    r.ImGui_AlignTextToFramePadding(ctx)
    r.ImGui_Text(ctx, nm)
    r.ImGui_SameLine(ctx)
    if r.ImGui_Button(ctx, "Open") then r.TrackFX_Show(parent, fx, 3) end
    r.ImGui_SameLine(ctx)
    if r.ImGui_Button(ctx, "Remove") then todo = remove_vis end
    return
  end
  if not fx_list then load_fx_list() end
  if #fx_list == 0 then r.ImGui_TextDisabled(ctx, "Plugin list needs REAPER 7+.") return end
  local btn_w = 120
  r.ImGui_SetNextItemWidth(ctx, r.ImGui_GetContentRegionAvail(ctx) - btn_w - L.gutter)
  if r.ImGui_BeginCombo(ctx, "##vis", vis_pick ~= "" and vis_pick or "Pick a plugin...") then
    local _, f = r.ImGui_InputTextWithHint(ctx, "##visf", "filter", vis_filter)
    vis_filter = f
    local needle, shown = vis_filter:lower(), 0
    for _, name in ipairs(fx_list) do
      if shown < 200 and name:lower():find(needle, 1, true) then
        shown = shown + 1
        if r.ImGui_Selectable(ctx, name, name == vis_pick) then
          vis_pick = name
          r.SetExtState(SECTION, "vis_pick", name, true)
        end
      end
    end
    r.ImGui_EndCombo(ctx)
  end
  r.ImGui_SameLine(ctx)
  r.ImGui_BeginDisabled(ctx, vis_pick == "")
  if r.ImGui_Button(ctx, "Add to parent", btn_w, 0) then todo = add_vis end
  r.ImGui_EndDisabled(ctx)
end

local function panel_rename()
  if rename.open then r.ImGui_OpenPopup(ctx, "Rename track##rb"); rename.open = false end
  if r.ImGui_BeginPopupModal(ctx, "Rename track##rb", true, r.ImGui_WindowFlags_AlwaysAutoResize()) then
    if r.ImGui_IsWindowAppearing(ctx) then r.ImGui_SetKeyboardFocusHere(ctx) end
    local enter, buf = r.ImGui_InputText(ctx, "##rn", rename.buf, r.ImGui_InputTextFlags_EnterReturnsTrue())
    rename.buf = buf
    local ok = r.ImGui_Button(ctx, "OK", 80, 0) or enter
    r.ImGui_SameLine(ctx)
    local cancel = r.ImGui_Button(ctx, "Cancel", 80, 0)
    if ok and valid(rename.tr) then
    with_undo("rename track", function()
      r.GetSetMediaTrackInfo_String(rename.tr, "P_NAME", rename.buf, true)
    end)
  end
    if ok or cancel then r.ImGui_CloseCurrentPopup(ctx) end
    r.ImGui_EndPopup(ctx)
  end
end

local function panel_close()
  if close_ask then r.ImGui_OpenPopup(ctx, "Close ReaBlender##rb"); close_ask = false end
  if r.ImGui_BeginPopupModal(ctx, "Close ReaBlender##rb", nil, r.ImGui_WindowFlags_AlwaysAutoResize()) then
    r.ImGui_Text(ctx, "Keep the rig for later, or tear it down?")
    if r.ImGui_Button(ctx, "Close (keep rig)", 140, 0) then quit = true; r.ImGui_CloseCurrentPopup(ctx) end
    r.ImGui_SameLine(ctx)
    if r.ImGui_Button(ctx, "Tear Down Rig", 140, 0) then todo = tear_down; r.ImGui_CloseCurrentPopup(ctx) end
    r.ImGui_SameLine(ctx)
    if r.ImGui_Button(ctx, "Cancel", 80, 0) or r.ImGui_IsKeyPressed(ctx, r.ImGui_Key_Escape()) then
      r.ImGui_CloseCurrentPopup(ctx)
    end
    r.ImGui_EndPopup(ctx)
  end
end

local function panel_header()
  r.ImGui_AlignTextToFramePadding(ctx)
  r.ImGui_Text(ctx, "Rig: " .. track_name(parent))
  r.ImGui_SameLine(ctx)
  r.ImGui_TextDisabled(ctx, string.format("(%d / %d bands)", #rig.bands, MAX_BANDS))
  local bw = 100
  r.ImGui_SameLine(ctx, r.ImGui_GetWindowWidth(ctx) - bw * 3 - L.gutter * 2 - 12)
  r.ImGui_BeginDisabled(ctx, #rig.bands >= MAX_BANDS)
  if r.ImGui_Button(ctx, "Add Band", bw, 0) then todo = add_band end
  r.ImGui_EndDisabled(ctx)
  r.ImGui_SameLine(ctx)
  if r.ImGui_Button(ctx, "Re-sync", bw, 0) then last_sig = nil end
  r.ImGui_SameLine(ctx)
  if r.ImGui_Button(ctx, "Tear Down", bw, 0) then todo = tear_down end
end

---------------------------------------------------------------------
-- Startup + loop
---------------------------------------------------------------------

local function find_parent_by_guid()
  for i = 0, r.CountTracks(0) - 1 do
    local tr = r.GetTrack(0, i)
    if r.GetTrackGUID(tr) == parent_guid then return tr end
  end
end

local function init_parent()
  local sel = r.GetSelectedTrack(0, 0)
  if not sel then
    r.ShowMessageBox("Select a track first. It becomes the rig parent.", "ReaBlender", 0)
    return false
  end
  local t = sel
  while t do -- selected track, or any track inside an existing rig
    if get_ext(t, EXT_PARENT) == "1" then parent = t return true end
    t = r.GetParentTrack(t)
  end
  return create_rig(sel)
end

if not init_parent() then return end
parent_guid = r.GetTrackGUID(parent)

local function loop()
  if not valid(parent) then parent = find_parent_by_guid() end
  if not parent then
    r.ShowMessageBox("The rig parent track was deleted.", "ReaBlender", 0)
    return
  end

  rig = scan(parent)
  local sig = sig_of(rig)
  if sig ~= last_sig then -- structure changed (also covers undo/redo): repair + re-link
    last_sig = sig
    status = ""
    if #rig.bands > 0 then
      load_xover(#rig.bands)
      sync(rig)
    else
      xf, xw = {}, {}
    end
  else
    -- keep crossover sliders in sync with project state after undo/redo of param edits
    local cur_xf = csv_nums(get_ext(parent, EXT_XF))
    local cur_xw = csv_nums(get_ext(parent, EXT_XW))
    if #cur_xf == #xf then
      for i = 1, #xf do xf[i] = cur_xf[i]; xw[i] = cur_xw[i] or 0 end
    end
  end

  push_theme()
  r.ImGui_SetNextWindowSize(ctx, W, H, r.ImGui_Cond_FirstUseEver())
  r.ImGui_SetNextWindowSizeConstraints(ctx, 520, 420, 4000, 4000)
  local vis, o = r.ImGui_Begin(ctx, "ReaBlender v2.0.1", true, r.ImGui_WindowFlags_NoCollapse())
  if vis then
    panel_header()
    panel_crossovers()
    panel_response()
    panel_tree()
    panel_vis()
    if status ~= "" then r.ImGui_TextColored(ctx, C.Warn, status) end
    panel_rename()
    panel_close()
    if not r.ImGui_IsAnyItemActive(ctx) and r.ImGui_IsWindowFocused(ctx)
        and r.ImGui_IsKeyPressed(ctx, r.ImGui_Key_Escape()) then o = false end
    r.ImGui_End(ctx)
  end
  pop_theme()

  if todo then local f = todo; todo = nil; f(); last_sig = nil end

  if not o then close_ask = true end -- X / Esc: ask first, the window stays open
  if not quit then r.defer(loop) end -- context is freed when the script ends
end

r.defer(loop)
