-- @description ReaHaptics
-- @author Ed
-- @version 1.1.0
-- @provides [main] .
-- @about
--   # ReaHaptics — Haptic Curve Generator
--
--   Turns a REAPER audio item into a haptic feedback curve and exports
--   it for Unreal (Time,Value CSV), Unity (AnimationCurve JSON) or
--   Godot 4 (Curve .tres).
--
--   UI: curve preview, drag points to edit, right-click to add/delete,
--   box-select to grab many points at once. Format/rescan/nudge/pad sit in a
--   top row, the Export action is one full-width button under the plot.
--   Controls: left-drag = move point | left-drag empty = box-select |
--   drag a selected point = move whole selection | right-click point =
--   delete (selected point = delete selection) | right-click empty = add |
--   Esc = close
--   Sliders: resolution (samples/sec), total curve duration (time-stretch)
--   and gain (vertical scale of all point values)
--
--   Requires ReaImGui (install via ReaPack). js_ReaScriptAPI is optional
--   (native save dialog).
-- @changelog
--   v1.1.0
--   - Added analysis-only Low-Pass / High-Pass / Band-Pass filter with cutoff slider (never modifies REAPER audio).
--   - Split Preview Pad into Preview Low (left/heavy motor) and Preview High (right/light motor).
--   - Reworked layout around the curve editor: Rescan/Nudge/Preview Low/Preview High at top; filter above, vertical Resolution (left) and Gain (right), Duration below; Format selector next to Export.
--   v1.0.4
--   - Ported from the gfx canvas to ReaImGui: real window chrome, real
--     widgets, plot drawn into the window DrawList
--   - UI rework: single palette, arithmetic layout, top control row, one
--     full-width Export button under the plot, fixed two-line status footer
--   v1.0.3
--   - Renamed from CurveGenerator to ReaHaptics
--   - Added Nudge button to slightly randomize point values
--   - Added Preview Pad button (Windows XInput rumble playback)
--   v1.0.2
--   - Box-select multiple points (left-drag empty plot area), move or delete them together
--   v1.0
--   - Initial release

local M = {}

local function n(x) return string.format("%g", x) end

function M.clamp(x, lo, hi) return x < lo and lo or (x > hi and hi or x) end

function M.render_csv(points)
  local out = { "Time,Value" }
  for i, p in ipairs(points) do out[i + 1] = n(p.t) .. "," .. n(p.v) end
  return table.concat(out, "\n") .. "\n"
end

function M.render_unity(points)
  local keys = {}
  for i, p in ipairs(points) do
    keys[i] = string.format('{"time":%s,"value":%s,"inTangent":0,"outTangent":0}', n(p.t), n(p.v))
  end
  return '{"keys":[' .. table.concat(keys, ",") .. "]}\n"
end

-- Godot Curve resources are normalized to x in 0..1; absolute duration goes in a comment.
-- Godot 4 Curve._data = [Vector2(x, y), left_tangent, right_tangent (must be float), left_mode, right_mode, ...]
function M.render_godot(points)
  local tmax = points[#points].t
  if tmax <= 0 then tmax = 1 end
  local buf = {}
  for i, p in ipairs(points) do
    buf[i] = string.format("Vector2(%s, %s), 0.0, 0.0, 0, 0", n(p.t / tmax), n(p.v))
  end
  return string.format(
    '; Haptic curve, duration %ss (x normalized 0..1)\n[gd_resource type="Curve" format=3]\n\n[resource]\n_data = [%s]\npoint_count = %d\n',
    n(tmax), table.concat(buf, ", "), #points)
end

-- 2nd-order biquad (analysis-only; never touches REAPER audio).
-- kind: "lp" | "hp" | "bp" (constant-0dB-peak bandpass, Q = 1/sqrt(2)).
function M.biquad(kind, fc, sr)
  local w0 = 2 * math.pi * M.clamp(fc, 1, sr * 0.49) / sr
  local cw, sw = math.cos(w0), math.sin(w0)
  local alpha = sw / math.sqrt(2)
  local a0 = 1 + alpha
  local b0, b1, b2
  if kind == "lp" then
    b0, b1, b2 = (1 - cw) * 0.5, 1 - cw, (1 - cw) * 0.5
  elseif kind == "hp" then
    b0, b1, b2 = (1 + cw) * 0.5, -(1 + cw), (1 + cw) * 0.5
  else
    b0, b1, b2 = alpha, 0, -alpha
  end
  return {
    b0 = b0 / a0, b1 = b1 / a0, b2 = b2 / a0,
    a1 = (-2 * cw) / a0, a2 = (1 - alpha) / a0,
    x1 = 0, x2 = 0, y1 = 0, y2 = 0,
  }
end

function M.biquad_step(f, x)
  local y = f.b0 * x + f.b1 * f.x1 + f.b2 * f.x2 - f.a1 * f.y1 - f.a2 * f.y2
  f.x2, f.x1, f.y2, f.y1 = f.x1, x, f.y1, y
  return y
end

-- Outside REAPER this module just returns the renderers (for ReaHaptics_test.lua).
if not reaper then return M end

-------------------------------------------------------------------------------
-- REAPER below
-------------------------------------------------------------------------------

local r = reaper

if not r.ImGui_CreateContext then
  r.ShowMessageBox("ReaHaptics requires the ReaImGui extension.", "ReaImGui not found", 0)
  return
end

local ctx = r.ImGui_CreateContext("ReaHaptics")

local IS_WIN = r.GetOS():find("Win") ~= nil
local rate = 60 -- Hz, standard for responsive haptics
local F_MIN, F_MAX = 20, 20000
local FILTER_MODES = {
  { id = "off", label = "Filter: Off" },
  { id = "lp",  label = "Filter: LP"  },
  { id = "hp",  label = "Filter: HP"  },
  { id = "bp",  label = "Filter: BP"  },
}
local flt_mode = 1
local flt_hz = 1000 -- analysis filter cutoff (Hz)

local function show_err(msg) reaper.ShowMessageBox(msg, "ReaHaptics", 0) end

-- Sample the take's peak envelope into editable {t=, v=} points.
local function sample_points(take, hz)
  local item = reaper.GetMediaItemTake_Item(take)
  local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
  local step = 1 / hz
  local total = math.max(1, math.floor(item_len * hz))

  local accessor = reaper.CreateTakeAudioAccessor(take)
  local src = reaper.GetMediaItemTake_Source(take)
  local sr = reaper.GetMediaSourceSampleRate(src)
  local nch = reaper.GetMediaSourceNumChannels(src)
  local window = math.max(1, math.floor(sr * step))
  local buffer = reaper.new_array(window * nch)

  local mode_id = FILTER_MODES[flt_mode].id
  local flt_ch = {}
  if mode_id ~= "off" then
    for c = 1, nch do flt_ch[c] = M.biquad(mode_id, flt_hz, sr) end
  end

  local points = {}
  for i = 0, total do
    local t = i * step
    buffer.clear()
    reaper.GetAudioAccessorSamples(accessor, sr, nch, t, window, buffer)
    local peak = 0
    local samples = buffer.table()
    if mode_id ~= "off" then
      for idx = 1, #samples do
        local c = (idx - 1) % nch + 1
        local s = M.biquad_step(flt_ch[c], samples[idx])
        local a = s < 0 and -s or s
        if a > peak then peak = a end
      end
    else
      for _, s in ipairs(samples) do
        local a = s < 0 and -s or s
        if a > peak then peak = a end
      end
    end
    points[#points + 1] = { t = t, v = M.clamp(peak, 0, 1) }
  end
  reaper.DestroyAudioAccessor(accessor)
  return points, item_len
end

local take = reaper.GetSelectedMediaItem(0, 0) and reaper.GetActiveTake(reaper.GetSelectedMediaItem(0, 0))
if not take or reaper.TakeIsMIDI(take) then
  show_err("Please select an audio item first.")
  return
end

local points, item_len = sample_points(take, rate)
local duration = item_len -- curve span in seconds, adjustable via slider
local gain = 1 -- vertical scale applied to every point value

-------------------------------------------------------------------------------
-- UI (ReaImGui)
-------------------------------------------------------------------------------

local W, H = 960, 700
local EXPORT_H = 40

-- ReaperTools palette, same roles as QikWhoosh's theme. 0xRRGGBBAA.
local C = {
  WindowBg = 0x1C1C21FF,
  ChildBg = 0x292930FF,
  FrameBg = 0x17171BFF,
  Button = 0x3D4757FF,
  ButtonHovered = 0x4A5566FF,
  ButtonActive = 0x2E7FB4FF,
  Accent = 0x59BFFFFF,
  Text = 0xB3B3BFFF,
  TextBright = 0xD9E6FFFF,
  TextDim = 0x6E6E7AFF,
  Grid = 0x3A3A44FF,
  PlotBg = 0x17171BFF,
  Sel = 0xE0A030FF,
  Point = 0x6699FFFF,
  PointHot = 0xFFFFFFFF,
}

local fmt = 1
local drag_idx
local sel, sel_n = {}, 0
local box
local gdrag
local hover_idx

local function clear_sel() sel, sel_n = {}, 0 end

local FORMATS = {
  { name = "Unreal (CSV)", ext = ".csv", file = "force_feedback_curve.csv",
    filter = "CSV files (*.csv)\0*.csv\0All files (*.*)\0*.*\0", render = function() return M.render_csv(points) end },
  { name = "Unity (JSON)", ext = ".json", file = "haptic_curve.json",
    filter = "JSON files (*.json)\0*.json\0All files (*.*)\0*.*\0", render = function() return M.render_unity(points) end },
  { name = "Godot 4 (.tres)", ext = ".tres", file = "haptic_curve.tres",
    filter = "Godot resource (*.tres)\0*.tres\0All files (*.*)\0*.*\0", render = function() return M.render_godot(points) end },
}

-- DESIGN_DOC.md §1: theme is pushed once per frame and popped by the same count.
local THEME_VARS, THEME_COLORS = 0, 0
local function push_theme()
  THEME_VARS = 0
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_WindowPadding(), 10, 8)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_FramePadding(), 6, 4)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_ItemSpacing(), 8, 7)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_WindowRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_FrameRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_GrabRounding(), 0)
  THEME_VARS = 6

  THEME_COLORS = 0
  local cols = {
    { r.ImGui_Col_WindowBg(), C.WindowBg },
    { r.ImGui_Col_ChildBg(), C.ChildBg },
    { r.ImGui_Col_PopupBg(), C.ChildBg },
    { r.ImGui_Col_Border(), 0x00000000 },
    { r.ImGui_Col_Text(), C.Text },
    { r.ImGui_Col_TextDisabled(), C.TextDim },
    { r.ImGui_Col_Button(), C.Button },
    { r.ImGui_Col_ButtonHovered(), C.ButtonHovered },
    { r.ImGui_Col_ButtonActive(), C.ButtonActive },
    { r.ImGui_Col_SliderGrab(), C.Accent },
    { r.ImGui_Col_SliderGrabActive(), C.TextBright },
    { r.ImGui_Col_FrameBg(), C.FrameBg },
    { r.ImGui_Col_FrameBgHovered(), C.Button },
    { r.ImGui_Col_FrameBgActive(), C.ButtonHovered },
  }
  for _, kv in ipairs(cols) do
    r.ImGui_PushStyleColor(ctx, kv[1], kv[2])
    THEME_COLORS = THEME_COLORS + 1
  end
end

local function pop_theme()
  reaper.ImGui_PopStyleColor(ctx, THEME_COLORS)
  reaper.ImGui_PopStyleVar(ctx, THEME_VARS)
end

-- ── Audio helpers (unchanged logic) ──

local PAD_PS1 = [[
param([string]$DataFile, [string]$Motor = "both")
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class XInputPad {
  [StructLayout(LayoutKind.Sequential)]
  public struct XINPUT_VIBRATION { public ushort wLeftMotorSpeed; public ushort wRightMotorSpeed; }
  [StructLayout(LayoutKind.Sequential)]
  public struct XINPUT_GAMEPAD { public ushort wButtons; public byte bLeftTrigger, bRightTrigger; public short sThumbLX, sThumbLY, sThumbRX, sThumbRY; }
  [StructLayout(LayoutKind.Sequential)]
  public struct XINPUT_STATE { public uint dwPacketNumber; public XINPUT_GAMEPAD Gamepad; }
  [DllImport("xinput1_4.dll")] public static extern uint XInputGetState(uint dwUserIndex, out XINPUT_STATE pState);
  [DllImport("xinput1_4.dll")] public static extern uint XInputSetState(uint dwUserIndex, ref XINPUT_VIBRATION pVibration);
}
"@
$idx = -1
$st = New-Object XInputPad+XINPUT_STATE
for ($i = 0; $i -lt 4; $i++) {
  if ([XInputPad]::XInputGetState([uint32]$i, [ref]$st) -eq 0) { $idx = $i; break }
}
if ($idx -lt 0) { exit 1 }
$pts = Get-Content $DataFile | ForEach-Object {
  $p = $_ -split ','
  if ($p.Length -eq 2) { [PSCustomObject]@{ t = [double]$p[0]; v = [double]$p[1] } }
}
if (-not $pts -or $pts.Count -lt 2) { exit 0 }
$dur = $pts[$pts.Count - 1].t
$vib = New-Object XInputPad+XINPUT_VIBRATION
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$j = 0
try {
  while ($true) {
    $t = $sw.Elapsed.TotalSeconds
    if ($t -gt $dur) { break }
    while ($j -lt ($pts.Count - 2) -and $pts[$j + 1].t -lt $t) { $j++ }
    $p0 = $pts[$j]; $p1 = $pts[$j + 1]
    $dt = $p1.t - $p0.t
    $f = if ($dt -gt 0) { [Math]::Min(1, [Math]::Max(0, ($t - $p0.t) / $dt)) } else { 0 }
    $v = $p0.v + ($p1.v - $p0.v) * $f
    $spd = [uint16]([Math]::Round([Math]::Min(1, [Math]::Max(0, $v)) * 65535))
    $vib.wLeftMotorSpeed = if ($Motor -ne "high") { $spd } else { 0 }
    $vib.wRightMotorSpeed = if ($Motor -ne "low") { $spd } else { 0 }
    [void][XInputPad]::XInputSetState([uint32]$idx, [ref]$vib)
    Start-Sleep -Milliseconds 16
  }
} finally {
  $vib.wLeftMotorSpeed = 0; $vib.wRightMotorSpeed = 0
  [void][XInputPad]::XInputSetState([uint32]$idx, [ref]$vib)
}
]]

local function preview_pad(motor)
  if not IS_WIN then
    return show_err("Gamepad preview is currently Windows-only (XInput).")
  end
  local tmp = (os.getenv("TEMP") or reaper.GetResourcePath()):gsub("[/\\]+$", "")
  local data_path = tmp .. "\\reahaptics_curve.txt"
  local ps1_path = tmp .. "\\reahaptics_pad.ps1"

  local df = io.open(data_path, "w")
  if not df then return show_err("Could not write temp curve file.") end
  for _, p in ipairs(points) do df:write(n(p.t) .. "," .. n(p.v) .. "\n") end
  df:close()

  local pf = io.open(ps1_path, "w")
  if not pf then return show_err("Could not write temp PowerShell script.") end
  pf:write(PAD_PS1)
  pf:close()

  reaper.ExecProcess(
    string.format('powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%s" "%s" "%s"',
      ps1_path, data_path, motor or "both"),
    -1
  )
end

local function nudge_points()
  local has_sel = sel_n > 0
  for i, p in ipairs(points) do
    if not has_sel or sel[i] then
      p.v = M.clamp(p.v + (math.random() * 2 - 1) * 0.05, 0, 1)
    end
  end
end

local function set_duration(newd)
  newd = math.max(0.01, newd)
  local s = newd / duration
  for _, p in ipairs(points) do p.t = p.t * s end
  duration = newd
end

local function resample()
  local pts
  pts, item_len = sample_points(take, rate)
  local s = duration / item_len
  for _, p in ipairs(pts) do p.t = p.t * s end
  points = pts
  gain = 1
  clear_sel()
end

local function set_gain(newg)
  newg = math.max(0.05, newg)
  local s = newg / gain
  for _, p in ipairs(points) do p.v = M.clamp(p.v * s, 0, 1) end
  gain = newg
end

-- ── Plot geometry: the plot is drawn into a child window of known size ──
local PLOT = { x = 0, y = 0, w = 0, h = 200 }

local function to_x(t) return PLOT.x + (t / duration) * PLOT.w end
local function to_y(v) return PLOT.y + (1 - v) * PLOT.h end
local function from_x(x) return (x - PLOT.x) / PLOT.w * duration end
local function from_y(y) return 1 - (y - PLOT.y) / PLOT.h end

local function nearest(x, y, max_dist)
  local best, bd = nil, max_dist or 12
  for i, p in ipairs(points) do
    local px, py = to_x(p.t), to_y(p.v)
    local d = ((px - x) ^ 2 + (py - y) ^ 2) ^ 0.5
    if d < bd then best, bd = i, d end
  end
  return best
end

local function move_point(i, x, y)
  local lo = (points[i - 1] and points[i - 1].t or 0) + 0.001
  local hi = (points[i + 1] and points[i + 1].t or duration) - 0.001
  points[i].t = M.clamp(from_x(x), math.max(0, lo), math.min(duration, hi))
  points[i].v = M.clamp(from_y(y), 0, 1)
end

local function add_point(t, v)
  t = M.clamp(t, 0, duration)
  v = M.clamp(v, 0, 1)
  local idx = #points + 1
  for i, p in ipairs(points) do
    if t < p.t then idx = i break end
  end
  table.insert(points, idx, { t = t, v = v })
end

local function do_export()
  local f = FORMATS[fmt]
  local filename
  if reaper.JS_Dialog_BrowseForSaveFile then
    local ret, fn = reaper.JS_Dialog_BrowseForSaveFile("Export " .. f.name, "", f.file, f.filter)
    if ret ~= 1 or fn == "" then return end
    filename = fn
  else
    local ok, input = reaper.GetUserInputs("Export " .. f.name, 1, "Save Path (" .. f.ext .. "):",
      reaper.GetProjectPath("") .. "/" .. f.file)
    if not ok then return end
    filename = input
  end
  if filename:sub(-#f.ext):lower() ~= f.ext then filename = filename .. f.ext end

  local file = io.open(filename, "w")
  if not file then return show_err("Could not open file for writing.") end
  file:write(f.render())
  file:close()
  show_err(f.name .. " curve exported to:\n" .. filename)
end

-- ── Plot interaction: ImGui gives us hover/click state directly (DESIGN_DOC.md §4) ──
local function handle_plot_input()
  local x, y = r.ImGui_GetMousePos(ctx)
  local inside = r.ImGui_IsItemHovered(ctx) or drag_idx or box or gdrag

  hover_idx = nil
  if inside and x >= PLOT.x and x <= PLOT.x + PLOT.w
      and y >= PLOT.y and y <= PLOT.y + PLOT.h then
    hover_idx = drag_idx or nearest(x, y)
  end

  if r.ImGui_IsItemClicked(ctx, 0) then
    local i = nearest(x, y)
    if i then
      if sel[i] then
        local v0 = {}
        for k in pairs(sel) do v0[k] = points[k].v end
        gdrag = { y0 = y, v0 = v0 }
      else
        clear_sel()
        drag_idx = i
      end
    else
      box = { x0 = x, y0 = y, x1 = x, y1 = y }
    end
  elseif r.ImGui_IsItemActive(ctx) then
    if box then
      box.x1, box.y1 = x, y
    elseif gdrag then
      local d, lo, hi = from_y(y) - from_y(gdrag.y0), -math.huge, math.huge
      for _, v in pairs(gdrag.v0) do
        if -v > lo then lo = -v end
        if 1 - v < hi then hi = 1 - v end
      end
      d = M.clamp(d, lo, hi)
      for k, v in pairs(gdrag.v0) do points[k].v = v + d end
    elseif drag_idx then
      move_point(drag_idx, x, y)
    end
  elseif not r.ImGui_IsMouseDown(ctx, 0) then
    if box then
      local x0, x1 = math.min(box.x0, box.x1), math.max(box.x0, box.x1)
      local y0, y1 = math.min(box.y0, box.y1), math.max(box.y0, box.y1)
      clear_sel()
      for i, p in ipairs(points) do
        local px, py = to_x(p.t), to_y(p.v)
        if px >= x0 and px <= x1 and py >= y0 and py <= y1 then sel[i], sel_n = true, sel_n + 1 end
      end
      box = nil
    end
    drag_idx, gdrag = nil, nil
  end

  if r.ImGui_IsItemClicked(ctx, 1) then
    local i = nearest(x, y)
    if i and sel_n > 0 and sel[i] then
      if #points - sel_n >= 2 then
        for k = #points, 1, -1 do
          if sel[k] then table.remove(points, k) end
        end
        clear_sel()
      end
    elseif i then
      if #points > 2 then table.remove(points, i) end
      clear_sel()
    else
      add_point(from_x(x), from_y(y))
      clear_sel()
    end
  end
end

local function draw_plot(plot_w, plot_h)
  PLOT.h = plot_h - 22 -- axis labels live in the bottom 22px of the item
  r.ImGui_InvisibleButton(ctx, "##plot", plot_w, plot_h,
    r.ImGui_ButtonFlags_MouseButtonLeft() | r.ImGui_ButtonFlags_MouseButtonRight())
  local x0, y0 = r.ImGui_GetItemRectMin(ctx)
  PLOT.x, PLOT.y, PLOT.w = x0 + 34, y0, plot_w - 42

  local dl = r.ImGui_GetWindowDrawList(ctx)
  r.ImGui_DrawList_AddRectFilled(dl, PLOT.x, PLOT.y, PLOT.x + PLOT.w, PLOT.y + PLOT.h, C.PlotBg, 0)

  for i = 0, 4 do
    local gy = PLOT.y + i * PLOT.h / 4
    r.ImGui_DrawList_AddLine(dl, PLOT.x, gy, PLOT.x + PLOT.w, gy, C.Grid, 1)
  end

  r.ImGui_DrawList_AddText(dl, x0 + 4, PLOT.y - 6, C.Text, "1.0")
  r.ImGui_DrawList_AddText(dl, x0 + 4, PLOT.y + PLOT.h - 8, C.Text, "0.0")
  r.ImGui_DrawList_AddText(dl, PLOT.x, PLOT.y + PLOT.h + 6, C.Text, "0s")
  local dur_lbl = n(duration) .. "s"
  local tw = r.ImGui_CalcTextSize(ctx, dur_lbl)
  r.ImGui_DrawList_AddText(dl, PLOT.x + PLOT.w - tw, PLOT.y + PLOT.h + 6, C.Text, dur_lbl)

  for i = 1, #points - 1 do
    r.ImGui_DrawList_AddLine(dl, to_x(points[i].t), to_y(points[i].v),
      to_x(points[i + 1].t), to_y(points[i + 1].v), C.Accent, 2)
  end

  for i, p in ipairs(points) do
    local hot = (i == hover_idx)
    local col = sel[i] and C.Sel or (hot and C.PointHot or C.Point)
    r.ImGui_DrawList_AddCircleFilled(dl, to_x(p.t), to_y(p.v), (hot or sel[i]) and 6 or 4, col)
  end

  if box then
    local bx0, by0 = math.min(box.x0, box.x1), math.min(box.y0, box.y1)
    local bx1, by1 = math.max(box.x0, box.x1), math.max(box.y0, box.y1)
    r.ImGui_DrawList_AddRectFilled(dl, bx0, by0, bx1, by1, 0xE0A03033, 0)
    r.ImGui_DrawList_AddRect(dl, bx0, by0, bx1, by1, C.Sel, 0)
  end

  handle_plot_input()
end

-- ── Panels ──

local VSLIDER_W = 46
local FILTER_BTN_W = 100
local FMT_BTN_W = 160

local function panel_controls()
  -- DESIGN_DOC.md §2: four equal action buttons in execution order
  local bw = (r.ImGui_GetContentRegionAvail(ctx) - 24) / 4
  if r.ImGui_Button(ctx, "Rescan", bw, 30) then resample() end
  r.ImGui_SameLine(ctx)
  if r.ImGui_Button(ctx, sel_n > 0 and "Nudge Selected" or "Nudge", bw, 30) then nudge_points() end
  r.ImGui_SameLine(ctx)
  if r.ImGui_Button(ctx, "Preview Low", bw, 30) then preview_pad("low") end
  r.ImGui_SameLine(ctx)
  if r.ImGui_Button(ctx, "Preview High", bw, 30) then preview_pad("high") end
end

local function panel_editor()
  local avail_w, avail_h = r.ImGui_GetContentRegionAvail(ctx)
  local frame_h = r.ImGui_GetFrameHeightWithSpacing(ctx)
  local line_h = r.ImGui_GetTextLineHeightWithSpacing(ctx)
  local footer_h = EXPORT_H + 3 * line_h + 26
  local plot_h = math.max(120, avail_h - footer_h - frame_h * 2)
  local plot_w = math.max(160, avail_w - VSLIDER_W * 2 - 16)

  -- Top bar: filter cutoff slider + filter mode toggle on top-right (DESIGN_DOC.md §2 & §4)
  local mode = FILTER_MODES[flt_mode]
  r.ImGui_BeginDisabled(ctx, mode.id == "off")
  r.ImGui_SetNextItemWidth(ctx, avail_w - FILTER_BTN_W - 8)
  local flt_fmt = mode.id == "off" and "Cutoff: Off" or (mode.label .. "   %.0f Hz")
  local ch_f, v_f = r.ImGui_SliderDouble(ctx, "##flt", flt_hz, F_MIN, F_MAX, flt_fmt,
    r.ImGui_SliderFlags_Logarithmic())
  if r.ImGui_IsItemClicked(ctx, 1) then flt_hz = 1000; resample() end
  if ch_f then flt_hz = v_f end
  if r.ImGui_IsItemDeactivatedAfterEdit(ctx) then resample() end
  r.ImGui_EndDisabled(ctx)
  r.ImGui_SameLine(ctx)
  if r.ImGui_Button(ctx, mode.label, FILTER_BTN_W, 0) then
    flt_mode = flt_mode % #FILTER_MODES + 1
    resample()
  end

  -- Middle row: Resolution (left VSlider) | Plot | Gain (right VSlider)
  local ch_rate, v_rate = r.ImGui_VSliderDouble(ctx, "##rate", VSLIDER_W, plot_h, rate, 5, 240, "Res\n%.0f\nHz")
  if r.ImGui_IsItemClicked(ctx, 1) then rate = 60; resample() end
  if ch_rate then rate = math.floor(v_rate + 0.5) end
  if r.ImGui_IsItemDeactivatedAfterEdit(ctx) then resample() end

  r.ImGui_SameLine(ctx)
  draw_plot(plot_w, plot_h)

  r.ImGui_SameLine(ctx)
  local ch_gain, v_gain = r.ImGui_VSliderDouble(ctx, "##gain", VSLIDER_W, plot_h, gain, 0.05, 2, "Gain\n%.2fx")
  if r.ImGui_IsItemClicked(ctx, 1) then set_gain(1) end
  if ch_gain then set_gain(v_gain) end

  -- Bottom bar: Duration slider spanning full width
  r.ImGui_SetNextItemWidth(ctx, -1)
  local ch_dur, v_dur = r.ImGui_SliderDouble(ctx, "##dur", duration, item_len * 0.25, item_len * 4, "Duration %.2f s")
  if r.ImGui_IsItemClicked(ctx, 1) then set_duration(item_len) end
  if ch_dur then set_duration(v_dur) end
end

local function panel_footer()
  local f = FORMATS[fmt]
  r.ImGui_TextDisabled(ctx, "Saves " .. f.file .. "  ·  " .. f.ext)

  local avail_w = r.ImGui_GetContentRegionAvail(ctx)
  if r.ImGui_Button(ctx, f.name, FMT_BTN_W, EXPORT_H) then fmt = fmt % #FORMATS + 1 end
  r.ImGui_SameLine(ctx)
  if r.ImGui_Button(ctx, "Export " .. f.name, avail_w - FMT_BTN_W - 8, EXPORT_H) then do_export() end

  -- DESIGN_DOC.md §3: two fixed footer lines, both always present
  local status = string.format("%d points @ %d Hz", #points, rate)
  local mode = FILTER_MODES[flt_mode]
  if mode.id ~= "off" then
    status = status .. string.format("  ·  %s %.0f Hz", mode.id:upper(), flt_hz)
  end
  if sel_n > 0 then status = status .. string.format("  ·  %d selected", sel_n) end
  if hover_idx and points[hover_idx] then
    status = status .. string.format("  ·  t=%ss  v=%s", n(points[hover_idx].t), n(points[hover_idx].v))
  end
  r.ImGui_Text(ctx, status)
  r.ImGui_TextDisabled(ctx, "L-drag move  ·  L-drag empty box-select  ·  R-click point delete  ·  R-click empty add")
end

local open = true
local function loop()
  r.ImGui_SetNextWindowSize(ctx, W, H, r.ImGui_Cond_FirstUseEver())
  r.ImGui_SetNextWindowSizeConstraints(ctx, 560, 420, 4000, 4000)
  push_theme()
  local vis, o = r.ImGui_Begin(ctx, "ReaHaptics v1.1.0", true, r.ImGui_WindowFlags_NoCollapse())

  if vis then
    panel_controls()
    r.ImGui_Separator(ctx)
    panel_editor()
    r.ImGui_Separator(ctx)
    panel_footer()
    if r.ImGui_IsWindowFocused(ctx) and r.ImGui_IsKeyPressed(ctx, r.ImGui_Key_Escape()) then o = false end
    r.ImGui_End(ctx) -- only when visible (a docked-hidden window must not End)
  end

  pop_theme()
  open = o

  if not open then
    if r.ImGui_DestroyContext then r.defer(function() r.ImGui_DestroyContext(ctx) end) end
    return
  end
  r.defer(loop)
end

r.defer(loop)
