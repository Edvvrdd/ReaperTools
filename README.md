# Edvvrdd Reaper tools for Game audio

REAPER scripts for game audio, installable via ReaPack.

## Tools

- **ReaBlender** — Multiband rig manager: bands and sample buckets built on the selected track, linked crossover frequency/overlap controls, a filter response plot, per-band level/gain/mute/solo, and a picker for your own visualizer plugin. Ships `ReaBlender.lua` and `ReaBlenderFilter.jsfx`. Requires [ReaImGui](https://github.com/cfillion/reaimgui).
- **QikWhoosh** — Whoosh envelope tool. Select a folder track, shape a volume + pan curve, and write it as native track envelopes over the time selection (or the child items). Adds the bundled `QikWhoosh.jsfx` granulator to the first-layer child tracks. Requires [ReaImGui](https://github.com/cfillion/reaimgui).
- **ReaRandomMod** (FX Randomizer & Modulator) — One-click randomizer for the focused or last-touched track FX: amount + avoid-extremes controls, bypass/wet/gain guardrails, lock parameters and re-roll the rest, optional native REAPER LFOs on rolled parameters. Requires REAPER 7+ and [ReaImGui](https://github.com/cfillion/reaimgui).
- **ReaHaptics** — Turns a REAPER audio item into a haptic curve and exports it for Unreal (CSV), Unity (AnimationCurve JSON), or Godot 4 (`.tres`). Requires ReaImGui.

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
