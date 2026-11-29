# DESIGN_DOC.md — ReaImGui Frontend Design Rules

Derived from a survey of 20 ReaImGui scripts in `%APPDATA%/REAPER/Scripts` (2026-11).
These are the *mechanics* of clean UI, not one shared look. ReaperTools keeps its own
palette (`#1C1C21` / `#292930` / `#59BFFF`, square corners); these are the rules that sit
on top of it.

**Read this before touching any UI code.** See AGENTS.md → Workflow rules.

---

## 1. Style is pushed by helper, popped by count

`PushStyleVar` / `PushStyleColor` have no stack introspection. A hardcoded pop count at the
call site is the #1 source of drifting, permanently-misstyled UIs across the surveyed scripts.

Every style helper returns exactly what it pushed:

```lua
local function push_frame(ctx)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ItemSpacing(), 0, 8)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FramePadding(), 5, 5)
  ImGui.PushStyleColor(ctx, ImGui.Col_FrameBg(), 0x292930FF)
  return 2, 1  -- vars, colors
end

local nv, nc = push_frame(ctx)
-- ... draw ...
ImGui.PopStyleColor(ctx, nc)
ImGui.PopStyleVar(ctx, nv)
```

No `push_frame` without a matching returned count. No count written by hand twice.

---

## 2. Layout rules

- **Full width is the default.** `SetNextItemWidth(-1)`. Concrete widths (`130`) only for
  short numeric fields.
- **Multi-column by arithmetic:** `item_w = (avail_w - spacing * (n - 1)) / n`. Never eyeball.
- **Right-align with a filler, not a trick:** `Dummy(avail_w - X, h)` then `SameLine()`.
- **Group with `SeparatorText`.** Cheapest hierarchy available. Style it once:
  `StyleVar_SeparatorTextBorderSize(2)`, `SeparatorTextAlign(0, 0.5)`, `SeparatorTextPadding(20, 3)`.
- **Fixed + centered + DPI-correct windows:**
  ```lua
  ImGui.SetNextWindowSize(ctx, w, h, ImGui.Cond_FirstUseEver())
  -- center on Viewport_GetCenter(ImGui.GetWindowViewport(ctx))
  -- divide w/h by ImGui.GetWindowDpiScale(ctx)
  ```
- **Scrollable panes get a `BeginChild`** with the border flag, leaving footer room:
  `BeginChild(ctx, "list", 0, -ImGui.GetFrameHeightWithSpacing(ctx) * 1.5, 2)`.
- **Tabular data uses `BeginTable`**, never columns of `Text`:
  `TableFlags_Resizable | Borders | RowBg` + `TableSetupColumn` + `TableHeadersRow`.

---

## 3. Reserved-height info pane (preferred over tooltips)

For parameter-heavy panels, reserve vertical space once and swap help text in place.
Layout never shifts on hover, and help is always visible.

```lua
local INFO_LINE_SPACING = ImGui.GetTextLineHeightWithSpacing(ctx)
local INFO_AREA_HEIGHT  = INFO_LINE_SPACING * INFO_MAX_LINES + 5

-- each widget sets: hovered_id = "WIDGET_NAME"
ImGui.SetCursorPosY(ctx, body_start_y + INFO_AREA_HEIGHT + 18)
```

Tooltips are the fallback, not the default: `SetItemTooltip`, and `HoveredFlags_DelayNormal()`
to suppress flash-popups.

---

## 4. Interaction polish (cheap, do it)

- `BeginDisabled` / `EndDisabled` for controls that don't apply. Never hand-grey.
- **Selected row = recolored `Button`:** `PushStyleColor(Col_Button, ...)` around the active
  item only. No custom row widget.
- **Splitter:** `Button("##splitter", -1, 3)` + `GetMouseDelta(ctx)` +
  `SetMouseCursor(ctx, ImGui.MouseCursor_ResizeNS())`.
- **Right-click reset:** `if ImGui.IsItemClicked(ctx, 1) then reset() end`.
- **Shortcuts gated:** `if not ImGui.IsAnyItemActive(ctx) then ... end`, so typing never fires them.
- **Unsaved indicator:** `WindowFlags_UnsavedDocument` + blinking `TextColored`, gated on
  `ImGui.GetTime(ctx) % 0.40 < 0.20`.
- **Modals:** `Cond_Appearing()` for centering, `SetItemDefaultFocus` on the primary button.
- **Empty states:** print a centered "nothing here" line. Never render an empty table.

---

## 5. Assets: load once, attach once

One init pass, one frame pass. Never `CreateFont`/`CreateImage` inside the draw loop.

```lua
-- init only
local font = ImGui.CreateFontFromFile(ctx, path, 16)
ImGui.Attach(ctx, font)
local icon = ImGui.CreateImage(ctx, path)
```

For toolbar buttons with icon + label, prefer a plain `Button` + `GetItemRectMin` +
`DrawList_AddImage` / `DrawList_AddText` inside the item rect over `ImageButton`,
whose square sizing fights every non-square icon.

---

## 6. Flat by default

Only 2 of 20 surveyed scripts used `BeginTabBar`, 2 used `CollapsingHeader`. The UIs that
read as clean are **flat**: one window, separator headings, full-width stacks, a footer.

Tabs and collapsibles are for configuration dialogs, not main tool windows.

---

## 7. Style object shape (when there is more than one theme)

Semantic names, not raw `Col_*` at call sites:

```lua
styles.dark = {
  colors = { window = 0x1C1C21FF, panel = 0x292930FF, accent = 0x59BFFFFF },
  fontSizes = { regular = 16 },
  styleVars = { FrameRounding = 0, GrabRounding = 0 },
}
```

One `apply(style) -> (fontPushed, varCount, colorCount)` function maps the names. Never add a
theme system until there is a second theme that someone actually uses.

---

## 8. DrawList panels (QikWhoosh / ReaBlender)

These hand-draw, so ImGui's layout engine gives nothing for free. Compensate:

- Every hand-computed X/Y comes from a shared layout table at the top of the draw function.
  No magic numbers mid-draw.
- Row height, gutter and column widths are constants, not repeated literals.
- Hover/focus styling is driven by one `hovered_id`/`active_id`, same as the reserved info pane.
  Not per-widget ad-hoc booleans.
- `SeparatorText` and the style helpers still apply to any *real* ImGui widgets mixed into a
  DrawList panel.

---

## Sources

`ReaSoundly - Common Functions.lua:637-1010` (push-count helpers, custom widgets),
`JKK_XYPad.lua` (canvas, splitter, column arithmetic),
`JKK_Visualizer Editor.lua` (reserved-height info pane, header band),
`LAx_Shared_Styles.lua` (semantic style objects),
`LAx_Shared_SettingsGui.lua` (tabs, unsaved indicator, modals),
`PluginUsage - Report.lua` (tables, filters, empty states),
`mc_Region Render Exporter.lua` (font hierarchy, styled separators).
All under `C:/Users/edwar/AppData/Roaming/REAPER/Scripts`.
