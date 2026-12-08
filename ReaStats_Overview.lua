-- @description ReaStats Overview — render-gated VST/FX usage recap & triage dashboard
-- @version 1.0.5
-- @author Ed
-- @about
--   Visualizes data collected by ReaStats_Tracker.lua alongside your installed FX list:
--     - Recap (Wrapped): top workhorse, experiment trap, hidden gems, dust collectors,
--       favorite vendor, and overall survival rate across selectable time windows.
--     - Plugins: sortable triage table (Workhorse / Hidden Gem / Exp. Trap / Dusty) with
--       search and format/status filters.
--     - Trends: weekly render & plugin activity timeline + rising vs cooling plugins.
--     - Chains & Overlap: most frequent same-track FX pairs and category saturation
--       (owned vs actually shipped per FX category).
--   Requires ReaImGui.

local r = reaper

if not r.ImGui_CreateContext then
  r.MB("ReaStats Overview requires ReaImGui (install via ReaPack).", "ReaStats Overview", 0)
  return
end

local SECTION = "ReaStats"
local DATA_PATH = r.GetResourcePath() .. "/Data/ReaStats.csv"
local LEGACY_DATA_PATH = r.GetResourcePath() .. "/Data/ReaStats.lua"

-- =========================================================================
-- PALETTE & LAYOUT CONSTANTS (DESIGN_DOC.md §1, §2, §8)
-- =========================================================================
local C = {
  WindowBg      = 0x1C1C21FF,
  ChildBg       = 0x292930FF,
  FrameBg       = 0x222228FF,
  Border        = 0x3A3A44FF,
  Text          = 0xE8E8EEFF,
  TextDim       = 0x9292A0FF,
  Accent        = 0x59BFFFFF,
  AccentDim     = 0x59BFFF40,
  Button        = 0x2F2F38FF,
  ButtonHovered = 0x3C3C48FF,
  ButtonActive  = 0x4A4A58FF,
  Good          = 0x4CD97BFF,
  Warn          = 0xF5B942FF,
  Bad           = 0xF25F5CFF,
  Muted         = 0x6E6E7CFF,
  BarBg         = 0x18181DFF,
}

local L = { pad = 14, gutter = 8, card_h = 84, chart_h = 150 }

local function push_theme(ctx)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_WindowPadding(), L.pad, 12)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_FramePadding(), 8, 5)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_ItemSpacing(), L.gutter, 7)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_WindowRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_FrameRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_ChildRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_GrabRounding(), 0)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_SeparatorTextBorderSize(), 2)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_SeparatorTextAlign(), 0, 0.5)
  r.ImGui_PushStyleVar(ctx, r.ImGui_StyleVar_SeparatorTextPadding(), 12, 3)

  local cols = {
    { r.ImGui_Col_WindowBg(), C.WindowBg },
    { r.ImGui_Col_ChildBg(), C.ChildBg },
    { r.ImGui_Col_PopupBg(), C.ChildBg },
    { r.ImGui_Col_Border(), C.Border },
    { r.ImGui_Col_Text(), C.Text },
    { r.ImGui_Col_TextDisabled(), C.TextDim },
    { r.ImGui_Col_Button(), C.Button },
    { r.ImGui_Col_ButtonHovered(), C.ButtonHovered },
    { r.ImGui_Col_ButtonActive(), C.ButtonActive },
    { r.ImGui_Col_FrameBg(), C.FrameBg },
    { r.ImGui_Col_FrameBgHovered(), C.Button },
    { r.ImGui_Col_FrameBgActive(), C.ButtonHovered },
    { r.ImGui_Col_SliderGrab(), C.Accent },
    { r.ImGui_Col_CheckMark(), C.Accent },
    { r.ImGui_Col_Header(), C.ButtonHovered },
    { r.ImGui_Col_HeaderHovered(), C.ButtonActive },
    { r.ImGui_Col_HeaderActive(), C.AccentDim },
    { r.ImGui_Col_TableHeaderBg(), C.ChildBg },
    { r.ImGui_Col_TableBorderStrong(), C.Border },
    { r.ImGui_Col_TableBorderLight(), 0x2E2E36FF },
    { r.ImGui_Col_TableRowBg(), 0x00000000 },
    { r.ImGui_Col_TableRowBgAlt(), 0x23232AFF },
  }
  for _, kv in ipairs(cols) do r.ImGui_PushStyleColor(ctx, kv[1], kv[2]) end
  return 10, #cols
end

-- =========================================================================
-- FX PARSING & CATEGORY INFERENCE
-- =========================================================================
local function parse_fx_name(raw)
  if not raw or raw == "" then return nil end
  local fmt, rest = raw:match("^([%w%d]+):%s*(.+)$")
  if not fmt then fmt, rest = "Other", raw end
  local clean = rest:gsub("%s*%b[]%s*$", "")
  local vendor = clean:match("%(([^()]+)%)%s*$")
  local display = vendor and clean:gsub("%s*%([^()]+%)%s*$", "") or clean
  if display == "" then display = rest end
  if vendor and (vendor:match("^%d+%s*out$") or vendor:match("^%d+ch$")) then
    local inner = display:match("%(([^()]+)%)%s*$")
    if inner then
      vendor = inner
      display = display:gsub("%s*%([^()]+%)%s*$", "")
    else
      vendor = nil
    end
  end
  return fmt .. ": " .. rest, display, vendor or "", fmt
end

local CATEGORY_RULES = {
  { "EQ",         { "eq", "equalizer", "pro%-q", "filter", "tilt", "dynamic eq", "bx_sub" } },
  { "Dynamics",   { "comp", "limit", "gate", "expand", "transient", "clip", "maxim", "ott", "cramit", "de%-?ess", "leveler", "l2", "l3", "pro%-l", "pro%-c" } },
  { "Reverb",     { "verb", "hall", "plate", "room", "shimmer", "valhalla", "supermassive", "convolution" } },
  { "Delay",      { "delay", "echo", "tape", "deelay", "timeless", "repeater" } },
  { "Distortion", { "dist", "sat", "drive", "fuzz", "crush", "bit", "amp", "tube", "warm", "decapitator", "trash", "codec", "lo%-?fi", "waveshap" } },
  { "Modulation", { "chorus", "flang", "phas", "trem", "vibrato", "rotary", "ring", "mod", "sweep", "diopser" } },
  { "Pitch/Time", { "pitch", "tune", "shift", "formant", "grain", "granul", "stretch", "whoosh", "doppler", "vocod", "harmony" } },
  { "Spatial",    { "pan", "width", "stereo", "spatial", "surround", "binaural", "imager", "mid/?side", "m/s", "haas" } },
  { "Synth/Inst", { "synth", "piano", "drum", "sampl", "kontakt", "serum", "vital", "massive", "omnisphere", "cardinal", "surge", "keys", "bass" } },
  { "Utility",    { "meter", "analyz", "scope", "span", "loudness", "gain", "trim", "split", "router", "utility", "stream", "insert", "minimeters" } },
}

local function infer_category(name, fmt)
  if fmt == "VSTi" or fmt == "VST3i" or fmt == "CLAPi" or fmt == "AUi" then
    return "Synth/Inst"
  end
  local low = (name or ""):lower()
  for _, rule in ipairs(CATEGORY_RULES) do
    for _, pat in ipairs(rule[2]) do
      if low:find(pat) then return rule[1] end
    end
  end
  return "Other"
end

-- =========================================================================
-- DATA LOADING (ReaStats.csv + EnumInstalledFX)
-- =========================================================================
local function parse_csv_line(line)
  local fields, i, n = {}, 1, #line
  while i <= n + 1 do
    if i <= n and line:sub(i, i) == '"' then
      local buf = {}
      i = i + 1
      while i <= n do
        local c = line:sub(i, i)
        if c == '"' then
          if line:sub(i + 1, i + 1) == '"' then
            buf[#buf + 1] = '"'
            i = i + 2
          else
            i = i + 1
            break
          end
        else
          buf[#buf + 1] = c
          i = i + 1
        end
      end
      fields[#fields + 1] = table.concat(buf)
      if line:sub(i, i) == "," then i = i + 1 else break end
    else
      local comma = line:find(",", i, true)
      if comma then
        fields[#fields + 1] = line:sub(i, comma - 1)
        i = comma + 1
      else
        fields[#fields + 1] = line:sub(i)
        break
      end
    end
  end
  return fields
end

local function load_db()
  local data = { version = 1, total_renders = 0, plugins = {}, events = {}, pairs = {} }
  local f = io.open(DATA_PATH, "r")
  if not f then return data end

  local renders_by_id = {}
  local first = true
  for raw in f:lines() do
    local line = raw:gsub("\r$", "")
    if first then
      first = false
      if line:sub(1, 9) == "ts,event," then goto continue end
    end
    if line == "" then goto continue end
    local cols = parse_csv_line(line)
    local ts = tonumber(cols[1])
    local ev = cols[2]
    local rid = cols[3] or ""
    local proj = cols[4] or ""
    local key = cols[5] or ""
    local name = cols[6] or ""
    local vendor = cols[7] or ""
    local fmt = cols[8] or "Other"
    local pair_key = cols[9] or ""
    if not ts or key == "" then goto continue end

    local function ensure_plugin()
      local p = data.plugins[key]
      if not p then
        p = {
          name = name ~= "" and name or key,
          vendor = vendor,
          fmt = fmt ~= "" and fmt or "Other",
          committed = 0,
          abandoned = 0,
          auditions = 0,
          first_seen = ts,
          last_committed = 0,
          last_seen = ts,
        }
        data.plugins[key] = p
      else
        if ts < p.first_seen then p.first_seen = ts end
        if ts > p.last_seen then p.last_seen = ts end
      end
      return p
    end

    if ev == "commit" then
      local p = ensure_plugin()
      p.committed = p.committed + 1
      if ts > p.last_committed then p.last_committed = ts end
      local id = rid ~= "" and rid or (tostring(ts) .. "_" .. proj)
      local rev_ev = renders_by_id[id]
      if not rev_ev then
        rev_ev = { ts = ts, proj = proj, fx = {} }
        renders_by_id[id] = rev_ev
        data.events[#data.events + 1] = rev_ev
        data.total_renders = data.total_renders + 1
      end
      rev_ev.fx[#rev_ev.fx + 1] = key
    elseif ev == "audition" then
      local p = ensure_plugin()
      p.auditions = p.auditions + 1
    elseif ev == "abandoned" then
      local p = ensure_plugin()
      p.abandoned = p.abandoned + 1
    elseif ev == "pair" and pair_key ~= "" then
      local pk = key .. "\t" .. pair_key
      data.pairs[pk] = (data.pairs[pk] or 0) + 1
    end
    ::continue::
  end
  f:close()
  return data
end

local function load_installed_fx()
  local installed = {} -- [key] = { name, vendor, fmt }
  if not r.EnumInstalledFX then return installed end
  local i = 0
  while true do
    local ok, raw = r.EnumInstalledFX(i)
    if not ok then break end
    local key, display, vendor, fmt = parse_fx_name(raw)
    if key and not installed[key] then
      installed[key] = { name = display, vendor = vendor, fmt = fmt }
    end
    i = i + 1
  end
  return installed
end

local function classify_plugin(committed, abandoned)
  local total = committed + abandoned
  if total == 0 then return "Dusty", C.Muted end
  local rate = committed / total
  if committed >= 3 and rate >= 0.65 then return "Workhorse", C.Good end
  if committed >= 1 and committed < 3 and rate >= 0.75 then return "Hidden Gem", C.Accent end
  if abandoned >= 2 and rate < 0.40 then return "Exp. Trap", C.Bad end
  if committed == 0 and abandoned >= 1 then return "Exp. Trap", C.Bad end
  return "Active", C.Warn
end

local function fmt_ago(ts, now)
  if not ts or ts <= 0 then return "Never" end
  local d = math.max(0, now - ts)
  if d < 3600 then return string.format("%dm ago", math.floor(d / 60)) end
  if d < 86400 then return string.format("%dh ago", math.floor(d / 3600)) end
  local days = math.floor(d / 86400)
  if days < 60 then return string.format("%dd ago", days) end
  return string.format("%dmo ago", math.floor(days / 30))
end

-- =========================================================================
-- AGGREGATION (recomputed when period or db changes)
-- =========================================================================
local PERIODS = {
  { label = "30d",  sec = 30 * 86400 },
  { label = "90d",  sec = 90 * 86400 },
  { label = "Year", sec = 365 * 86400 },
  { label = "All",  sec = 0 },
}

local function build_stats(db, installed, period_idx)
  local now = os.time()
  local psec = PERIODS[period_idx].sec
  local cutoff = psec > 0 and (now - psec) or 0

  -- Period-filtered commit counts from event log
  local period_commits = {}
  local period_last = {}
  local period_renders = 0
  local filtered_events = {}
  for _, ev in ipairs(db.events) do
    if ev.ts >= cutoff then
      period_renders = period_renders + 1
      filtered_events[#filtered_events + 1] = ev
      for _, key in ipairs(ev.fx) do
        period_commits[key] = (period_commits[key] or 0) + 1
        if ev.ts > (period_last[key] or 0) then period_last[key] = ev.ts end
      end
    end
  end

  -- Merge tracked + installed into unified row list
  local merged = {}
  local all_keys = {}
  for key, p in pairs(db.plugins) do
    all_keys[key] = true
    local comm = psec > 0 and (period_commits[key] or 0) or (p.committed or 0)
    local aban = p.abandoned or 0 -- abandoned has no per-event timestamp; shown as lifetime
    local last_c = psec > 0 and (period_last[key] or 0) or (p.last_committed or 0)
    local total = comm + aban
    local rate = total > 0 and (comm / total) or -1
    local status, scol = classify_plugin(comm, aban)
    merged[#merged + 1] = {
      key = key,
      name = p.name,
      vendor = p.vendor or "",
      fmt = p.fmt or "Other",
      cat = infer_category(p.name, p.fmt),
      committed = comm,
      abandoned = aban,
      rate = rate,
      last_committed = last_c,
      status = status,
      scol = scol,
      installed = installed[key] ~= nil,
    }
  end
  for key, inst in pairs(installed) do
    if not all_keys[key] then
      merged[#merged + 1] = {
        key = key,
        name = inst.name,
        vendor = inst.vendor or "",
        fmt = inst.fmt or "Other",
        cat = infer_category(inst.name, inst.fmt),
        committed = 0,
        abandoned = 0,
        rate = -1,
        last_committed = 0,
        status = "Dusty",
        scol = C.Muted,
        installed = true,
      }
    end
  end

  -- Recap highlights
  local total_comm, total_aban, shipped_unique, dusty_count = 0, 0, 0, 0
  local top_workhorse, top_trap, top_gem
  local vendor_counts = {}
  local cat_stats = {} -- [cat] = { owned, shipped, commits }

  for _, row in ipairs(merged) do
    total_comm = total_comm + row.committed
    total_aban = total_aban + row.abandoned
    if row.committed > 0 then shipped_unique = shipped_unique + 1 end
    if row.status == "Dusty" then dusty_count = dusty_count + 1 end
    if row.committed > 0 and (not top_workhorse or row.committed > top_workhorse.committed) then
      top_workhorse = row
    end
    if row.abandoned >= 1 and (not top_trap or row.abandoned > top_trap.abandoned or
        (row.abandoned == top_trap.abandoned and row.committed < top_trap.committed)) then
      if row.status == "Exp. Trap" then top_trap = row end
    end
    if row.status == "Hidden Gem" and (not top_gem or row.committed > top_gem.committed) then
      top_gem = row
    end
    if row.committed > 0 and row.vendor ~= "" then
      vendor_counts[row.vendor] = (vendor_counts[row.vendor] or 0) + row.committed
    end
    local cs = cat_stats[row.cat]
    if not cs then cs = { cat = row.cat, owned = 0, shipped = 0, commits = 0 }; cat_stats[row.cat] = cs end
    if row.installed then cs.owned = cs.owned + 1 end
    if row.committed > 0 then
      cs.shipped = cs.shipped + 1
      cs.commits = cs.commits + row.committed
    end
  end

  local fav_vendor, fav_vendor_n = "—", 0
  for v, n in pairs(vendor_counts) do
    if n > fav_vendor_n then fav_vendor, fav_vendor_n = v, n end
  end

  -- Weekly buckets (last 12 weeks) for Trends chart
  local week_sec = 7 * 86400
  local weeks = {}
  for w = 11, 0, -1 do
    local t1 = now - w * week_sec
    local t0 = t1 - week_sec
    weeks[#weeks + 1] = { t0 = t0, t1 = t1, renders = 0, fx_uses = 0, label = os.date("%m/%d", t1) }
  end
  for _, ev in ipairs(db.events) do
    for _, wk in ipairs(weeks) do
      if ev.ts > wk.t0 and ev.ts <= wk.t1 then
        wk.renders = wk.renders + 1
        wk.fx_uses = wk.fx_uses + #ev.fx
        break
      end
    end
  end

  -- Rising vs Cooling (recent half vs prior half of window; default 30d vs prior 30d for All)
  local span = psec > 0 and psec or (30 * 86400)
  local recent_cut = now - span
  local prior_cut = now - span * 2
  local rec_c, pri_c = {}, {}
  for _, ev in ipairs(db.events) do
    if ev.ts >= recent_cut then
      for _, k in ipairs(ev.fx) do rec_c[k] = (rec_c[k] or 0) + 1 end
    elseif ev.ts >= prior_cut then
      for _, k in ipairs(ev.fx) do pri_c[k] = (pri_c[k] or 0) + 1 end
    end
  end
  local rising, cooling = {}, {}
  for k, p in pairs(db.plugins) do
    local d = (rec_c[k] or 0) - (pri_c[k] or 0)
    if d > 0 then rising[#rising + 1] = { name = p.name, delta = d, now = rec_c[k] or 0 }
    elseif d < 0 then cooling[#cooling + 1] = { name = p.name, delta = d, now = rec_c[k] or 0 } end
  end
  table.sort(rising, function(a, b) return a.delta > b.delta end)
  table.sort(cooling, function(a, b) return a.delta < b.delta end)

  -- Top chains (pairs)
  local pair_list = {}
  for pk, cnt in pairs(db.pairs) do
    local a, b = pk:match("^(.-)\t(.+)$")
    if a and b then
      local pa, pb = db.plugins[a], db.plugins[b]
      pair_list[#pair_list + 1] = {
        a = pa and pa.name or a,
        b = pb and pb.name or b,
        count = cnt,
      }
    end
  end
  table.sort(pair_list, function(x, y) return x.count > y.count end)

  -- Category overlap list sorted by owned desc
  local cat_list = {}
  for _, cs in pairs(cat_stats) do cat_list[#cat_list + 1] = cs end
  table.sort(cat_list, function(a, b)
    if a.owned ~= b.owned then return a.owned > b.owned end
    return a.commits > b.commits
  end)

  local survival_pct = (total_comm + total_aban) > 0 and (total_comm / (total_comm + total_aban) * 100) or 0

  return {
    now = now,
    rows = merged,
    renders = psec > 0 and period_renders or db.total_renders,
    shipped_unique = shipped_unique,
    installed_total = (function() local n = 0; for _ in pairs(installed) do n = n + 1 end; return n end)(),
    dusty_count = dusty_count,
    total_comm = total_comm,
    total_aban = total_aban,
    survival_pct = survival_pct,
    top_workhorse = top_workhorse,
    top_trap = top_trap,
    top_gem = top_gem,
    fav_vendor = fav_vendor,
    fav_vendor_n = fav_vendor_n,
    weeks = weeks,
    rising = rising,
    cooling = cooling,
    pairs = pair_list,
    cats = cat_list,
  }
end

-- =========================================================================
-- UI STATE
-- =========================================================================
local ctx = r.ImGui_CreateContext("ReaStats Overview")
local db = load_db()
local installed = load_installed_fx()
local last_rev = r.GetExtState(SECTION, "db_rev")

local view = 1 -- 1 Recap, 2 Plugins, 3 Trends, 4 Chains & Overlap
local period_idx = 4 -- All
local search = ""
local status_filter = "All"
local fmt_filter = "All"
local sort_col = "committed"
local sort_asc = false
local stats = build_stats(db, installed, period_idx)

-- Reaper Wrapped auto-popup schedule (shared with ReaStats_Tracker via ExtState)
local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local REPEATS = {
  { id = "once",      label = "Once" },
  { id = "weekly",    label = "Weekly" },
  { id = "monthly",   label = "Monthly" },
  { id = "quarterly", label = "Quarterly" },
  { id = "yearly",    label = "Yearly" },
}

local function days_in_month(y, m)
  return os.date("*t", os.time({ year = y, month = m + 1, day = 0, hour = 12 })).day
end

local function load_wrapped_cfg()
  local en = r.GetExtState(SECTION, "wrapped_enabled") == "1"
  local ds = r.GetExtState(SECTION, "wrapped_date")
  local y, m, d = ds:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  if not y then
    local now_t = os.date("*t")
    y, m, d = now_t.year, 12, 31
  else
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
  end
  local rep = r.GetExtState(SECTION, "wrapped_repeat")
  local valid_rep = false
  for _, rp in ipairs(REPEATS) do if rp.id == rep then valid_rep = true break end end
  if not valid_rep then rep = "yearly" end
  return { enabled = en, year = y, month = m, day = d, repeat_id = rep, raw_date = ds }
end

local wrapped = load_wrapped_cfg()
local last_ov_hb = 0
local open_reset_step1 = false
local open_reset_step2 = false

local function save_wrapped_cfg()
  wrapped.day = math.min(wrapped.day, days_in_month(wrapped.year, wrapped.month))
  local ds = string.format("%04d-%02d-%02d", wrapped.year, wrapped.month, wrapped.day)
  wrapped.raw_date = ds
  r.SetExtState(SECTION, "wrapped_enabled", wrapped.enabled and "1" or "0", true)
  r.SetExtState(SECTION, "wrapped_date", ds, true)
  r.SetExtState(SECTION, "wrapped_repeat", wrapped.repeat_id, true)
end

local function refresh_data(reload_installed)
  db = load_db()
  if reload_installed then installed = load_installed_fx() end
  stats = build_stats(db, installed, period_idx)
end

local function total_reset()
  os.remove(DATA_PATH)
  os.remove(LEGACY_DATA_PATH)
  local seq = tostring(os.time()) .. "_" .. tostring(math.floor(r.time_precise() * 1000))
  r.SetExtState(SECTION, "reset_seq", seq, false)
  r.SetExtState(SECTION, "db_rev", "reset_" .. seq, false)
  last_rev = "reset_" .. seq
  refresh_data(false)
end

local function tracker_running()
  local hb = tonumber(r.GetExtState(SECTION, "tracker_hb")) or 0
  return hb > 0 and (r.time_precise() - hb) < 5.0
end

-- =========================================================================
-- DRAWING HELPERS
-- =========================================================================
local function draw_stat_card(x, y, w, h, label, value, sub, accent_col)
  local dl = r.ImGui_GetWindowDrawList(ctx)
  r.ImGui_DrawList_AddRectFilled(dl, x, y, x + w, y + h, C.ChildBg)
  r.ImGui_DrawList_AddRectFilled(dl, x, y, x + 3, y + h, accent_col or C.Accent)
  r.ImGui_DrawList_AddRect(dl, x, y, x + w, y + h, C.Border)
  r.ImGui_SetCursorScreenPos(ctx, x + 12, y + 8)
  r.ImGui_TextColored(ctx, C.TextDim, label)
  r.ImGui_SetCursorScreenPos(ctx, x + 12, y + 28)
  r.ImGui_TextColored(ctx, accent_col or C.Text, value)
  if sub and sub ~= "" then
    r.ImGui_SetCursorScreenPos(ctx, x + 12, y + 52)
    r.ImGui_TextColored(ctx, C.TextDim, sub)
  end
end

local function draw_bar_row(label, right_txt, frac, col, avail_w)
  local dl = r.ImGui_GetWindowDrawList(ctx)
  local x, y = r.ImGui_GetCursorScreenPos(ctx)
  local row_h = 22
  r.ImGui_DrawList_AddRectFilled(dl, x, y, x + avail_w, y + row_h, C.BarBg)
  local bw = math.floor(avail_w * math.max(0, math.min(1, frac)))
  if bw > 0 then
    r.ImGui_DrawList_AddRectFilled(dl, x, y, x + bw, y + row_h, col)
  end
  r.ImGui_DrawList_AddText(dl, x + 8, y + 3, C.Text, label)
  local rw = r.ImGui_CalcTextSize(ctx, right_txt)
  r.ImGui_DrawList_AddText(dl, x + avail_w - rw - 8, y + 3, C.Text, right_txt)
  r.ImGui_Dummy(ctx, avail_w, row_h)
end

-- =========================================================================
-- VIEWS
-- =========================================================================
local function draw_recap()
  local avail_w = r.ImGui_GetContentRegionAvail(ctx)
  local card_w = math.floor((avail_w - L.gutter * 3) / 4)
  local sx, sy = r.ImGui_GetCursorScreenPos(ctx)

  draw_stat_card(sx, sy, card_w, L.card_h, "RENDERS", tostring(stats.renders),
    string.format("%d FX commits", stats.total_comm), C.Accent)
  draw_stat_card(sx + (card_w + L.gutter), sy, card_w, L.card_h, "SHIPPED PLUGINS",
    tostring(stats.shipped_unique), string.format("of %d installed", stats.installed_total), C.Good)
  draw_stat_card(sx + (card_w + L.gutter) * 2, sy, card_w, L.card_h, "SURVIVAL RATE",
    string.format("%.0f%%", stats.survival_pct), string.format("%d abandoned", stats.total_aban),
    stats.survival_pct >= 60 and C.Good or C.Warn)
  draw_stat_card(sx + (card_w + L.gutter) * 3, sy, avail_w - (card_w + L.gutter) * 3, L.card_h,
    "DUST COLLECTORS", tostring(stats.dusty_count), "installed, 0 uses", C.Muted)

  r.ImGui_SetCursorScreenPos(ctx, sx, sy + L.card_h + L.gutter)

  -- Highlights row (4 cards)
  local sy2 = sy + L.card_h + L.gutter
  local wh = stats.top_workhorse
  local tr = stats.top_trap
  local gm = stats.top_gem
  draw_stat_card(sx, sy2, card_w, L.card_h, "TOP WORKHORSE",
    wh and wh.name or "—",
    wh and string.format("%d renders (%.0f%%)", wh.committed, wh.rate * 100) or "Render a project first", C.Good)
  draw_stat_card(sx + (card_w + L.gutter), sy2, card_w, L.card_h, "EXPERIMENT TRAP",
    tr and tr.name or "None",
    tr and string.format("%d abandoned / %d kept", tr.abandoned, tr.committed) or "No failed trials yet", C.Bad)
  draw_stat_card(sx + (card_w + L.gutter) * 2, sy2, card_w, L.card_h, "HIDDEN GEM",
    gm and gm.name or "—",
    gm and string.format("%d renders, %.0f%% kept", gm.committed, gm.rate * 100) or "Low-use, high-survival", C.Accent)
  draw_stat_card(sx + (card_w + L.gutter) * 3, sy2, avail_w - (card_w + L.gutter) * 3, L.card_h,
    "TOP VENDOR", stats.fav_vendor,
    stats.fav_vendor_n > 0 and string.format("%d commits", stats.fav_vendor_n) or "—", C.Warn)

  r.ImGui_SetCursorScreenPos(ctx, sx, sy2 + L.card_h + 12)

  -- Reaper Wrapped auto-popup schedule
  r.ImGui_SeparatorText(ctx, "Reaper Wrapped")
  local ch_en, v_en = r.ImGui_Checkbox(ctx, "Auto-open##wrap_en", wrapped.enabled)
  if ch_en then wrapped.enabled = v_en; save_wrapped_cfg() end

  r.ImGui_SameLine(ctx)
  r.ImGui_SetNextItemWidth(ctx, 72)
  if r.ImGui_BeginCombo(ctx, "##wrap_m", MONTHS[wrapped.month] or "Dec") then
    for mi, ml in ipairs(MONTHS) do
      if r.ImGui_Selectable(ctx, ml, wrapped.month == mi) then
        wrapped.month = mi
        save_wrapped_cfg()
      end
    end
    r.ImGui_EndCombo(ctx)
  end

  r.ImGui_SameLine(ctx)
  local max_d = days_in_month(wrapped.year, wrapped.month)
  r.ImGui_SetNextItemWidth(ctx, 56)
  if r.ImGui_BeginCombo(ctx, "##wrap_d", string.format("%02d", wrapped.day)) then
    for di = 1, max_d do
      if r.ImGui_Selectable(ctx, string.format("%02d", di), wrapped.day == di) then
        wrapped.day = di
        save_wrapped_cfg()
      end
    end
    r.ImGui_EndCombo(ctx)
  end

  r.ImGui_SameLine(ctx)
  local cur_y = tonumber(os.date("%Y")) or 2026
  local min_y = math.min(cur_y, wrapped.year)
  r.ImGui_SetNextItemWidth(ctx, 72)
  if r.ImGui_BeginCombo(ctx, "##wrap_y", tostring(wrapped.year)) then
    for yi = min_y, cur_y + 5 do
      if r.ImGui_Selectable(ctx, tostring(yi), wrapped.year == yi) then
        wrapped.year = yi
        save_wrapped_cfg()
      end
    end
    r.ImGui_EndCombo(ctx)
  end

  r.ImGui_SameLine(ctx)
  local rep_label = "Yearly"
  for _, rp in ipairs(REPEATS) do
    if rp.id == wrapped.repeat_id then rep_label = rp.label break end
  end
  r.ImGui_SetNextItemWidth(ctx, 104)
  if r.ImGui_BeginCombo(ctx, "##wrap_rep", rep_label) then
    for _, rp in ipairs(REPEATS) do
      if r.ImGui_Selectable(ctx, rp.label, wrapped.repeat_id == rp.id) then
        wrapped.repeat_id = rp.id
        save_wrapped_cfg()
      end
    end
    r.ImGui_EndCombo(ctx)
  end

  r.ImGui_SameLine(ctx)
  if wrapped.enabled then
    local next_s = string.format("%04d-%02d-%02d", wrapped.year, wrapped.month, wrapped.day)
    if tracker_running() then
      r.ImGui_TextColored(ctx, C.Accent, "Next: " .. next_s .. " (" .. rep_label .. ")")
    else
      r.ImGui_TextColored(ctx, C.Warn, "Next: " .. next_s .. " — start Tracker to auto-open")
    end
  else
    r.ImGui_TextColored(ctx, C.TextDim, "Scheduled auto-popup is off")
  end

  r.ImGui_Spacing(ctx)

  -- Top 10 Shipped Plugins bar chart
  r.ImGui_SeparatorText(ctx, "Top Shipped Plugins")
  local top = {}
  for _, row in ipairs(stats.rows) do
    if row.committed > 0 then top[#top + 1] = row end
  end
  table.sort(top, function(a, b) return a.committed > b.committed end)

  if #top == 0 then
    r.ImGui_TextColored(ctx, C.TextDim, "No rendered FX data yet. Run ReaStats_Tracker.lua and render a project.")
  else
    local max_c = top[1].committed
    local limit = math.min(10, #top)
    for i = 1, limit do
      local row = top[i]
      local right = string.format("%d renders  |  %.0f%% survival", row.committed, row.rate * 100)
      draw_bar_row(string.format("%d. %s", i, row.name), right, row.committed / max_c, 0x59BFFF48, avail_w)
    end
  end
end

local function draw_plugins_table()
  local avail_w = r.ImGui_GetContentRegionAvail(ctx)

  -- Filter row (arithmetic widths, DESIGN_DOC.md §2)
  local filter_w = 130
  r.ImGui_SetNextItemWidth(ctx, math.max(120, avail_w - filter_w * 2 - L.gutter * 2))
  local ch_s, v_s = r.ImGui_InputTextWithHint(ctx, "##search", "Search plugin or vendor...", search)
  if ch_s then search = v_s end

  r.ImGui_SameLine(ctx)
  r.ImGui_SetNextItemWidth(ctx, filter_w)
  if r.ImGui_BeginCombo(ctx, "##st", "Status: " .. status_filter) then
    for _, st in ipairs({ "All", "Workhorse", "Hidden Gem", "Active", "Exp. Trap", "Dusty" }) do
      if r.ImGui_Selectable(ctx, st, status_filter == st) then status_filter = st end
    end
    r.ImGui_EndCombo(ctx)
  end

  r.ImGui_SameLine(ctx)
  r.ImGui_SetNextItemWidth(ctx, filter_w)
  if r.ImGui_BeginCombo(ctx, "##fmt", "Fmt: " .. fmt_filter) then
    for _, fm in ipairs({ "All", "VST3", "VST", "CLAP", "JS", "VST3i", "VSTi", "CLAPi" }) do
      if r.ImGui_Selectable(ctx, fm, fmt_filter == fm) then fmt_filter = fm end
    end
    r.ImGui_EndCombo(ctx)
  end

  -- Filter rows
  local q = search:lower()
  local filtered = {}
  for _, row in ipairs(stats.rows) do
    local ok = true
    if status_filter ~= "All" and row.status ~= status_filter then ok = false end
    if ok and fmt_filter ~= "All" and row.fmt ~= fmt_filter then ok = false end
    if ok and q ~= "" then
      if not row.name:lower():find(q, 1, true) and not row.vendor:lower():find(q, 1, true) then
        ok = false
      end
    end
    if ok then filtered[#filtered + 1] = row end
  end

  -- Sort
  table.sort(filtered, function(a, b)
    local va, vb = a[sort_col], b[sort_col]
    if va == vb then return a.name:lower() < b.name:lower() end
    if sort_asc then return va < vb else return va > vb end
  end)

  if #filtered == 0 then
    r.ImGui_Spacing(ctx)
    r.ImGui_TextColored(ctx, C.TextDim, "No plugins match the current filter.")
    return
  end

  local tflags = r.ImGui_TableFlags_Resizable() | r.ImGui_TableFlags_Borders()
    | r.ImGui_TableFlags_RowBg() | r.ImGui_TableFlags_ScrollY() | r.ImGui_TableFlags_Sortable()

  if r.ImGui_BeginTable(ctx, "plugins_tbl", 8, tflags, 0, -4) then
    r.ImGui_TableSetupScrollFreeze(ctx, 0, 1)
    r.ImGui_TableSetupColumn(ctx, "Plugin",     r.ImGui_TableColumnFlags_WidthStretch(), 0, 1)
    r.ImGui_TableSetupColumn(ctx, "Fmt",        r.ImGui_TableColumnFlags_WidthFixed(),  52, 2)
    r.ImGui_TableSetupColumn(ctx, "Category",   r.ImGui_TableColumnFlags_WidthFixed(),  78, 3)
    r.ImGui_TableSetupColumn(ctx, "Committed",  r.ImGui_TableColumnFlags_WidthFixed() | r.ImGui_TableColumnFlags_DefaultSort(), 74, 4)
    r.ImGui_TableSetupColumn(ctx, "Abandoned",  r.ImGui_TableColumnFlags_WidthFixed(),  74, 5)
    r.ImGui_TableSetupColumn(ctx, "Survival",   r.ImGui_TableColumnFlags_WidthFixed(),  62, 6)
    r.ImGui_TableSetupColumn(ctx, "Last Used",  r.ImGui_TableColumnFlags_WidthFixed(),  70, 7)
    r.ImGui_TableSetupColumn(ctx, "Status",     r.ImGui_TableColumnFlags_WidthFixed(),  84, 8)
    r.ImGui_TableHeadersRow(ctx)

    -- Read ImGui table sort specs
    local col_map = { "name", "fmt", "cat", "committed", "abandoned", "rate", "last_committed", "status" }
    local changed, col_id, _, dir = r.ImGui_TableGetColumnSortSpecs(ctx, 0)
    if changed and col_id and col_map[col_id] then
      sort_col = col_map[col_id]
      sort_asc = (dir == r.ImGui_SortDirection_Ascending())
    end

    for _, row in ipairs(filtered) do
      r.ImGui_TableNextRow(ctx)
      r.ImGui_TableNextColumn(ctx)
      r.ImGui_Text(ctx, row.name)
      if row.vendor ~= "" then
        r.ImGui_SameLine(ctx)
        r.ImGui_TextColored(ctx, C.TextDim, "(" .. row.vendor .. ")")
      end
      r.ImGui_TableNextColumn(ctx); r.ImGui_TextColored(ctx, C.TextDim, row.fmt)
      r.ImGui_TableNextColumn(ctx); r.ImGui_TextColored(ctx, C.TextDim, row.cat)
      r.ImGui_TableNextColumn(ctx); r.ImGui_Text(ctx, tostring(row.committed))
      r.ImGui_TableNextColumn(ctx); r.ImGui_TextColored(ctx, row.abandoned > 0 and C.Bad or C.TextDim, tostring(row.abandoned))
      r.ImGui_TableNextColumn(ctx)
      if row.rate >= 0 then
        r.ImGui_Text(ctx, string.format("%.0f%%", row.rate * 100))
      else
        r.ImGui_TextColored(ctx, C.TextDim, "—")
      end
      r.ImGui_TableNextColumn(ctx)
      r.ImGui_TextColored(ctx, C.TextDim, fmt_ago(row.last_committed, stats.now))
      r.ImGui_TableNextColumn(ctx)
      r.ImGui_TextColored(ctx, row.scol, row.status)
    end
    r.ImGui_EndTable(ctx)
  end
end

local function draw_trends()
  local avail_w = r.ImGui_GetContentRegionAvail(ctx)
  r.ImGui_SeparatorText(ctx, "Weekly Render Activity (Last 12 Weeks)")

  local dl = r.ImGui_GetWindowDrawList(ctx)
  local x0, y0 = r.ImGui_GetCursorScreenPos(ctx)
  local cw, ch = avail_w, L.chart_h
  r.ImGui_DrawList_AddRectFilled(dl, x0, y0, x0 + cw, y0 + ch, C.ChildBg)
  r.ImGui_DrawList_AddRect(dl, x0, y0, x0 + cw, y0 + ch, C.Border)

  local max_r = 1
  for _, wk in ipairs(stats.weeks) do
    if wk.renders > max_r then max_r = wk.renders end
  end

  local n = #stats.weeks
  local pad_x, pad_top, pad_bot = 12, 14, 24
  local plot_w = cw - pad_x * 2
  local plot_h = ch - pad_top - pad_bot
  local slot = plot_w / n
  local bar_w = math.max(6, math.floor(slot * 0.65))

  for i, wk in ipairs(stats.weeks) do
    local bx = x0 + pad_x + (i - 1) * slot + (slot - bar_w) * 0.5
    local bh = math.floor((wk.renders / max_r) * plot_h)
    local by = y0 + pad_top + plot_h - bh
    if bh > 0 then
      r.ImGui_DrawList_AddRectFilled(dl, bx, by, bx + bar_w, y0 + pad_top + plot_h, C.Accent)
      local cnt_s = tostring(wk.renders)
      local tw = r.ImGui_CalcTextSize(ctx, cnt_s)
      r.ImGui_DrawList_AddText(dl, bx + (bar_w - tw) * 0.5, by - 14, C.Text, cnt_s)
    end
    if i % 2 == 1 or i == n then
      local lw = r.ImGui_CalcTextSize(ctx, wk.label)
      r.ImGui_DrawList_AddText(dl, bx + (bar_w - lw) * 0.5, y0 + ch - 18, C.TextDim, wk.label)
    end
  end
  r.ImGui_Dummy(ctx, cw, ch)
  r.ImGui_Spacing(ctx)

  -- Rising vs Cooling two-column split (DESIGN_DOC.md §2)
  local col_w = math.floor((avail_w - L.gutter) / 2)
  if r.ImGui_BeginChild(ctx, "rising_col", col_w, 0, r.ImGui_ChildFlags_Borders()) then
    r.ImGui_SeparatorText(ctx, "Rising (vs prior period)")
    if #stats.rising == 0 then
      r.ImGui_TextColored(ctx, C.TextDim, "No rising plugins yet.")
    else
      for i = 1, math.min(10, #stats.rising) do
        local it = stats.rising[i]
        r.ImGui_TextColored(ctx, C.Good, string.format("+%d", it.delta))
        r.ImGui_SameLine(ctx)
        r.ImGui_Text(ctx, string.format("%s  (%d now)", it.name, it.now))
      end
    end
    r.ImGui_EndChild(ctx)
  end
  r.ImGui_SameLine(ctx)
  if r.ImGui_BeginChild(ctx, "cooling_col", 0, 0, r.ImGui_ChildFlags_Borders()) then
    r.ImGui_SeparatorText(ctx, "Cooling Off (vs prior period)")
    if #stats.cooling == 0 then
      r.ImGui_TextColored(ctx, C.TextDim, "No cooling plugins yet.")
    else
      for i = 1, math.min(10, #stats.cooling) do
        local it = stats.cooling[i]
        r.ImGui_TextColored(ctx, C.Bad, string.format("%d", it.delta))
        r.ImGui_SameLine(ctx)
        r.ImGui_Text(ctx, string.format("%s  (%d now)", it.name, it.now))
      end
    end
    r.ImGui_EndChild(ctx)
  end
end

local function draw_chains_and_overlap()
  local avail_w = r.ImGui_GetContentRegionAvail(ctx)
  local col_w = math.floor((avail_w - L.gutter) / 2)

  if r.ImGui_BeginChild(ctx, "chains_col", col_w, 0, r.ImGui_ChildFlags_Borders()) then
    r.ImGui_SeparatorText(ctx, "Frequent Same-Track Chains")
    local cw = r.ImGui_GetContentRegionAvail(ctx)
    if #stats.pairs == 0 then
      r.ImGui_TextColored(ctx, C.TextDim, "No rendered multi-FX chains recorded yet.")
    else
      local max_p = stats.pairs[1].count
      for i = 1, math.min(15, #stats.pairs) do
        local pr = stats.pairs[i]
        draw_bar_row(pr.a .. "  +  " .. pr.b, tostring(pr.count) .. "x", pr.count / max_p, 0x59BFFF48, cw)
      end
    end
    r.ImGui_EndChild(ctx)
  end

  r.ImGui_SameLine(ctx)

  if r.ImGui_BeginChild(ctx, "overlap_col", 0, 0, r.ImGui_ChildFlags_Borders()) then
    r.ImGui_SeparatorText(ctx, "Category Overlap (Shipped / Owned)")
    local cw = r.ImGui_GetContentRegionAvail(ctx)
    if #stats.cats == 0 then
      r.ImGui_TextColored(ctx, C.TextDim, "No installed or tracked FX found.")
    else
      for _, cs in ipairs(stats.cats) do
        local frac = cs.owned > 0 and (cs.shipped / cs.owned) or 0
        local col = frac >= 0.4 and 0x4CD97B55 or (cs.owned >= 6 and cs.shipped <= 1 and 0xF25F5C55 or 0xF5B94255)
        local right = string.format("%d / %d used  (%d renders)", cs.shipped, cs.owned, cs.commits)
        draw_bar_row(cs.cat, right, frac, col, cw)
      end
    end
    r.ImGui_EndChild(ctx)
  end
end

-- =========================================================================
-- MAIN LOOP
-- =========================================================================
local VIEWS = { "Recap", "Plugins", "Trends", "Chains & Overlap" }

local function frame()
  -- Heartbeat so ReaStats_Tracker won't double-open Overview on schedule
  local t = r.time_precise()
  if t - last_ov_hb >= 2.0 then
    last_ov_hb = t
    r.SetExtState(SECTION, "overview_hb", tostring(t), false)
    -- Sync if Tracker just fired and advanced the date / disabled once-schedule
    local ext_en = r.GetExtState(SECTION, "wrapped_enabled") == "1"
    local ext_d = r.GetExtState(SECTION, "wrapped_date")
    if ext_en ~= wrapped.enabled or (ext_d ~= "" and ext_d ~= wrapped.raw_date) then
      wrapped = load_wrapped_cfg()
    end
  end

  -- Auto-reload if tracker flushed new data
  local rev = r.GetExtState(SECTION, "db_rev")
  if rev ~= last_rev then
    last_rev = rev
    refresh_data(false)
  end

  local nv, nc = push_theme(ctx)
  r.ImGui_SetNextWindowSize(ctx, 840, 560, r.ImGui_Cond_FirstUseEver())
  local visible, open = r.ImGui_Begin(ctx, "ReaStats Overview v1.0.5", true)
  if visible then
    -- Top bar: flat view switcher buttons + period selector + tracker status (DESIGN_DOC.md §4, §6)
    for i, label in ipairs(VIEWS) do
      if i > 1 then r.ImGui_SameLine(ctx) end
      local active = (view == i)
      if active then r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), C.AccentDim) end
      if r.ImGui_Button(ctx, label) then view = i end
      if active then r.ImGui_PopStyleColor(ctx, 1) end
    end

    r.ImGui_SameLine(ctx)
    r.ImGui_TextColored(ctx, C.TextDim, " | ")
    for i, p in ipairs(PERIODS) do
      r.ImGui_SameLine(ctx)
      local active = (period_idx == i)
      if active then r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), C.AccentDim) end
      if r.ImGui_Button(ctx, p.label) then
        period_idx = i
        stats = build_stats(db, installed, period_idx)
      end
      if active then r.ImGui_PopStyleColor(ctx, 1) end
    end

    -- Right-aligned tracker status + refresh + reset
    local running = tracker_running()
    local status_txt = running and "Tracker: ON" or "Tracker: OFF"
    local right_w = r.ImGui_CalcTextSize(ctx, status_txt) + 132
    local avail = r.ImGui_GetContentRegionAvail(ctx)
    if avail > right_w then
      r.ImGui_SameLine(ctx)
      r.ImGui_Dummy(ctx, avail - right_w, 1)
    end
    r.ImGui_SameLine(ctx)
    r.ImGui_TextColored(ctx, running and C.Good or C.Warn, status_txt)
    r.ImGui_SameLine(ctx)
    if r.ImGui_Button(ctx, "Refresh") then refresh_data(true) end
    r.ImGui_SameLine(ctx)
    r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), 0x5A2528FF)
    r.ImGui_PushStyleColor(ctx, r.ImGui_Col_ButtonHovered(), 0x7A3236FF)
    if r.ImGui_Button(ctx, "Reset") then open_reset_step1 = true end
    r.ImGui_PopStyleColor(ctx, 2)

    -- Two-step total reset confirmation modals (DESIGN_DOC.md §4)
    if open_reset_step1 then
      r.ImGui_OpenPopup(ctx, "Reset ReaStats?##rs_rst1")
      open_reset_step1 = false
    end
    local cx, cy = r.ImGui_Viewport_GetCenter(r.ImGui_GetWindowViewport(ctx))
    r.ImGui_SetNextWindowPos(ctx, cx, cy, r.ImGui_Cond_Appearing(), 0.5, 0.5)
    if r.ImGui_BeginPopupModal(ctx, "Reset ReaStats?##rs_rst1", nil, r.ImGui_WindowFlags_AlwaysAutoResize()) then
      r.ImGui_Text(ctx, "This will permanently delete all tracked render and plugin stats.")
      r.ImGui_TextColored(ctx, C.TextDim, DATA_PATH)
      r.ImGui_Spacing(ctx)
      if r.ImGui_Button(ctx, "Cancel", 110, 0) then r.ImGui_CloseCurrentPopup(ctx) end
      r.ImGui_SetItemDefaultFocus(ctx)
      r.ImGui_SameLine(ctx)
      r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), 0x8A3236FF)
      r.ImGui_PushStyleColor(ctx, r.ImGui_Col_ButtonHovered(), C.Bad)
      if r.ImGui_Button(ctx, "Continue...", 110, 0) then
        open_reset_step2 = true
        r.ImGui_CloseCurrentPopup(ctx)
      end
      r.ImGui_PopStyleColor(ctx, 2)
      r.ImGui_EndPopup(ctx)
    end

    if open_reset_step2 then
      r.ImGui_OpenPopup(ctx, "Final Confirmation##rs_rst2")
      open_reset_step2 = false
    end
    r.ImGui_SetNextWindowPos(ctx, cx, cy, r.ImGui_Cond_Appearing(), 0.5, 0.5)
    if r.ImGui_BeginPopupModal(ctx, "Final Confirmation##rs_rst2", nil, r.ImGui_WindowFlags_AlwaysAutoResize()) then
      r.ImGui_TextColored(ctx, C.Bad, "Are you absolutely sure? This cannot be undone.")
      r.ImGui_Spacing(ctx)
      if r.ImGui_Button(ctx, "Cancel", 120, 0) then r.ImGui_CloseCurrentPopup(ctx) end
      r.ImGui_SetItemDefaultFocus(ctx)
      r.ImGui_SameLine(ctx)
      r.ImGui_PushStyleColor(ctx, r.ImGui_Col_Button(), 0x8A3236FF)
      r.ImGui_PushStyleColor(ctx, r.ImGui_Col_ButtonHovered(), C.Bad)
      if r.ImGui_Button(ctx, "Delete All Stats", 130, 0) then
        total_reset()
        r.ImGui_CloseCurrentPopup(ctx)
      end
      r.ImGui_PopStyleColor(ctx, 2)
      r.ImGui_EndPopup(ctx)
    end

    r.ImGui_Separator(ctx)
    r.ImGui_Spacing(ctx)

    -- Main content area
    local footer_h = r.ImGui_GetFrameHeightWithSpacing(ctx) + 4
    if r.ImGui_BeginChild(ctx, "body", 0, -footer_h, 0) then
      if view == 1 then draw_recap()
      elseif view == 2 then draw_plugins_table()
      elseif view == 3 then draw_trends()
      elseif view == 4 then draw_chains_and_overlap() end
      r.ImGui_EndChild(ctx)
    end

    -- Footer
    r.ImGui_Separator(ctx)
    r.ImGui_TextColored(ctx, C.TextDim,
      running and "Tracking live — FX commit on render, pre-render removals log as abandoned."
              or "Tracker not running — run ReaStats_Tracker.lua (or add to SWS Startup Actions) to log renders.")
    r.ImGui_End(ctx)
  end
  r.ImGui_PopStyleColor(ctx, nc)
  r.ImGui_PopStyleVar(ctx, nv)

  if open then
    r.defer(frame)
  else
    r.SetExtState(SECTION, "overview_hb", "0", false)
  end
end

r.atexit(function()
  r.SetExtState(SECTION, "overview_hb", "0", false)
end)

r.defer(frame)
