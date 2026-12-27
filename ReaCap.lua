-- @description ReaCap
-- @author Ed
-- @version 1.1.2
-- @about
--   # ReaCap — LICEcap handler
--
--   Arm ReaCap: it opens the bundled LICEcap (v1.32 + a small patch: global hotkey, no Save
--   dialog; GPL, source in ReaCap/source). Drag/resize LICEcap's frame over your game, then
--   press your hotkey (it works in any window) to start recording and press it again to
--   stop. The clip is saved to <project folder>\Video, inserted on the selected track at the
--   edit cursor, and the edit cursor moves to the end of the new item.
--
--   Requires ReaImGui and js_ReaScriptAPI (LICEcap window detection, hotkey capture).
--   LICEcap: https://github.com/justinfrankel/licecap
-- @changelog
--   v1.1.2
--   - Fixed inconsistent capture FPS in bundled LICEcap (DXGI Desktop Duplication with GDI fallback, async LCF encoding thread, 1 ms multimedia timer, and drift-free frame pacing).
--   - Renamed capture window title from LICEcap to ReaCap.
--   - Added cross-platform macOS support (Carbon global hotkeys, pthread async LCF, command-file stop/quit, OS-aware paths).
--   v1.1.1
--   - Added readable key names for modifiers, arrows, media keys, and punctuation.
--   - Wrapped clip import in PreventUIRefresh + pcall so undo blocks always close cleanly.
--   v1.1.0
--   - Added global marker hotkey: press while recording to log timestamps, applied on import as "<title> 1", "<title> 2", ...
--   - Automatically drops a "<title>" project marker at the start of each imported clip.
--   v1.0.0
--   - Initial release.

local r = reaper

if not r.ImGui_CreateContext then
  r.ShowMessageBox("ReaCap requires the ReaImGui extension.", "ReaImGui not found", 0)
  return
end
if not r.JS_VKeys_GetDown then
  r.ShowMessageBox("ReaCap requires the js_ReaScriptAPI extension.\nInstall it from ReaPack (ReaTeam Extensions).", "js_ReaScriptAPI not found", 0)
  return
end

---------------------------------------------------------------------
-- Constants / state
---------------------------------------------------------------------

local SECTION = "ReaCap"
local EXT = "lcf"
local DEFAULT_FPS = 30
local IDC_STOP = 1002 -- LICEcap resource.h
local IS_MAC = r.GetOS():match("OSX") ~= nil or r.GetOS():match("macOS") ~= nil
local SEP = IS_MAC and "/" or "\\"

-- ReaperTools palette, 0xRRGGBBAA
local C = {
  WindowBg = 0x1C1C21FF, ChildBg = 0x292930FF, FrameBg = 0x17171BFF,
  Button = 0x3D4757FF, ButtonHovered = 0x4A5566FF, ButtonActive = 0x2E7FB4FF,
  Accent = 0x59BFFFFF, Text = 0xB3B3BFFF, TextDim = 0x6E6E7AFF, Ok = 0x5BD68CFF, Warn = 0xE06060FF,
}

local script_dir = (debug.getinfo(1, "S").source:match("^@(.*[\\/])") or ""):gsub("[\\/]", SEP)

-- Bundled copy first (ReaPack puts it in ReaCap/ next to the script), then an optional
-- ExtState "exe" override, then a normal install (no silent mode there).
local function find_exe()
  local cands = IS_MAC and {
    r.GetExtState(SECTION, "exe"),
    script_dir .. "ReaCap/ReaCap.app/Contents/MacOS/licecap",
    script_dir .. "ReaCap/LICEcap.app/Contents/MacOS/licecap",
    "/Applications/LICEcap.app/Contents/MacOS/licecap",
  } or {
    r.GetExtState(SECTION, "exe"),
    script_dir .. "ReaCap\\licecap.exe",
    "C:\\Program Files (x86)\\LICEcap\\licecap.exe",
    "C:\\Program Files\\LICEcap\\licecap.exe",
  }
  for _, p in ipairs(cands) do
    if p ~= "" and r.file_exists(p) then return p end
  end
end

local ctx = r.ImGui_CreateContext("ReaCap")
local vk = tonumber(r.GetExtState(SECTION, "vk")) or 0
local marker_vk = tonumber(r.GetExtState(SECTION, "marker_vk")) or 0
local fps = tonumber(r.GetExtState(SECTION, "fps")) or DEFAULT_FPS
local title_txt = r.GetExtState(SECTION, "title") or ""
local use_title_frame = r.GetExtState(SECTION, "title_frame") == "1"
local big_font = r.GetExtState(SECTION, "big_font") == "1"
local title_sec = tonumber(r.GetExtState(SECTION, "title_sec")) or 1.8
local title_as_name = r.GetExtState(SECTION, "title_as_name") == "1"
local show_elapsed = r.GetExtState(SECTION, "elapsed") == "1"
local show_mouse = r.GetExtState(SECTION, "mouse") == "1"
local use_autostop = r.GetExtState(SECTION, "autostop") == "1"
local autostop_sec = tonumber(r.GetExtState(SECTION, "autostop_sec")) or 10.0
local status = ""
local armed = false
local hwnd, job, exe_path, rc_text -- LICEcap window; { track, pos, name } while recording
local capturing_key, last_poll = nil, r.time_precise()

local function save_ext(k, v) r.SetExtState(SECTION, k, tostring(v), true) end
local function sanitize_name(s)
  return (s:gsub('[\\/:*?"<>|%c]+', "_"):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- js_ReaScriptAPI string getters differ in return shape across versions: take the string one
local function str(a, b) return type(b) == "string" and b or type(a) == "string" and a or "" end
local function stopped() return str(r.JS_Window_GetTitle(hwnd, "")):find("[stopped]", 1, true) end

local VK_NAMES = {
  [0x08] = "Backspace", [0x09] = "Tab", [0x0C] = "Clear", [0x0D] = "Enter",
  [0x10] = "Shift", [0x11] = "Ctrl", [0x12] = "Alt", [0x13] = "Pause", [0x14] = "Caps Lock",
  [0x1B] = "Esc", [0x20] = "Space", [0x21] = "Page Up", [0x22] = "Page Down",
  [0x23] = "End", [0x24] = "Home", [0x25] = "Left", [0x26] = "Up", [0x27] = "Right", [0x28] = "Down",
  [0x2C] = "Print Screen", [0x2D] = "Insert", [0x2E] = "Delete",
  [0x5B] = "LWin", [0x5C] = "RWin", [0x5D] = "Menu",
  [0x6A] = "Num *", [0x6B] = "Num +", [0x6C] = "Num Sep", [0x6D] = "Num -", [0x6E] = "Num .", [0x6F] = "Num /",
  [0x90] = "Num Lock", [0x91] = "Scroll Lock",
  [0xA0] = "LShift", [0xA1] = "RShift", [0xA2] = "LCtrl", [0xA3] = "RCtrl", [0xA4] = "LAlt", [0xA5] = "RAlt",
  [0xA6] = "Back", [0xA7] = "Forward", [0xA8] = "Refresh", [0xA9] = "Stop",
  [0xAA] = "Search", [0xAB] = "Favorites", [0xAC] = "Home",
  [0xAD] = "Vol Mute", [0xAE] = "Vol Down", [0xAF] = "Vol Up",
  [0xB0] = "Next Track", [0xB1] = "Prev Track", [0xB2] = "Media Stop", [0xB3] = "Play/Pause",
  [0xBA] = ";", [0xBB] = "=", [0xBC] = ",", [0xBD] = "-", [0xBE] = ".", [0xBF] = "/", [0xC0] = "`",
  [0xDB] = "[", [0xDC] = "\\", [0xDD] = "]", [0xDE] = "'", [0xE2] = "\\",
}

local function key_name(k)
  if k == 0 then return "(none)" end
  if VK_NAMES[k] then return VK_NAMES[k] end
  if (k >= 0x30 and k <= 0x39) or (k >= 0x41 and k <= 0x5A) then return string.char(k) end
  if k >= 0x70 and k <= 0x87 then return "F" .. (k - 0x6F) end
  if k >= 0x60 and k <= 0x69 then return "Num " .. (k - 0x60) end
  return string.format("VK 0x%02X", k)
end

---------------------------------------------------------------------
-- LICEcap control
---------------------------------------------------------------------

local function beside_exe(name) return (exe_path:gsub("[^\\/]+$", name)) end

-- Cross-platform stop/quit signal (polled in WM_TIMER); Win32 also gets immediate WM_COMMAND/WM_CLOSE.
local function send_cmd(cmd)
  if exe_path then
    local f = io.open(beside_exe("licecap_cmd.txt"), "w")
    if f then f:write(cmd .. "\n"); f:close() end
  end
  if not IS_MAC and hwnd and r.JS_Window_IsWindow(hwnd) then
    if cmd == "stop" then r.JS_WindowMessage_Post(hwnd, "WM_COMMAND", IDC_STOP, 0, 0, 0)
    elseif cmd == "quit" then
      if job then r.JS_WindowMessage_Post(hwnd, "WM_COMMAND", IDC_STOP, 0, 0, 0) end
      r.JS_WindowMessage_Post(hwnd, "WM_CLOSE", 0, 0, 0, 0)
    end
  end
end

-- The patched LICEcap reads licecap_rc.txt (vk, dir, ext, fps, prefs, titlems, stopms,
-- title, filename prefix, marker_vk) beside its exe. Rewritten whenever any setting or project changes.
local function sync_rc()
  local _, proj = r.EnumProjects(-1)
  local dir = (proj ~= "" and proj:match("^(.*)[\\/]") or r.GetProjectPath("")) .. SEP .. "Video"
  local prefs = (use_title_frame and 1 or 0) + (big_font and 2 or 0)
    + (show_mouse and 4 or 0) + (show_elapsed and 8 or 0) + (use_autostop and 64 or 0)
  local title_clean = title_txt:gsub("[\r\n]+", " ")
  local prefix = title_as_name and sanitize_name(title_clean) or ""
  local text = table.concat({
    vk, dir, EXT, fps, prefs,
    math.floor(title_sec * 1000 + 0.5),
    math.floor(autostop_sec * 1000 + 0.5),
    title_clean, prefix, marker_vk,
  }, "\n") .. "\n"
  if text == rc_text then return end
  r.RecursiveCreateDirectory(dir, 0)
  local f = io.open(beside_exe("licecap_rc.txt"), "w")
  if f then f:write(text); f:close(); rc_text = text end
end

local function read_markers() -- LICEcap appends marker timestamps (ms) to licecap_markers.txt
  local out = {}
  local f = io.open(beside_exe("licecap_markers.txt"), "r")
  if not f then return out end
  for line in f:lines() do
    local ms = tonumber(line)
    if ms then out[#out + 1] = ms / 1000 end
  end
  f:close()
  return out
end

local function last_file() -- LICEcap stores the file it just recorded as lastfn in its ini
  local f = io.open(beside_exe("licecap.ini"), "r")
  if not f then return end
  local t = f:read("*a"); f:close()
  return t:match("lastfn=([^\r\n]+)")
end

local function arm()
  local exe = find_exe()
  if not exe then
    status = IS_MAC and "ReaCap.app not found. Reinstall ReaCap with ReaPack." or "licecap.exe not found. Reinstall ReaCap with ReaPack."
    return
  end
  exe_path, rc_text, hwnd, job = exe, nil, nil, nil
  local ini = beside_exe("licecap.ini") -- LICEcap only uses an ini that already exists beside the exe
  if not r.file_exists(ini) then local f = io.open(ini, "w"); if f then f:close() end end
  os.remove(beside_exe("licecap_cmd.txt"))
  sync_rc()
  r.ExecProcess('"' .. exe .. '"', -1)
  armed, status = true, "Waiting for ReaCap..."
end

local function disarm()
  if armed then send_cmd("quit") end
  armed, hwnd, job = false, nil, nil
end

local function import(path, j)
  local src = r.PCM_Source_CreateFromFile(path)
  local len = src and r.GetMediaSourceLength(src) or 0
  if len <= 0 then status = "Saved " .. path .. " but REAPER cannot read it." return end
  if not r.ValidatePtr2(0, j.track, "MediaTrack*") then status = "Track was deleted. Clip kept at " .. path return end
  r.Undo_BeginBlock()
  r.PreventUIRefresh(1)
  local ok, err = pcall(function()
    local item = r.AddMediaItemToTrack(j.track)
    r.SetMediaItemInfo_Value(item, "D_POSITION", j.pos)
    r.SetMediaItemInfo_Value(item, "D_LENGTH", len)
    local take = r.AddTakeToMediaItem(item)
    r.SetMediaItemTake_Source(take, src)
    r.GetSetMediaItemTakeInfo_String(take, "P_NAME", path:match("[^\\/]+$"), true)
    local markers = read_markers()
    r.AddProjectMarker2(0, false, j.pos, 0, j.name, -1, 0)
    for i, dt in ipairs(markers) do
      r.AddProjectMarker2(0, false, j.pos + math.min(dt, len), 0, j.name .. " " .. i, -1, 0)
    end
    r.SetEditCurPos(j.pos + len, true, false)
    r.UpdateItemInProject(item)
    return #markers
  end)
  r.PreventUIRefresh(-1)
  r.UpdateArrange()
  r.Undo_EndBlock("ReaCap: import clip", -1)
  if not ok then error(err, 0) end
  local n = err
  status = n > 0
    and string.format("Imported %.1fs clip (+%d marker%s).", len, n, n == 1 and "" or "s")
    or string.format("Imported %.1fs clip.", len)
end

-- Runs every frame while armed. LICEcap owns the hotkeys; we watch its window title.
local function step()
  if hwnd and not r.JS_Window_IsWindow(hwnd) then armed, hwnd, job, status = false, nil, nil, "LICEcap was closed." return end
  if not hwnd then
    local h = r.JS_Window_Find("ReaCap [stopped]", false)
    if not h or h == 0 then h = r.JS_Window_Find("LICEcap", false) end
    if h and h ~= 0 then hwnd, status = h, "Armed. Position the capture frame, then press the hotkey." end
    return
  end
  sync_rc()
  local rec = not stopped()
  if rec and not job then
    local tr = r.GetSelectedTrack(0, 0)
    if tr then
      local base = title_txt:gsub("[\r\n]+", " "):match("^%s*(.-)%s*$")
      job = {
        track = tr,
        pos = r.GetCursorPosition(),
        name = base ~= "" and base or "ReaCap",
      }
      status = "Recording... press the hotkey to stop."
    else
      send_cmd("stop")
      status = "Select a track first."
    end
  elseif not rec and job then
    local j, path = job, last_file()
    job = nil
    if path then import(path, j) else status = "Could not find the recorded file." end
  end
end

---------------------------------------------------------------------
-- UI
---------------------------------------------------------------------

local W, H = 420, 560
local L = { gutter = 8, pad = 14 }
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
    { r.ImGui_Col_SliderGrab(), C.Accent }, { r.ImGui_Col_CheckMark(), C.Accent },
    { r.ImGui_Col_FrameBg(), C.FrameBg }, { r.ImGui_Col_FrameBgHovered(), C.Button },
    { r.ImGui_Col_FrameBgActive(), C.ButtonHovered },
  }
  for _, kv in ipairs(cols) do r.ImGui_PushStyleColor(ctx, kv[1], kv[2]) end
  THEME_COLORS = #cols
end

local function pop_theme()
  r.ImGui_PopStyleColor(ctx, THEME_COLORS)
  r.ImGui_PopStyleVar(ctx, THEME_VARS)
end

local function row(label, ok, text)
  r.ImGui_TextColored(ctx, ok and C.Ok or C.Warn, ok and "●" or "○")
  r.ImGui_SameLine(ctx)
  r.ImGui_Text(ctx, label)
  r.ImGui_SameLine(ctx, 110)
  r.ImGui_TextColored(ctx, ok and C.Text or C.Warn, text)
end

local function draw()
  r.ImGui_SeparatorText(ctx, "Target")
  local tr = r.GetSelectedTrack(0, 0)
  local name = tr and select(2, r.GetTrackName(tr)) or ""
  row("Track", tr ~= nil, tr and name or "select a track")
  row("Position", true, r.format_timestr_pos(r.GetCursorPosition(), "", 5) .. " (edit cursor)")

  r.ImGui_SeparatorText(ctx, "Hotkeys")
  local key_w = (r.ImGui_GetContentRegionAvail(ctx) - L.gutter) / 2
  r.ImGui_BeginDisabled(ctx, armed)
  local rec_lbl = capturing_key == "rec" and "Press a key..." or ("Record: " .. key_name(vk))
  if r.ImGui_Button(ctx, rec_lbl .. "##key", key_w, 0) then capturing_key = "rec" end
  r.ImGui_SameLine(ctx)
  local mrk_lbl = capturing_key == "marker" and "Press a key..." or ("Marker: " .. key_name(marker_vk))
  if r.ImGui_Button(ctx, mrk_lbl .. "##mkey", key_w, 0) then capturing_key = "marker" end
  if r.ImGui_IsItemClicked(ctx, 1) then marker_vk = 0; save_ext("marker_vk", 0) end
  r.ImGui_EndDisabled(ctx)
  r.ImGui_TextDisabled(ctx, "Global while armed. Right-click Marker to clear.")

  r.ImGui_SeparatorText(ctx, "Title")
  r.ImGui_SetNextItemWidth(ctx, -1)
  local ch_t, v_t = r.ImGui_InputTextWithHint(ctx, "##title", "Clip title (optional)", title_txt)
  if ch_t then title_txt = v_t; save_ext("title", title_txt) end

  local ch_fn, v_fn = r.ImGui_Checkbox(ctx, "Use title as filename prefix", title_as_name)
  if ch_fn then title_as_name = v_fn; save_ext("title_as_name", v_fn and 1 or 0) end

  local ch_tf, v_tf = r.ImGui_Checkbox(ctx, "Title frame", use_title_frame)
  if ch_tf then use_title_frame = v_tf; save_ext("title_frame", v_tf and 1 or 0) end
  r.ImGui_BeginDisabled(ctx, not use_title_frame)
  r.ImGui_SameLine(ctx)
  r.ImGui_SetNextItemWidth(ctx, 110)
  local ch_ts, v_ts = r.ImGui_SliderDouble(ctx, "##tsec", title_sec, 0.2, 5.0, "%.1f s")
  if r.ImGui_IsItemClicked(ctx, 1) then title_sec = 1.8; save_ext("title_sec", title_sec) end
  if ch_ts then title_sec = v_ts; save_ext("title_sec", title_sec) end
  r.ImGui_SameLine(ctx)
  local ch_bf, v_bf = r.ImGui_Checkbox(ctx, "Big font", big_font)
  if ch_bf then big_font = v_bf; save_ext("big_font", v_bf and 1 or 0) end
  r.ImGui_EndDisabled(ctx)

  r.ImGui_SeparatorText(ctx, "Options")
  local ch_el, v_el = r.ImGui_Checkbox(ctx, "Show elapsed time", show_elapsed)
  if ch_el then show_elapsed = v_el; save_ext("elapsed", v_el and 1 or 0) end
  r.ImGui_SameLine(ctx)
  local ch_ms, v_ms = r.ImGui_Checkbox(ctx, "Show mouse clicks", show_mouse)
  if ch_ms then show_mouse = v_ms; save_ext("mouse", v_ms and 1 or 0) end

  local ch_as, v_as = r.ImGui_Checkbox(ctx, "Auto-stop after", use_autostop)
  if ch_as then use_autostop = v_as; save_ext("autostop", v_as and 1 or 0) end
  r.ImGui_BeginDisabled(ctx, not use_autostop)
  r.ImGui_SameLine(ctx)
  r.ImGui_SetNextItemWidth(ctx, -1)
  local ch_ass, v_ass = r.ImGui_SliderDouble(ctx, "##asec", autostop_sec, 1.0, 120.0, "%.1f s")
  if r.ImGui_IsItemClicked(ctx, 1) then autostop_sec = 10.0; save_ext("autostop_sec", autostop_sec) end
  if ch_ass then autostop_sec = v_ass; save_ext("autostop_sec", autostop_sec) end
  r.ImGui_EndDisabled(ctx)

  r.ImGui_SeparatorText(ctx, "Capture")
  r.ImGui_SetNextItemWidth(ctx, -1)
  local ch, v = r.ImGui_SliderInt(ctx, "##fps", fps, 8, 60, "Max FPS: %d")
  if r.ImGui_IsItemClicked(ctx, 1) then fps = DEFAULT_FPS; save_ext("fps", fps) end
  if ch then fps = v; save_ext("fps", fps) end
  r.ImGui_BeginDisabled(ctx, not armed and vk == 0)
  if armed then
    if r.ImGui_Button(ctx, "Disarm", -1, 36) then disarm() end
  else
    r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), C.ButtonActive)
    if r.ImGui_Button(ctx, "Arm (open capture frame)", -1, 36) then arm() end
    r.ImGui_PopStyleColor(ctx)
  end
  r.ImGui_EndDisabled(ctx)
  if vk == 0 and not armed then r.ImGui_TextDisabled(ctx, "Set a hotkey first.") end
  if status ~= "" then r.ImGui_TextWrapped(ctx, status) end
end

local function loop()
  if capturing_key then -- hotkey capture (GetDown reports presses since the last poll)
    local pressed = r.JS_VKeys_GetDown(last_poll)
    if pressed then
      for k = 8, 254 do
        if (pressed:byte(k) or 0) ~= 0 then
          if k ~= 0x1B then
            if capturing_key == "rec" then vk = k; save_ext("vk", k)
            else marker_vk = k; save_ext("marker_vk", k) end
          end
          capturing_key = nil
          break
        end
      end
    end
  end
  last_poll = r.time_precise()
  if armed then step() end

  push_theme()
  r.ImGui_SetNextWindowSize(ctx, W, H, r.ImGui_Cond_FirstUseEver())
  local vis, open = r.ImGui_Begin(ctx, "ReaCap v1.1.2", true, r.ImGui_WindowFlags_NoCollapse())
  if vis then
    draw()
    r.ImGui_End(ctx)
  end
  pop_theme()
  if open then r.defer(loop) else disarm() end
end

r.atexit(disarm)
r.defer(loop)
