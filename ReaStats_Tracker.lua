-- @description ReaStats Tracker — background render-gated VST/FX usage tracker
-- @version 1.0.5
-- @author Ed
-- @about
--   Optional always-on background toggle script (register as a startup action if desired).
--   Separates FX experimentation from committed use by treating a REAPER render as the
--   commit boundary:
--     - FX added to a track/master/take enters the "audition" pool.
--     - FX removed before any render occurs counts as "abandoned" (failed experiment).
--     - FX present (including bypassed) when a render finishes counts as "committed",
--       recording render events for trends and same-track FX pairs for chain analysis.
--   Read-only on the project. Appends stats to <REAPER Resource Path>/Data/ReaStats.csv.
--   Zero dependencies beyond REAPER.

local r = reaper

local SECTION = "ReaStats"
local DATA_PATH = r.GetResourcePath() .. "/Data/ReaStats.csv"
local CSV_HEADER = "ts,event,render_id,project,fx_key,fx_name,vendor,fmt,pair_key\n"
local POLL_SEC = 0.5
local HEARTBEAT_SEC = 2.0
local WRAPPED_CHECK_SEC = 30.0

local _, script_path, sect_id, cmd_id = r.get_action_context()
local OVERVIEW_PATH = (script_path:match("^(.*[\\/])") or "") .. "ReaStats_Overview.lua"

-- =========================================================================
-- FX NAME NORMALIZATION
-- =========================================================================
local function parse_fx_name(raw)
  if not raw or raw == "" then return nil end
  local fmt, rest = raw:match("^([%w%d]+):%s*(.+)$")
  if not fmt then fmt, rest = "Other", raw end
  local clean = rest:gsub("%s*%b[]%s*$", "")
  local vendor = clean:match("%(([^()]+)%)%s*$")
  local display = vendor and clean:gsub("%s*%([^()]+%)%s*$", "") or clean
  if display == "" then display = rest end
  -- Strip common channel count suffixes like "(8ch)" before vendor parse if nested
  if vendor and vendor:match("^%d+%s*out$") or (vendor and vendor:match("^%d+ch$")) then
    local inner = display:match("%(([^()]+)%)%s*$")
    if inner then
      vendor = inner
      display = display:gsub("%s*%([^()]+%)%s*$", "")
    else
      vendor = nil
    end
  end
  local key = fmt .. ": " .. rest
  return key, display, vendor or "", fmt
end

local function get_track_fx_canonical(tr, idx)
  local ok, name = r.TrackFX_GetNamedConfigParm(tr, idx, "fx_name")
  if not ok or name == "" then
    _, name = r.TrackFX_GetFXName(tr, idx, "")
  end
  return name
end

local function get_take_fx_canonical(take, idx)
  local ok, name = r.TakeFX_GetNamedConfigParm(take, idx, "fx_name")
  if not ok or name == "" then
    _, name = r.TakeFX_GetFXName(take, idx, "")
  end
  return name
end

-- =========================================================================
-- PERSISTENCE (append-only CSV log in <ResourcePath>/Data/ReaStats.csv)
-- =========================================================================
local function csv_esc(v)
  local s = tostring(v or ""):gsub("[\r\n]+", " ")
  if s:find('[,"]') then return '"' .. s:gsub('"', '""') .. '"' end
  return s
end

local function csv_row(ts, ev, rid, proj, key, name, vendor, fmt, pair_key)
  return table.concat({
    tostring(ts), ev, csv_esc(rid), csv_esc(proj),
    csv_esc(key), csv_esc(name), csv_esc(vendor), csv_esc(fmt), csv_esc(pair_key),
  }, ",") .. "\n"
end

local function append_csv(rows)
  if #rows == 0 then return false end
  r.RecursiveCreateDirectory(r.GetResourcePath() .. "/Data", 0)
  local need_header = true
  local check = io.open(DATA_PATH, "r")
  if check then
    local sz = check:seek("end") or 0
    check:close()
    need_header = (sz == 0)
  end
  local f = io.open(DATA_PATH, "a")
  if not f then return false end
  if need_header then f:write(CSV_HEADER) end
  f:write(table.concat(rows))
  f:close()
  r.SetExtState(SECTION, "db_rev", tostring(os.time()) .. "_" .. tostring(math.floor(r.time_precise() * 1000)), false)
  return true
end

local function current_project_name()
  local _, pfn = r.EnumProjects(-1)
  return pfn:match("([^\\/]+)%.rpp$") or pfn:match("([^\\/]+)$") or "Unsaved"
end

-- =========================================================================
-- PROJECT FX SNAPSHOT (read-only)
-- =========================================================================
-- Returns:
--   by_guid: [guid] = raw_fx_name
--   chains:  array of arrays of raw_fx_name (one per track/master/take with >= 1 FX)
local function snapshot_project()
  local by_guid = {}
  local chains = {}

  local function scan_track(tr)
    if not tr then return end
    local chain = {}
    local n = r.TrackFX_GetCount(tr)
    for i = 0, n - 1 do
      local guid = r.TrackFX_GetFXGUID(tr, i)
      local name = get_track_fx_canonical(tr, i)
      if guid and name and name ~= "" then
        by_guid[guid] = name
        chain[#chain + 1] = name
      end
    end
    if #chain > 0 then chains[#chains + 1] = chain end

    -- Take FX on items belonging to this track
    local item_cnt = r.CountTrackMediaItems(tr)
    for ii = 0, item_cnt - 1 do
      local item = r.GetTrackMediaItem(tr, ii)
      local take = item and r.GetActiveTake(item)
      if take then
        local tn = r.TakeFX_GetCount(take)
        if tn > 0 then
          local tchain = {}
          for fi = 0, tn - 1 do
            local guid = r.TakeFX_GetFXGUID(take, fi)
            local name = get_take_fx_canonical(take, fi)
            if guid and name and name ~= "" then
              by_guid[guid] = name
              tchain[#tchain + 1] = name
            end
          end
          if #tchain > 0 then chains[#chains + 1] = tchain end
        end
      end
    end
  end

  scan_track(r.GetMasterTrack(0))
  local tr_cnt = r.CountTracks(0)
  for i = 0, tr_cnt - 1 do
    scan_track(r.GetTrack(0, i))
  end

  return by_guid, chains
end

-- =========================================================================
-- RUNTIME STATE
-- =========================================================================
local proj_ptr, proj_path = r.EnumProjects(-1)
local last_scc = r.GetProjectStateChangeCount(0)
local was_rendering = false
local last_poll = 0
local last_heartbeat = 0
local last_reset_seq = r.GetExtState(SECTION, "reset_seq")
local render_seq = 0

-- Session-local FX tracking:
--   known[guid] = { key, name, vendor, fmt, committed = bool }
-- FX already present when the project loads are treated as committed=true so
-- deleting old FX from a reopened project doesn't inflate "abandoned".
local known = {}

local function seed_known()
  known = {}
  local by_guid = snapshot_project()
  for guid, raw in pairs(by_guid) do
    local key, name, vendor, fmt = parse_fx_name(raw)
    if key then
      known[guid] = { key = key, name = name, vendor = vendor, fmt = fmt, committed = true }
    end
  end
end

local function is_rendering_now()
  return r.EnumProjects(0x40000000) ~= nil
end

local function record_render_commit()
  local now = os.time()
  local by_guid, chains = snapshot_project()
  local seen_keys = {}
  local meta = {}
  local rows = {}
  local proj = current_project_name()
  render_seq = render_seq + 1
  local rid = tostring(now) .. "_" .. tostring(render_seq)

  for guid, raw in pairs(by_guid) do
    local key, name, vendor, fmt = parse_fx_name(raw)
    if key then
      meta[key] = { name = name, vendor = vendor, fmt = fmt }
      -- Count each plugin once per render event (prevents 20 tracks of ReaEQ from skewing one render)
      -- ponytail: unique-per-render keeps survival rate meaningful; track raw instance count later if needed
      if not seen_keys[key] then
        seen_keys[key] = true
        rows[#rows + 1] = csv_row(now, "commit", rid, proj, key, name, vendor, fmt, "")
      end
      if known[guid] then
        known[guid].committed = true
      else
        known[guid] = { key = key, name = name, vendor = vendor, fmt = fmt, committed = true }
      end
    end
  end

  -- Record co-occurring pairs within each track/master/take chain
  for _, chain in ipairs(chains) do
    local uniq = {}
    local list = {}
    for _, raw in ipairs(chain) do
      local key = parse_fx_name(raw)
      if key and not uniq[key] then
        uniq[key] = true
        list[#list + 1] = key
      end
    end
    table.sort(list)
    for i = 1, #list - 1 do
      local m = meta[list[i]] or {}
      for j = i + 1, #list do
        rows[#rows + 1] = csv_row(now, "pair", rid, proj, list[i], m.name, m.vendor, m.fmt, list[j])
      end
    end
  end

  append_csv(rows)
end

local function diff_project_fx()
  local now = os.time()
  local by_guid = snapshot_project()
  local proj = current_project_name()
  local rows = {}

  -- Detect newly added FX -> enters audition pool (committed = false)
  for guid, raw in pairs(by_guid) do
    if not known[guid] then
      local key, name, vendor, fmt = parse_fx_name(raw)
      if key then
        known[guid] = { key = key, name = name, vendor = vendor, fmt = fmt, committed = false }
        rows[#rows + 1] = csv_row(now, "audition", "", proj, key, name, vendor, fmt, "")
      end
    end
  end

  -- Detect removed FX -> if never survived a render, mark abandoned
  for guid, info in pairs(known) do
    if not by_guid[guid] then
      if not info.committed then
        rows[#rows + 1] = csv_row(now, "abandoned", "", proj, info.key, info.name, info.vendor, info.fmt, "")
      end
      known[guid] = nil
    end
  end

  append_csv(rows)
end

-- =========================================================================
-- REAPER WRAPPED AUTO-POPUP SCHEDULER
-- =========================================================================
local function days_in_month(y, m)
  return os.date("*t", os.time({ year = y, month = m + 1, day = 0, hour = 12 })).day
end

local function advance_ymd(ymd, rep)
  local y, m, d = ymd:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  if not y then return nil end
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if rep == "weekly" then
    return os.date("%Y-%m-%d", os.time({ year = y, month = m, day = d + 7, hour = 12 }))
  elseif rep == "monthly" or rep == "quarterly" then
    m = m + (rep == "quarterly" and 3 or 1)
    while m > 12 do m = m - 12; y = y + 1 end
    d = math.min(d, days_in_month(y, m))
  elseif rep == "yearly" then
    y = y + 1
    d = math.min(d, days_in_month(y, m))
  else
    return nil
  end
  return string.format("%04d-%02d-%02d", y, m, d)
end

local function overview_running()
  local hb = tonumber(r.GetExtState(SECTION, "overview_hb")) or 0
  return hb > 0 and (r.time_precise() - hb) < 5.0
end

local function check_wrapped_schedule()
  if r.GetExtState(SECTION, "wrapped_enabled") ~= "1" then return end
  local target = r.GetExtState(SECTION, "wrapped_date")
  if not target:match("^%d%d%d%d%-%d%d%-%d%d$") then return end
  local today = os.date("%Y-%m-%d")
  if today < target then return end

  local rep = r.GetExtState(SECTION, "wrapped_repeat")
  if rep == "" or rep == "once" then
    r.SetExtState(SECTION, "wrapped_enabled", "0", true)
  else
    local next_d = target
    for _ = 1, 500 do -- ponytail: guard against bad system clock
      local adv = advance_ymd(next_d, rep)
      if not adv then break end
      next_d = adv
      if next_d > today then break end
    end
    r.SetExtState(SECTION, "wrapped_date", next_d, true)
  end

  if not overview_running() and OVERVIEW_PATH ~= "" then
    local ov_cmd = r.AddRemoveReaScript(true, 0, OVERVIEW_PATH, true)
    if ov_cmd and ov_cmd ~= 0 then r.Main_OnCommand(ov_cmd, 0) end
  end
end

-- =========================================================================
-- MAIN LOOP
-- =========================================================================
seed_known()
r.SetToggleCommandState(sect_id, cmd_id, 1)
r.RefreshToolbar2(sect_id, cmd_id)
r.SetExtState(SECTION, "tracker_hb", tostring(r.time_precise()), false)
local last_wrapped_check = -WRAPPED_CHECK_SEC -- check immediately on start

local function loop()
  local t = r.time_precise()

  -- Heartbeat for ReaStats_Overview status indicator
  if t - last_heartbeat >= HEARTBEAT_SEC then
    last_heartbeat = t
    r.SetExtState(SECTION, "tracker_hb", tostring(t), false)
  end

  if t - last_wrapped_check >= WRAPPED_CHECK_SEC then
    last_wrapped_check = t
    check_wrapped_schedule()
  end

  -- Render state checked every frame so fast renders aren't missed
  local rendering = is_rendering_now()
  if rendering then
    was_rendering = true
  elseif was_rendering then
    was_rendering = false
    record_render_commit()
  end

  -- Throttled project FX diffing
  if t - last_poll >= POLL_SEC then
    last_poll = t
    local rseq = r.GetExtState(SECTION, "reset_seq")
    if rseq ~= last_reset_seq then
      last_reset_seq = rseq
      seed_known()
    end
    local cur_proj, cur_path = r.EnumProjects(-1)
    if cur_proj ~= proj_ptr or cur_path ~= proj_path then
      -- Project tab switched or new project opened: re-seed without marking old project's FX abandoned
      proj_ptr, proj_path = cur_proj, cur_path
      last_scc = r.GetProjectStateChangeCount(0)
      seed_known()
    else
      local scc = r.GetProjectStateChangeCount(0)
      if scc ~= last_scc then
        last_scc = scc
        diff_project_fx()
      end
    end
  end

  r.defer(loop)
end

r.atexit(function()
  r.SetToggleCommandState(sect_id, cmd_id, 0)
  r.RefreshToolbar2(sect_id, cmd_id)
  r.SetExtState(SECTION, "tracker_hb", "0", false)
end)

r.defer(loop)
