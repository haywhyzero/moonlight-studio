# Hardware requirements

**Status:** preliminary, derived mainly from the M3 benchmarks on 2026-11-17.
Tier C is measured. Tier A and Tier B are projections from the implementation
plan's GPU classes and must be confirmed on those machines before the installer
markets them as verified.

## Minimum to run the app and its outputs

| Component | Requirement |
|---|---|
| OS | Windows 10 22H2 or Windows 11, x64 |
| CPU | 2 cores / 4 threads (the development floor is a 2C/4T Core m7-6Y75) |
| RAM | 8 GB (measured peak ~0.9 GB for InSwapper on CPU, plus Windows and the browser/call app) |
| GPU | DirectX 12-capable integrated GPU for DirectML; otherwise ONNX Runtime falls back to CPU and is much slower |
| Disk | ~150 MB for the app, virtual camera, and Python worker scripts. FFmpeg, the portable Python runtime, and model weights are optional downloads from the Models tab under `%LOCALAPPDATA%\Moonlight Studio\engines`, and can add several GB (InSwapper plus its recognition model is ~728 MB); each engine's Python environment lives in that folder too, and the uninstaller asks before deleting them |
| Camera | Any DirectShow webcam; FFmpeg opens the closest advertised mode to 640×360@24 |
| Audio output | WASAPI playback endpoint; VB-CABLE is required only for the virtual microphone |

The "Moonlight Studio Camera" filter is x64-only. 32-bit applications do not see
it, and a 32-bit Studio build cannot load the native writer (registration and
shared memory are both 64-bit).

## Measured development floor (Tier C)

Machine: Intel Core m7-6Y75 (2C/4T), Intel HD Graphics 515, 7.88 GB RAM,
Windows 10 Pro 22H2. All numbers are p50 from `docs/perf/` JSON records.

| Path | Result | Verdict |
|---|---|---|
| Camera → preview passthrough (`mock_avatar`) | capture 24–30 fps; preview limited by the capture rate | usable |
| InSwapper, `auto` (DirectML with CPU fallback) | 10.47 s/frame (~0.10 fps); swap 9.42 s of it; peak RSS 265 MB | functional, not live |
| InSwapper, `cpu` | 56.58 s/frame; peak RSS 899 MB (~5.4× slower) | not usable |
| LivePortrait, `auto` | 51.8 s/frame (~0.02 fps), 288×288 output; peak RSS 138 MB | experimental, not live |
| Virtual camera pacing | ~26–30 fps once a consumer connects | usable |

Startup on this machine: InSwapper model create/prepare ~212 s / ~112 s cold
(the first run after a reboot is the worst case); LivePortrait prepare ~85 s.
Warm starts are much faster but were not separately measured.

## Recommended tiers (projection)

| Tier | Reference hardware | Intended experience | InSwapper | LivePortrait |
|---|---|---|---|---|
| A | Windows 11, 16 GB, 6–8 cores (i5-1235U / Ryzen 5 5600U class), Iris Xe / Vega 7 | live avatar at a reduced frame rate | target ≥ 5 fps @ 640×360 (stretch 10) | target ≥ 1 fps, still experimental |
| B | 8 GB, 4 cores, UHD 620 | usable face swap at low frame rate | target ≥ 2 fps | "experimental, ≥ 0.5 fps" |
| C | this laptop (HD 515, 8 GB) | demo / development | measured ~0.1 fps | measured ~0.02 fps |

Tier A/B values come from GPU-class scaling, not from runs on those exact
machines. Treat them as purchase guidance, not guarantees, until the first-run
hardware probe in M8 writes a measured report.

## Practical guidance

- The pipeline is compute-bound by the avatar engine, not by capture or the
  virtual camera. A faster GPU is the only change that materially improves
  InSwapper; the 554 MB swap model dominates inference (85% of the frame).
- Use the `cpu` provider only for diagnostics. It is 5.4× slower than DirectML
  for InSwapper and 2–4.8× slower per LivePortrait stage.
- A 640×360 camera mode is enough. Higher capture resolutions only add copy and
  scale cost at this stage; the filter and the engines work on the same frame.
- Keep at least 1 GB of free RAM while streaming: the Python worker and the
  shared-memory camera mapping (about 24 MB) live alongside the app.
- The setup includes the Python worker scripts but not Python itself. Local
  voice and avatar engines use the portable runtime from the Models tab; Models
  creates one `.venv` per engine and installs that engine's packages, so you do
  not manage environments by hand. Cloud JoyAI needs no local Python or models.
