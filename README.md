# Edvvrdd Reaper tools for Game audio

REAPER scripts for game audio, installable via ReaPack.

## Tools

- **ReaBlender** — Multiband rig manager: bands and sample buckets built on the selected track, linked crossover frequency/overlap controls, a filter response plot, per-band level/gain/mute/solo, and a picker for your own visualizer plugin. Ships `ReaBlender.lua` and `ReaBlenderFilter.jsfx`. Requires [ReaImGui](https://github.com/cfillion/reaimgui).
- **QikWhoosh** — Whoosh envelope tool. Select a folder track, shape a volume + pan curve, and write it as native track envelopes over the time selection (or the child items). Adds the bundled `QikWhoosh.jsfx` granulator to the first-layer child tracks. Requires [ReaImGui](https://github.com/cfillion/reaimgui).
- **ReaHaptics** — Turns a REAPER audio item into a haptic curve and exports it for Unreal (CSV), Unity (AnimationCurve JSON), or Godot 4 (`.tres`). Requires ReaImGui.

- **ReaCap** (v1.0.0) — LICEcap handler. Arm it, frame the capture area in the bundled [LICEcap](https://github.com/justinfrankel/licecap) (v1.32 patched with a global hotkey, zero preroll, no Save dialog, and fast LCF compression; GPL, patch and build script in `ReaCap/source`), then press your hotkey from any window to start/stop. Supports clip title/title frame, elapsed time, mouse clicks, auto-stop, and configurable FPS; auto-imports the `.lcf` clip onto the selected track at the edit cursor. Requires ReaImGui and [js_ReaScriptAPI](https://github.com/juliansader/ReaExtensions).
- **ReaStats** (v1.0.0) — render-gated VST/FX usage tracker and recap dashboard (`ReaStats_Tracker.lua` + `ReaStats_Overview.lua`). Run `ReaStats_Tracker.lua` as a toggleable background action (or startup action): plugins added and removed before a render log as abandoned experiments, while plugins present when a render finishes (including bypassed) log as committed use. Open `ReaStats_Overview.lua` for a Wrapped-style recap, sortable triage table (Workhorse / Hidden Gem / Exp. Trap / Dusty), 12-week trends, same-track chains, and category overlap against your installed FX. Overview requires ReaImGui.

## Install

1. Install [ReaPack](https://reapack.com)
2. In REAPER: **Extensions → ReaPack → Manage repositories → Import/export → Import repositories**
3. Paste:

```
https://raw.githubusercontent.com/Edvvrdd/ReaperTools/main/index.xml
```

4. **Extensions → ReaPack → Synchronize packages** — the scripts appear in the Actions list

## License

MIT
