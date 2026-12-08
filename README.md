# SoundDevEd — REAPER Tools

REAPER scripts and JSFX effects for game audio, distributed via ReaPack.

| Tool | Description |
| --- | --- |
| [ReaBlender](#reablender) | Multiband rig manager with linked crossovers and sample buckets |
| [QikWhoosh](#qikwhoosh) | Envelope-driven whoosh shaper + real-time granulator |
| [ReaHaptics](#reahaptics) | Audio-to-haptic curve editor & exporter (Unreal / Unity / Godot) |
| [ReaCap](#reacap) | Global-hotkey screen capture via patched LICEcap with auto-import |
| [ReaStats](#reastats) | Render-gated VST/FX usage tracker and recap dashboard |

## Requirements

- **REAPER 7+**
- **[ReaPack](https://reapack.com)** (for installation and updates)
- **[ReaImGui](https://github.com/cfillion/reaimgui)** (required by all UI windows; install via ReaPack)
- **[js_ReaScriptAPI](https://github.com/juliansader/ReaExtensions)** + **Windows** (required by **ReaCap** only)

## Install

1. In REAPER, open **Extensions → ReaPack → Manage repositories → Import/export → Import repositories**.
2. Paste the repository URL:

   ```text
   https://raw.githubusercontent.com/Edvvrdd/ReaperTools/main/index.xml
   ```

3. Run **Extensions → ReaPack → Synchronize packages**. Scripts appear in the Action List under `SoundDevEd`.

---

## Tools

### ReaBlender

Multiband rig manager (`ReaBlender.lua` + `ReaBlenderFilter.jsfx`). Select a track and run to build a parent folder with 2–6 band folders (each with a LP/BP/HP filter) and sample-bucket tracks underneath. Includes linked crossover frequency and overlap controls, a filter response plot, per-band peak meters, gain/mute/solo, bucket counters, and a picker for your own visualizer plugin.

<!-- Add demo GIF here -->

### QikWhoosh

Whoosh envelope tool (`QikWhoosh.lua` + `QikWhoosh.jsfx`). Select any track with a valid time selection, shape a volume and pan curve on the diamond canvas, and write native track envelopes. When a folder track is selected, can also add the bundled real-time granulator JSFX to its first-layer child tracks.

<!-- Add demo GIF here -->

### ReaHaptics

Haptic curve generator (`ReaHaptics.lua`). Converts a REAPER audio item into an editable haptic curve with live XInput controller preview (Windows) and exports to Unreal Engine (CSV), Unity (`AnimationCurve` JSON), or Godot 4 (`.tres`).

<!-- Add demo GIF here -->

### ReaCap

Global-hotkey screen capture handler (`ReaCap.lua` + bundled patched [LICEcap](https://github.com/justinfrankel/licecap) v1.32). Arm it, frame the capture region in LICEcap, and press your global hotkey from any window to start and stop recording with zero preroll and no Save dialog. Supports an optional global marker hotkey (drops `<title> 1`, `<title> 2`, ... markers on import, plus a `<title>` marker at the start of every clip), clip titles, title frames, elapsed time, mouse clicks, auto-stop, and configurable FPS; automatically imports the `.lcf` clip onto the selected track at the edit cursor.

<!-- Add demo GIF here -->

### ReaStats

Render-gated VST/FX usage tracker and recap dashboard (`ReaStats_Tracker.lua` + `ReaStats_Overview.lua`). Run `ReaStats_Tracker.lua` as a toggleable background action (or startup action): plugins added and removed before a render log as abandoned experiments, while plugins present when a render finishes (including bypassed) log as committed use to `<ResourcePath>/Data/ReaStats.csv`. Open `ReaStats_Overview.lua` for a Wrapped-style recap, **Reaper Wrapped** scheduled auto-popup (pick a date and repeat cadence), sortable triage table (*Workhorse / Hidden Gem / Exp. Trap / Dusty*), 12-week trends, same-track chains, category overlap against your installed FX, and a two-step Reset button.

<!-- Add demo GIF here -->

---

## License

- All ReaScripts and JSFX effects in this repository are licensed under the **MIT License**.
- **ReaCap** bundles a modified build of [LICEcap](https://github.com/justinfrankel/licecap) v1.32 (`ReaCap/licecap.exe`), which is licensed under the **GNU General Public License v2** (see [`ReaCap/LICEcap-license.txt`](ReaCap/LICEcap-license.txt)). The full patch and build script are included in [`ReaCap/source/`](ReaCap/source/).
