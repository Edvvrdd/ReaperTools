-- @description ReaStats Tracker — background render-gated VST/FX usage tracker
-- @version 1.0.0
-- @author Ed
-- @about
--   Optional always-on background toggle script (register as a startup action if desired).
--   Separates FX experimentation from committed use by treating a REAPER render as the
--   commit boundary:
--     - FX added to a track/master/take enters the "audition" pool.
--     - FX removed before any render occurs counts as "abandoned" (failed experiment).
--     - FX present (including bypassed) when a render finishes counts as "committed",
--       recording render events for trends and same-track FX pairs for chain analysis.
--   Read-only on the project. Writes stats to <REAPER Resource Path>/Data/ReaStats.lua.
--   Zero dependencies beyond REAPER.

local r = reaper

local SECTION = "ReaStats"
local DATA_PATH = r.GetResourcePath() .. "/Data/ReaStats.lua"
local POLL_SEC = 0.5
local HEARTBEAT_SEC = 2.0

local _, _, sect_id, cmd_id = r.get_action_context()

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
-- PERSISTENCE (atomic Lua table file in <ResourcePath>/Data/ReaStats.lua)
-- =========================================================================
local function new_db()
  return {
    version = 1,
    total_renders = 0,
    plugins = {}, -- [key] = { name, vendor, fmt, committed, abandoned, auditions, first_seen, last_committed, last_seen }
    events = {},  -- { ts, proj, fx = { key1, key2, ... } }
    pairs = {},   -- ["keyA\tkeyB"] = count (sorted pair, same track at render)
  }
end

local function load_db()
  local f = io.open(DATA_PATH, "r")
  if not f then return new_db() end
  local src = f:read("*a")
  f:close()
  if not src or src == "" then return new_db() end
  local fn = load(src, "ReaStats.lua", "t", {})
  if not fn then return new_db() end
  local ok, data = pcall(fn)
  if not ok or type(data) ~= "table" then return new_db() end
  data.plugins = data.plugins or {}
  data.events = data.events or {}
  data.pairs = data.pairs or {}
  data.total_renders = data.total_renders or 0
  return data
end

local function serialize_val(v, out)
  local t = type(v)
  if t == "number" then
    out[#out + 1] = tostring(v)
  elseif t == "boolean" then
    out[#out + 1] = v and "true" or "false"
  elseif t == "string" then
    out[#out + 1] = string.format("%q", v)
  elseif t == "table" then
    out[#out + 1] = "{"
    local n = #v
    if n > 0 then
      for i = 1, n do
        if i > 1 then out[#out + 1] = "," end
        serialize_val(v[i], out)
      end
    else
      local first = true
      for k, val in pairs(v) do
        if not first then out[#out + 1] = "," end
        first = false
        out[#out + 1] = "["
        serialize_val(k, out)
        out[#out + 1] = "]="
        serialize_val(val, out)
      end
    end
    out[#out + 1] = "}"
  else
    out[#out + 1] = "nil"
  end
end

local function save_db(db)
  r.RecursiveCreateDirectory(r.GetResourcePath() .. "/Data", 0)
  local out = { "return " }
  serialize_val(db, out)
  local tmp = DATA_PATH .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then return false end
  f:write(table.concat(out))
  f:close()
  os.remove(DATA_PATH)
  os.rename(tmp, DATA_PATH)
  r.SetExtState(SECTION, "db_rev", tostring(os.time()) .. "_" .. tostring(db.total_renders), false)
  return true
end

local function touch_plugin(db, raw_name, now)
  local key, display, vendor, fmt = parse_fx_name(raw_name)
  if not key then return nil end
  local p = db.plugins[key]
  if not p then
    p = {
      name = display,
      vendor = vendor,
      fmt = fmt,
      committed = 0,
      abandoned = 0,
      auditions = 0,
      first_seen = now,
      last_committed = 0,
      last_seen = now,
    }
    db.plugins[key] = p
  else
    p.last_seen = now
  end
  return key, p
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
local db = load_db()
local proj_ptr, proj_path = r.EnumProjects(-1)
local last_scc = r.GetProjectStateChangeCount(0)
local was_rendering = false
local last_poll = 0
local last_heartbeat = 0
local dirty = false

-- Session-local FX tracking:
--   known[guid] = { key = ..., raw = ..., committed = bool }
-- FX already present when the project loads are treated as committed=true so
-- deleting old FX from a reopened project doesn't inflate "abandoned".
local known = {}

local function seed_known()
  known = {}
  local by_guid = snapshot_project()
  for guid, raw in pairs(by_guid) do
    local key = parse_fx_name(raw)
    if key then
      known[guid] = { key = key, raw = raw, committed = true }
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
  local event_fx = {}

  for guid, raw in pairs(by_guid) do
    local key, p = touch_plugin(db, raw, now)
    if key and p then
      -- Count each plugin once per render event (prevents 20 tracks of ReaEQ from skewing one render)
      -- ponytail: unique-per-render keeps survival rate meaningful; track raw instance count later if needed
      if not seen_keys[key] then
        seen_keys[key] = true
        p.committed = p.committed + 1
        p.last_committed = now
        event_fx[#event_fx + 1] = key
      end
      if known[guid] then
        known[guid].committed = true
      else
        known[guid] = { key = key, raw = raw, committed = true }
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
      for j = i + 1, #list do
        local pk = list[i] .. "\t" .. list[j]
        db.pairs[pk] = (db.pairs[pk] or 0) + 1
      end
    end
  end

  if #event_fx > 0 then
    db.total_renders = db.total_renders + 1
    local _, pfn = r.EnumProjects(-1)
    local pname = pfn:match("([^\\/]+)%.rpp$") or pfn:match("([^\\/]+)$") or "Unsaved"
    db.events[#db.events + 1] = { ts = now, proj = pname, fx = event_fx }
    -- Keep event log bounded to last 5000 renders
    if #db.events > 5000 then
      table.remove(db.events, 1)
    end
    dirty = true
  end
end

local function diff_project_fx()
  local now = os.time()
  local by_guid = snapshot_project()

  -- Detect newly added FX -> enters audition pool (committed = false)
  for guid, raw in pairs(by_guid) do
    if not known[guid] then
      local key, p = touch_plugin(db, raw, now)
      if key and p then
        p.auditions = p.auditions + 1
        known[guid] = { key = key, raw = raw, committed = false }
        dirty = true
      end
    end
  end

  -- Detect removed FX -> if never survived a render, mark abandoned
  for guid, info in pairs(known) do
    if not by_guid[guid] then
      if not info.committed then
        local p = db.plugins[info.key]
        if p then
          p.abandoned = p.abandoned + 1
          dirty = true
        end
      end
      known[guid] = nil
    end
  end
end

-- =========================================================================
-- MAIN LOOP
-- =========================================================================
seed_known()
r.SetToggleCommandState(sect_id, cmd_id, 1)
r.RefreshToolbar2(sect_id, cmd_id)
r.SetExtState(SECTION, "tracker_hb", tostring(r.time_precise()), false)

local function loop()
  local t = r.time_precise()

  -- Heartbeat for ReaStats_Overview status indicator
  if t - last_heartbeat >= HEARTBEAT_SEC then
    last_heartbeat = t
    r.SetExtState(SECTION, "tracker_hb", tostring(t), false)
  end

  -- Render state checked every frame so fast renders aren't missed
  local rendering = is_rendering_now()
  if rendering then
    was_rendering = true
  elseif was_rendering then
    was_rendering = false
    record_render_commit()
    if dirty then save_db(db); dirty = false end
  end

  -- Throttled project FX diffing
  if t - last_poll >= POLL_SEC then
    last_poll = t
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
        if dirty then save_db(db); dirty = false end
      end
    end
  end

  r.defer(loop)
end

r.atexit(function()
  if dirty then save_db(db) end
  r.SetToggleCommandState(sect_id, cmd_id, 0)
  r.RefreshToolbar2(sect_id, cmd_id)
  r.SetExtState(SECTION, "tracker_hb", "0", false)
end)

r.defer(loop)
