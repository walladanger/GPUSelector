# GPU Selector

Per-app GPU assignment + live telemetry. Desktop shortcut **GPU Selector** opens a
**frameless standalone app** (WebView2 — independent of Chrome/Edge browser).
`GPUSelector.bat` is a fallback that opens the same panel in your browser.
UI served at http://127.0.0.1:10300.

Three tabs: **Live** (graphs), **Selector** (per-app GPU assignment),
**System** (per-GPU process/model detail).

### Live — GPU Live Graphs style monitor

- Stacked or 2x2 full-width panels (Grid / Stack toggle in the toolbar):
  **GPU usage (%)**, **VRAM used (GiB)**,
  **Temperature (C/F)**, **Board power (W)**, plus optional **Core clock** and
  **Fan speed**.
- One trace per GPU with stable identity colours (3090 #1 green, 3090 #2 red,
  4070 amber). Click a legend name to highlight that card; click again to clear.
- Per-panel **style** (Line / Filled / Gradient / Dashed / Hatched), **zoom**
  (1x-16x, buttons or mouse wheel), and a shared **history** range
  (30 s, 1-30 min, 1 h) from a server-side ring buffer.
- Clock-time or relative time axis, hover crosshair with per-GPU values,
  Pause/Resume, Always-on-top (desktop app), and **Export CSV / JSON**.

### Selector

- **GPU cards:** VRAM bar, utilization %, temperature, power draw, clocks, and
  chips for which apps hold compute contexts on each card.
- **App rows:** dot = process running in background; **glowing row** = actually
  holding GPU resources or a loaded model. Loaded model chips show name,
  parameter size, quantization, VRAM size, context, and Ollama unload countdown.
- **Launch:** the play button starts the app with its current assignment (or its
  session default), without touching any other app. If it is already running the
  panel reports that instead of opening a second instance.
- **Block GPU access:** the power button stops the app and refuses to start it
  again from the panel until re-enabled. Its selector and Apply turn off while
  blocked.
- **Token speed:** live eval tok/s for Ollama (parsed from its debug log, plus
  prompt tok/s and speculative-decoding acceptance), and an on-demand
  **speedometer test menu** for Ollama / LM Studio loaded models.

### System

- One tall card per GPU: driver, PCIe link, power limit, util, VRAM, temp, power,
  clock, fan.
- **In use now:** every process on that card with PID, mapped app, resident
  model, and dedicated VRAM from the Windows `GPU Process Memory` counter
  (`Win32_PerfFormattedData_GPUPerformanceCounters_GPUProcessMemory`), fetched
  on demand and cached. Remaining processes are collapsed into a count.
- **Resident models:** name, quantization, size, context per card.

### Settings

Visual presets and custom accent, refresh interval (1-8 s), history window,
C/F, graph height and layout (Grid / Stack), time axis, grid, per-graph on/off +
style + zoom, always on top, pause, and a debug log ring with save/export.

## What it does

- 4-way selector per app: **3090 #0 / 3090 #1 / 4070 / Dual 3090**.
- **Apply** restarts server apps (Ollama, LM Studio, ComfyUI, ...) with
  `CUDA_VISIBLE_DEVICES` set to the chosen GPU UUID(s). Launcher entries start a
  new instance with that environment, which also reaches any server they auto-start.
- **Block GPU access** stops the app (running its stop script when it has one)
  and makes the selector, Apply and Launch refuse it until unblocked. Blocking is
  session-scoped, like the assignments, and resets at relaunch.
- **Resets at relaunch:** each launch starts a fresh session (defaults:
  LM Studio -> 3090 #0, Ollama -> 3090 #1, everything else -> Dual). Apps keep
  their last applied GPUs until re-applied. Quit button / closing the app stops
  the panel server.

## Notes

- GPU UUIDs discovered from `nvidia-smi -L` at startup (first 3090 = #0, second
  = #1, plus the 4070). Per-app overrides bypass the user-level two-3090
  `CUDA_VISIBLE_DEVICES`, so the 4070 option works.
- Big models in Dual mode layer-split across both 3090s automatically; single-card
  modes keep the other card free (an idle model there may need to unload first:
  Ollama ~5 min, LM Studio JIT TTL).
- Ollama live speed needs `OLLAMA_DEBUG=1` (already set) so `server.log` contains
  `print_timing` lines. LM Studio speed uses the speedometer probe (wall-clock estimate).
- Graph samples are collected on each `/api/state` poll into a 1-hour ring buffer
  (one sample/second). The window is requested with `?window=<seconds>` and
  downsampled to 600 points.
- `nvidia-smi` reports `used_memory` as `[N/A]` on WDDM, so per-process VRAM comes
  from the GPU performance counters instead. That query costs ~0.3 s and is only
  served by `/api/procs` when the System tab is open (3 s cache).
- Add apps by extending the `$Apps` catalog in `GPUSelector.ps1`; only entries
  whose target exists are shown. `pathmatch` drives GPU-activity attribution.

## Layout

```
GPUSelector.ps1     server + process/GPU/telemetry logic
ui.html             the panel UI
GPUSelector.bat     browser fallback launcher
GPUSelector.exe     frameless WebView2 app (icon) used by the shortcuts
GPUSelector.ico     icon (make-icon.ps1 rebuilds it)
src\GPUSelectorApp.cs  app source (csc /r:WebView2 DLLs /win32icon:GPUSelector.ico)
Microsoft.Web.WebView2.*.dll + WebView2Loader.dll   WebView2 SDK (from NuGet)
webview2-data\      app web profile
```