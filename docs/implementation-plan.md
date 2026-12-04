# Moonlight Studio — Live Camera & Engine Bring-Up Plan

**Status:** IN PROGRESS — M0 done; M1 code complete and tests green (2026-11-17).
**Next gate:** manual live-camera run of InSwapper and LivePortrait to judge
frame rate before choosing M2/M3 scope.
**Last updated:** 2026-11-17
**Scope:** make InSwapper and LivePortrait usable on a live camera, ship our own
virtual camera (no OBS dependency), and produce a measured minimum-hardware
spec instead of guesses.

This document is the execution plan we follow. Milestones are ordered and each
one has an exit criterion. Update the checkboxes as we go; do not mark a task
done without the verification named in its exit criterion.

---

## 1. Goal / definition of done

The program is done when all of the following are true on a clean Windows
machine:

1. A physical webcam feed is captured in-process or via a bundled capture
   backend at 640×360, with no external install beyond the app.
2. InSwapper and LivePortrait both run on that live feed and their output is
   visible in the Studio preview with real, measured FPS/latency.
3. The processed feed appears as **"Moonlight Studio Camera"** in at least
   Chrome (`getUserMedia`), Zoom, and Discord — with **no OBS installed**.
4. Failures are visible in the UI (banner + diagnostics), never console-only.
5. `flutter test` and `python -m unittest discover -s python/tests` pass; the
   real-model smoke tests pass on the target machine.
6. `docs/hardware-requirements.md` exists and is generated from our benchmark
   runs (Tier A target, Tier B minimum, Tier C dev floor), with per-engine FPS.
7. A release installer installs on a clean Windows 11 VM and the app starts,
   enumerates devices, and produces output without a dev environment.
8. All docs agree with the code (see §8 ledger); no stale "weights missing" or
   "OBS required" claims remain.

**Non-goal for this pass:** real-time LivePortrait at 24 fps. The model is
portrait reenactment with five ONNX passes; on integrated GPUs it will be
low-FPS by design. We aim for "usable and honest" (≥1 fps, no stalls) and label
it experimental. InSwapper is the real-time path.

---

## 2. Verified starting point (2026-11-16)

Measured on this machine (Intel HD Graphics 515, CPU/DirectML fallback), not
inferred:

| Item | Result |
|---|---|
| InSwapper weights | `models/faceswap/inswapper_128.onnx` 554,253,681 B; `recognition_model.onnx` 174,383,860 B |
| InSwapper runtime create / prepare / swap | 50.6–60.3 s / 53.8–86.7 s / **13.1–13.9 s steady** (p50 **13.68 s** over 8 frames — not warmup) |
| LivePortrait worker `prepare` (real IPC) | **84.9 s** |
| LivePortrait worker `frame` (real IPC) | **50.4 s**, then **47.4 s** |
| Direct adapter (earlier probe) | 90.8 s create / 29.6 s prepare / 61.0 s frame |
| Motion tracker, first frame 640×360 (warm) | 12.8 s (DirectML → CPU fallback); later frames **0.4 s** |
| Motion tracker, first frame 498×501 (cold) | 54.4 s |
| `det_10g.onnx` on DirectML | `Reshape_223` → `80070057 The parameter is incorrect`; caught, CPU session rebuilt once per process, inference then succeeds |

Known architectural defects this plan fixes:

- `StudioSession` derives `needsMotion` from `supportsIdentitySwap`, so
  LivePortrait starts the motion tracker **and then ignores `motion`**
  (`liveportrait_worker/main.py` frame handler never reads it).
- Video crosses the Dart↔Python boundary as **PNG → base64 → JSON → PNG**,
  including pure-Dart `img.encodePng` on the UI isolate (`frame_codec.dart`).
  This is a large, avoidable latency/jank source.
- Worker/engine errors are `print`ed (`CapturePipeline.onError`) and never
  reach the UI.
- Frame outputs are labelled with the camera's width/height even when the
  worker returns avatar-sized pixels (LivePortrait `paste_back`).
- Fixed worker ports (8800/8801/8804) collide on multi-instance or leftover
  processes.
- OBS is a hard dependency for output; `MediaFoundation`/DirectShow virtual
  camera is not implemented.
- Docs contradict the repo (see §8).

**M1 status (2026-11-17):** motion gating, error surfacing, output dimensions,
dynamic ports, tracker warm-up, and the `wmic` replacement are implemented and
covered by tests. The PNG/base64 transport defect is M2; the virtual camera
defect is M4.

---

## 3. Target architecture

```text
Physical webcam
  └─ CameraCapture (FFmpeg dshow today, MF backend optional)
       └─ FrameBus (BGRA, monotonic timestamps, bounded)
            └─ CapturePipeline (latest-frame scheduler + metrics)
                 └─ StudioSession
                      ├─ MotionTracker   [only if an engine consumes motion]
                      ├─ AvatarEngine    [InSwapper | LivePortrait | Mock]
                      ├─ LipSyncEngine   [optional]
                      └─ Output
                           ├─ Preview (RawFramePreview, latest frame only)
                           └─ VirtualCameraProvider
                                ├─ MoonlightVirtualCameraProvider (default)
                                └─ ObsVirtualCameraProvider (fallback / control plane)

Dart ⇄ Python transport (v2):
  binary WebSocket frame = [u32 headerLen][JSON header][raw BGRA/JPEG payload]
  no base64, no PNG round-trip on the hot path
```

---

## 4. Architectural decisions

**AD-1 — Pipeline stages are capability-driven, not special-cased.**
Add `AvatarEngineCapabilities.motionInput` with values `none | landmarks |
headPose`. `StudioSession` starts the tracker only when the selected engine
declares a need. InSwapper and LivePortrait declare `none`; `MockAvatar` is
`none`; future engines declare what they actually read. Delete the
`!supportsIdentitySwap` proxy. This also makes the architecture diagram and
docs truthful.

**AD-2 — Binary frame transport (protocol v2).**
Keep JSON for control (`init`/`prepare`/`result` metadata), send pixels as a
single binary WebSocket message with a small JSON header. Dart sends raw BGRA;
Python returns BGRA (or JPEG for large outputs, chosen by a header flag).
Remove `img.encodePng` from the hot path. Keep a compatibility flag for one
milestone so we can A/B measure it.

**AD-3 — Own user-mode virtual camera, OBS optional.**
A DirectShow source filter (user-mode COM DLL, x64, no kernel driver, no WDK)
exposes `Moonlight Studio Camera`. Pixels arrive over a named shared-memory
ring written by Dart via FFI. Registration is a one-time `regsvr32`; for
development it writes per-user HKCU keys and needs no admin, while the
production installer registers it for all users. `ObsVirtualCameraProvider`
stays as a fallback. If a target app only enumerates Media Foundation cameras,
we add an MF virtual camera in a follow-up (Windows 11 24H2+); validate this in
the M4 spike before building the full filter.

**AD-4 — Provider policy is measured, not "DirectML always".**
DirectML currently gets priority for every model, and one model is known to
fail on it. Add `MOONLIGHT_ORT_PROVIDER=auto|cpu|dml` and per-model overrides;
the auto policy uses a cached benchmark result. The benchmark is part of the
build, not a one-off script.

**AD-5 — Errors are first-class state.**
`PipelineHealth { ok | degraded | failed, stage, message, detail }` is exposed
by `StudioSession`; `CapturePipeline` reports into it; the UI shows a banner
with "copy diagnostics"; logs go to
`%LOCALAPPDATA%\MoonlightStudio\logs\studio-YYYYMMDD.log` (rotating).

**AD-6 — Engine output metadata is authoritative.**
Workers return `width`, `height`, and `format` in the result header; Dart
never guesses dimensions from the input frame. This prevents the
LivePortrait/avatar-size mismatch from becoming a compositor or lip-sync bug.

**AD-7 — Docs derive from measurements.**
One dated benchmark JSON per machine (`docs/perf/…json`), and one status table
generated from it. Prose docs link to that table instead of restating numbers.

---

## 5. Milestones

Sizes: S ≤ 0.5 day, M ≈ 1–2 days, L ≈ 3–5 days of focused work. The real
calendar time depends on how often we stop for device testing.

### M0 — Baseline, repo hygiene, safety net (S)

- [ ] Agree on branch strategy; create `feat/live-camera` from current work.
      _Deferred by owner: work stays uncommitted on the current tree for manual
      testing; branching happens once M1 is signed off._
- [x] Untrack `.venv` (`git rm -r --cached .venv`), extend `.gitignore`
      (`app/build/`, `.dart_tool/`, logs, probe outputs, model dirs). Requires
      your approval because it touches the staged index. **Done:** `.venv` is
      out of the index (still on disk); model weights and probe outputs are
      ignored.
- [x] Record baseline: `flutter test`, `python -m unittest discover -s
      python/tests` (pytest is not installed in `.venv`), current app startup
      on the dev machine. **Done:** 10 Python tests green; baseline timings in
      `docs/perf/2026-11-16-hd515.json`.
- [x] Add `scripts/bench/README.md` stating the reference machine and method.
- [x] Move probe artifacts (`*_probe_out.png`, `lp_ws_out_*.png`) out of the
      repo root into a git-ignored `artifacts/` folder.

**Exit:** clean `git status` apart from intentional changes; tests green;
baseline numbers written to `docs/perf/2026-11-16-hd515.json`.

### M1 — Pipeline correctness and UX (M)

- [x] Add `motionInput` capability + `StudioSession` gating; update
      `MockAvatarEngine`, `InSwapperEngine`, `LivePortraitEngine` and tests.
- [x] Add `MotionTracker.warmUp()`; run it during `start()` with its own
      timeout and one retry, so the DirectML fallback is never paid on a live
      frame.
- [x] Replace the hardcoded 30 s per-frame tracker timeout with a configurable
      value (`frameTimeoutMs`). Repeated-failure escalation is deferred: each
      failure is reported immediately through `PipelineHealth` instead of
      waiting for a threshold.
- [x] Implement `PipelineHealth` + UI banner + copy-diagnostics; wire
      `CapturePipeline.onError`, device errors, and per-stage exceptions into
      it. Worker exits and per-frame timeouts surface as stage failures on the
      next frame rather than through a separate liveness poll.
- [x] Add a status strip: real FPS, latency, dropped frames. Keep the last good
      frame on screen with a "stale N s" badge instead of a frozen/blank
      preview. (Explicit "warming up / processing" engine state text is
      deferred to the M5 status surface.)
- [x] Return real output dimensions from workers (AD-6); add tests for a
      512×512 avatar with a 640×360 camera.
- [x] Dynamic worker ports: bind port 0 in Dart, pass `--port`; fail clearly
      on collision. Update all three engines. **Done for all five worker
      engines** (motion, InSwapper, LivePortrait, Wav2Lip, MuseTalk).
- [x] Replace `wmic` polling in `MetricsCollector` (removed on newer Windows)
      with a supported API (`GetSystemTimes` + `GlobalMemoryStatusEx` via
      kernel32 FFI); show "N/A" when unavailable.

**Exit:** LivePortrait starts with **no** motion worker; a forced engine error
shows a UI banner; first preview frame arrives without a 30 s timeout; tests
cover gating, health, and output dimensions.

### M2 — Binary transport v2 (L)

- [x] Write `docs/worker-protocol.md` (framing, endianness, formats, seq,
      error semantics, size limits).
- [x] Implement Dart `BinaryFrameCodec` + `WorkerIpcClient.sendFrame`;
      keep JSON behind the `transport: binary|json` engine setting.
- [x] Implement Python `protocol/frames.py` (parse/build header+payload);
      update `faceswap_worker`, `liveportrait_worker`, and `motion_worker`.
      Wav2Lip/MuseTalk stay on v1 for now: Wav2Lip's frame carries two
      payloads and neither stage is implemented yet.
- [x] Send BGRA directly; the three active engines no longer call
      `FrameCodec.toPngBytes` on the live path. Worker replies are raw BGRA
      too, so the preview decodes without PNG.
- [x] A/B benchmark at codec level: `docs/perf/2026-11-17-transport.json`.
      Dart v1 encode+base64 was 214 ms p50 versus 1.3 ms for v2 framing on a
      640×360 frame; Python decode cost is unchanged. Full live round-trip
      and UI jank still need an app run (next manual test).
- [ ] Remove v1 code path after the numbers are recorded (separate commit).
      Deliberately kept for one milestone as a fallback.

**Exit:** ≥3× lower frame round-trip overhead than v1 at 640×360, no base64 or
PNG in the live path, all worker tests green. Codec-level target is exceeded
(≈165× on the Dart encode step); the live round-trip confirmation is pending
the next manual run.

### M3 — Engine performance and provider policy (L)

- [x] Benchmark harness `scripts/bench/bench_engines.py`:
      per-stage timings for InSwapper (detect / landmarks / swap / paste /
      encode) and LivePortrait (crop / motion / warp / spade / paste + all
      five models), warm and cold, provider matrix via env, 640×360 and
      512×512, configurable frames, p50/p95, peak RSS, JSON output.
- [x] Add `MOONLIGHT_ORT_PROVIDER` + per-model policy in `onnx_session.py`;
      persist the chosen policy in each engine's app settings
      (`onnxProvider`, `onnxModelProviders`) and pass it through
      `WorkerManager`; provider dropdowns in Effects for motion/avatar.
- [x] Investigate why InSwapper takes 13 s steady (detection vs landmarks vs
      swap vs paste): time each stage with 20 frames. If detection dominates,
      evaluate a lighter detector (YuNet / `det_500m`) or reusing tracker
      landmarks; if the swap model dominates, tune provider/threads and adjust
      the target instead of pretending.
      **Result:** swap 9.42 s (inference 8.91 s) of 10.47 s; detection 0.73 s;
      landmarks 0.03 s; encode 0.22 s. The swap model dominates, so a lighter
      detector cannot reach 3×. CPU is 5.4× slower (56.6 s/frame), so DirectML
      stays the default. Recorded in `docs/engines.md` and
      `docs/perf/2026-11-17-inswapper-*.json`.
- [x] Investigate LivePortrait per-model provider placement; test CPU-only vs
      DML for each of the five models. Add intra-op thread and graph-optimization
      settings.
      **Result:** all five models stay on DirectML on this GPU. Warping on CPU
      is 114.7 s vs 23.9 s on DML (4.8× slower) and spade on CPU is 42.6 s vs
      21.0 s (2.0× slower); the mixed runs also confirmed the per-model env
      actually binds each session. Thread/graph-opt env wiring lives in
      `onnx_session.py` (`MOONLIGHT_ORT_INTRA_OP_THREADS`,
      `MOONLIGHT_ORT_GRAPH_OPT`).
- [ ] Avoid redundant detection: crop/detect once per N frames with a
      landmark/bbox tracker between detections (only if measurements justify
      it; do not add complexity speculatively).
      **Decision:** not justified. Detection is 0.73 s of a 10.47 s InSwapper
      frame (7%) and crop 4.6 s of a 51.8 s LivePortrait frame (9%); both
      engines are dominated by other stages, so a tracker would add state and
      drift risk without moving the frame rate.
- [x] Add frame pacing per engine: send at `min(captureFps, engineFpsCap)`;
      default caps: InSwapper 15, LivePortrait 2, exposed in Effects as
      `frameRateCap` (0 = unlimited, absent = engine default).
- [x] Update `recommendedFps` values to measured reality (InSwapper 15 cap,
      LivePortrait 2 cap); measured per-frame numbers live in
      `docs/perf/` and the Effects hints instead of the capability field.

**Exit:** a benchmark table with per-stage, per-provider numbers and a clear
dominant-cost verdict for each engine; InSwapper total reduced by ≥ 3× on this
machine (or a documented explanation of the floor); LivePortrait ≥ 0.5 fps here
and ≥ 1 fps on Tier A. If a target is impossible, record it and adjust the
default/enablement policy instead of hiding it.

**Outcome (2026-11-17).** Both acceleration targets were measured and recorded
rather than met on Tier C:

| Target | Measured | Result |
|---|---|---|
| InSwapper ≥ 3× (10.5 s → 3.5 s) | swap inference alone is 8.9 s | Not reachable with `inswapper_128`; floor documented |
| LivePortrait ≥ 0.5 fps here | 0.019 fps (51.8 s/frame) | Not reachable; stays experimental, off by default |
| LivePortrait ≥ 1 fps on Tier A | not measured | Deferred to M8 on Tier A hardware |

Consequences already applied: InSwapper 15 fps and LivePortrait 2 fps caps
(pacing, not promises), measured-range hints in Effects, DirectML as the
measured default for every current model, and no detection-reuse tracker. A
faster InSwapper needs a different swap model; a faster LivePortrait needs a
smaller generator or faster class of GPU.

### M4 — Native virtual camera (L)

- [ ] **Spike first (1 day):** minimal DirectShow filter that shows a static
      frame; verify it is enumerated by Chrome, Zoom, Discord, and OBS on
      Windows 11. If not, pivot to Media Foundation virtual camera before
      writing more code.
      *Partially done (2026-11-18):* the filter enumerates and streams through
      DirectShow on Windows 10 (ffmpeg and `vcam_probe`); Chrome/Zoom/Discord
      on Windows 11 still need the manual checklist. No MF pivot needed so
      far.
- [x] `native/moonlight-vcam/`: C++ x64 in-proc COM filter, 640×360/1280×720
      RGB24/YUY2, 30 fps, MIT-licensed, no kernel component. Evaluate vendoring
      the MIT-licensed UnityCapture filter as a base before writing one from
      scratch; either way we own the installer and the shared-memory contract.
      *Written from scratch instead:* UnityCapture's repository is gone and
      surviving forks vendor Microsoft's DirectShow base classes, which have
      no clear shipping licence.
- [x] Shared-memory ring: named section + 3 buffers + seqlock + dimensions;
      Dart FFI writer (`MoonlightCameraWriter`), filter reader.
      The Dart side is `MoonlightCameraWriter`; the layout is byte-for-byte
      pinned by a widget test against `vcam_shared.h`.
- [x] `MoonlightVirtualCameraProvider` (register in `bootstrap.dart`,
      make it the default when registered; OBS remains a fallback).
      Implemented as `MoonlightVirtualCameraProvider`, default provider id
      `moonlight_studio_camera`.
- [x] Installer step: elevated `regsvr32` + uninstall; document manual
      registration for dev; code-sign the DLL and installer for production.
      *`installer/moonlight-studio.iss` registers the DLL machine-wide and
      unregisters it on uninstall; `installer/build-installer.ps1` stages the
      release, can self-sign for local builds, and uses `signtool` when a real
      certificate is configured. `ISCC` 6.7.4 and 7.1.1 compile the setup and
      sign the uninstaller; a clean-VM install test is still pending.*
- [x] Handle "driver not installed" as a clear degraded state, not a crash.
      The provider exposes `unavailableReason`; `StudioSession` turns it into
      a degraded health banner while preview and audio keep running.
- [x] Virtual microphone: fix the startup crash caused by handing raw COM
      interface pointers to the `win32` wrappers instead of the allocated
      out-parameter cells. A missing or busy cable now degrades to a
      `virtual microphone` health banner rather than aborting the session.
      Verified on this machine with VB-CABLE present: enumeration, property
      store, activation, mix format, `getService`, the render pump and disposal
      all complete cleanly.
- [ ] 30-minute soak: no leak, no growing latency, clean stop/re-start.

**Exit:** "Moonlight Studio Camera" is selectable in Chrome (`getUserMedia`),
Zoom, and Discord, and shows the live processed feed with OBS fully closed.

**Outcome (2026-11-18):** frames travel Dart → `Local\MoonlightStudioCamera`
→ `moonlight-vcam.dll` → consumer. ffmpeg captures the Dart-written red/blue
test pattern with correct BGRA colour order at 640×480 and 1280×720, and the
source paces at ~26–30 fps once connected. Registration works without admin
(HKCU). Remaining: Windows 11 app enumeration, signing/installer, and the
soak.

### M5 — Real-time camera input hardening (M)

- [x] Probe device capabilities (`ffmpeg -list_options`); request a native
      format and avoid scaling when it matches.
      `FfmpegCameraFormats` parses the advertised modes and
      `chooseCameraFormat` prefers an exact 640×360 mode; FFmpeg's scale
      filter is only added when that mode differs. This also stopped cameras
      that do not advertise 640×360 from failing with "Could not set video
      options". Parser and selection have unit tests.
- [x] Low-latency flags and a documented command line; parse and surface
      "real-time buffer too full" instead of silently dropping.
      `-probesize 32 -analyzeduration 0` are passed before the input. Overruns
      increment a counter and raise a persistent degraded health banner with
      remediation (cleared after 10 quiet seconds). The command line and
      behaviour are documented in `docs/architecture.md`.
- [x] Add capture statistics (capture fps, frame age, queue depth) to the
      diagnostics panel.
      `PerformanceSample` now carries capture fps, capture frame age, queue
      depth, and overruns; the status bar shows them as `Capture <fps>/<age>/q<depth>`.
- [ ] Decide with measurements whether an in-process Media Foundation capture
      backend is needed; if yes, add `MediaFoundationCameraCapture` behind
      `CameraCapture` and keep FFmpeg as fallback.
      *Tentative decision (2026-11-18): keep FFmpeg for now.* It captured our
      own DirectShow source at ~25–30 fps on the development laptop, and the
      remaining bottlenecks are engine compute, not capture. Revisit only if
      the live-camera run shows capture-side stalls that the new counters
      attribute to FFmpeg rather than the engine.
- [ ] Audio: verify mic/camera timestamp alignment and A/V drift over 10
      minutes; fix if > 100 ms.

**Exit:** 10-minute live capture with 0 unexplained stalls; capture fps within
5% of requested; frame age < 100 ms at the scheduler.

### M6 — Live-camera end-to-end testing (M)

- [ ] Test matrix: mock, InSwapper, LivePortrait × 640×360/1280×720 × 1 and
      2 concurrent instances.
- [ ] Verify identity-reference flow in the app (pick image → swap → stop →
      restart with a different image).
- [ ] Verify LivePortrait with several portraits (front, 3/4, glasses,
      low-light) and record failure modes.
- [ ] Error-injection tests: kill a worker mid-run, unplug the camera, deny
      model files, occupy the worker port. Each must produce a UI message and
      a recoverable state.
- [ ] 30-minute soak per engine with memory/CPU sampling; publish results.

**Exit:** all rows pass or have a documented, user-visible limitation.

### M7 — Documentation consistency (S–M)

Work the ledger in §8; move all numbers to the generated status table.

**Exit:** no doc claims OBS is required, no doc says InSwapper weights are
absent, `implementation-guide` lists all registered engines, and the protocol
doc matches the code.

### M8 — Packaging, install, minimum requirements (L)

- [~] Bundle FFmpeg (static build) and resolve it without PATH.
      *Resolved without PATH: capture and discovery use
      `{app}\runtime\ffmpeg\bin\ffmpeg.exe`, then
      `%LOCALAPPDATA%\Moonlight Studio\engines\ffmpeg\bin\ffmpeg.exe`, then
      `PATH`. The `ffmpeg` catalog entry pins the official gyan.dev 9.1
      essentials build and verifies its SHA-256 before extraction.*
- [~] Bundle the Python runtime + site-packages (PyInstaller `--onedir` per
      worker, or one dispatcher) and resolve scripts/resources from the
      install directory, not `Directory.current`.
      *Worker scripts now ship in `{app}\python` and resolve from the installed
      working directory. A portable interpreter installs from the `python-runtime`
      catalog entry, and every worker/probe prefers that managed copy. Models
      creates one `.venv` per engine and pip-installs its `pythonRequirements`
      file, so torch/pedalboard packages no longer need manual setup.*
- [ ] Model policy: bundle the licensed InSwapper weights in the installer
      (529 MiB), verify size/SHA-256 at startup, and include the licence text
      and NOTICE file. Do not ship any weight whose rights are not documented.
      *Superseded in part by the Models manager: optional engines install to
      `%LOCALAPPDATA%\Moonlight Studio\engines` from a manifest
      (`app/assets/models/catalog.json`), with SHA-256 verification and an
      "Install from file" path for licensed/offline bundles. Portable Python,
      FFmpeg, Seed-VC, the face tracker, and InSwapper download from pinned
      upstream URLs; entries may combine several sources. MeanVC2,
      Beatrice 2, LivePortrait, MuseTalk, and Wav2Lip remain vendor/offline
      installs because no compatible public archive exists. The LivePortrait
      and InSwapper engines point their workers at the managed folder.*
- [~] Installer: app, vcam registration, start-menu entry, uninstall.
      *`installer/moonlight-studio.iss` + `installer/build-installer.ps1`
      cover the Flutter release, the Python worker scripts, the x64 camera
      DLL, shortcuts, and an uninstall prompt that offers to delete
      models/settings. The setup and uninstaller compile and sign with ISCC
      6.7.4 and 7.1.1; a clean-VM install and uninstall are still pending.
      The staged Python payload is ~4 MB; runtime/model weights stay
      per-user downloads.*
- [~] Code signing plan for the app, worker bundle, and vcam DLL; document
      SmartScreen behavior for unsigned dev builds.
      *`installer/sign-file.ps1` signs with signtool; `-SelfSign` generates a
      local certificate for testing. A publicly trusted certificate is still
      required before shipping.*
- [ ] First-run hardware probe: CPU model, RAM, GPU, then pick default engine,
      resolution, and FPS caps; write a human-readable report.
      *The Requirements dialog now probes OS/CPU/RAM/disk/GPU; it does not yet
      choose limits.*
- [ ] `docs/hardware-requirements.md`: generated from benchmark data + installer
      size + model disk usage. Include Tier A/B/C and per-engine expectations.
- [ ] Clean-VM install test (Windows 11, no dev tools) and uninstall test.

**Exit:** clean-VM install → live camera → both engines → "Moonlight Studio
Camera" in Chrome, all without a terminal; requirements doc published.

---

## 6. Performance budget

| Path | Target (Tier A) | Minimum (Tier B) | Dev floor (Tier C, this laptop) |
|---|---|---|---|
| Capture → preview passthrough | 30 fps, < 100 ms | 30 fps, < 150 ms | 24 fps, < 200 ms |
| InSwapper | ≥ 5 fps @ 640×360 (stretch 10) | ≥ 2 fps | measured, labelled |
| LivePortrait | ≥ 1 fps @ 512² | "experimental, ≥ 0.5 fps" | measured, labelled |
| Startup to first frame (InSwapper) | < 15 s | < 25 s | < 60 s |
| Startup to first frame (LivePortrait) | < 45 s | < 90 s | < 150 s |

Tier A reference: Windows 11, 16 GB, 6–8 core (i5-1235U / Ryzen 5 5600U class),
Iris Xe / Vega 7. Tier B: 8 GB, 4 core, UHD 620. Tier C: HD 515, 8 GB.

**Optimization order (measure before each):**
1. Remove PNG/base64 (M2) — expected biggest single win.
2. Remove redundant tracker for LivePortrait (M1).
3. Provider policy per model; DirectML thrash investigation (M3).
4. Avoid per-frame session/config churn; ensure sessions are reused.
5. Frame pacing + detection reuse only if profiling says so.
6. Resolution/quality knobs exposed to the user as a "Performance" preset.

**Guardrail:** no performance claim goes into docs or UI without a benchmark
JSON committed under `docs/perf/`.

---

## 7. Camera driver details (summary)

Input (today): FFmpeg + DirectShow, raw BGRA over stdout. The capture layer
probes `-list_options` and opens the closest advertised mode to 640×360@24,
omitting the scale filter when that mode already matches. M5 hardened this;
M8 bundles FFmpeg.

Output (new): user-mode DirectShow source filter + shared memory. No WDK, no
kernel driver, no admin at runtime. Alternatives considered:

| Option | Decision |
|---|---|
| DirectShow filter (own, MIT) | **Chosen** — works with existing consumers, no kernel signing |
| Media Foundation virtual camera | Follow-up if the M4 spike shows MF-only consumers; needs packaged identity/driver work |
| OBS virtual cam | Keep as fallback/control plane only |
| NDI / MJPEG browser source | Diagnostics only; not a camera device |

Security/compat notes: registration works per-user without admin for
development; the installer registers for all users. Antivirus may flag an
unsigned COM DLL (sign it); test Windows 10 and 11; gracefully degrade if
registration is blocked (the app shows a degraded banner and keeps previewing).

---

## 8. Documentation drift ledger

| File | Problem | Fix (M7, some in M0/M1) |
|---|---|---|
| `docs/architecture.md:39` | Says InSwapper weights are not present | State verified weights, local-only, licensing — **done in M1** |
| `docs/architectural-audit.md` P0 row + summary §116–135 | Says "no verified identity face-swap output" | Mark resolved with probe evidence and dates — **done in M1** |
| `docs/implementation-guide.md:109` | Avatar list omits InSwapper | Add it; update pipeline diagram for capability gating — **done in M1** |
| `docs/implementation-guide.md:86` | Says base64 PNG transport | Update after M2 — **done in M2** |
| `docs/implementation-guide.md:64,112` | OBS-only output | Updated in M4: own DirectShow camera is the default, OBS is the fallback |
| `docs/engines.md:8` | InSwapper "weights required" ambiguous | Clarified: licensed weights are local/installer-only, never committed or downloaded |
| `docs/virtual-devices.md:39` | "Path off OBS" not implemented | Replaced with the implemented DirectShow/shared-memory architecture in M4 |
| `docs/engine-evaluation.md` | Old LivePortrait timings (621/95/198) | Replaced with the dated M3 table and `docs/perf/` links |
| `DEPENDENCIES.txt` | Partly stale model inventory | Regenerate from a manifest in M8 |
| `README.md` | Check setup claims against installer flow | Align in M8 |
| `docs/face-swap-model-evaluation.md` | Mostly current; licensing still open | Link to import flow + license gate in M8 |

Preliminary `docs/hardware-requirements.md` and `docs/perf/README.md` now exist;
they are regenerated from benchmark JSON and installer sizes in M8.
`docs/worker-protocol.md` already exists and matches protocol v2.

---

## 9. Testing strategy

- **Unit (Dart):** capability gating, scheduler, health state machine, binary
  codec, metrics, port allocation.
- **Unit (Python):** frame framing, seq/error semantics, dimension reporting,
  provider selection, no-model fake paths for fast CI.
- **Integration (Python, slow):** spawn each real worker, send 5 frames, assert
  dims/seq/latency; marked `slow`, run before milestones.
- **Golden outputs:** fixed input images + hashes for InSwapper and
  LivePortrait; catches silent regressions.
- **App E2E (manual until M6 automation):** `flutter run` with a real camera;
  checklist in `docs/manual-test-live-camera.md`.
- **Soak:** 30 minutes per engine, sample RSS/CPU every 5 s, fail on growth.

---

## 10. Packaging and minimum requirements

Deliverables: installer, portable build (optional), model import flow, first-run
probe, requirements doc. Disk budget must be measured (ONNX Runtime + OpenCV +
NumPy + FFmpeg + models can exceed 1 GB). InSwapper weights are the largest
single item (529 MiB) and the least clear licence.

The minimum-spec analysis happens **after** M8.1–M8.5, using:
- benchmark JSON for Tier A/B/C,
- installer footprint,
- startup time and peak RAM per engine,
- first-run model download/import size.

No minimum spec is published before those measurements exist.

---

## 11. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| DirectShow filter not seen by modern apps | Output path fails | M4 spike first; MF virtual camera fallback; keep OBS fallback |
| Unsigned COM DLL blocked/flagged | Install friction | Sign DLL/installer; document; per-machine registration |
| InSwapper weights are non-commercial / unlicensed | Cannot ship in prod | You will secure distribution rights; document provenance and ship a NOTICE; keep hashes and licence text with the release |
| LivePortrait remains < 1 fps on average laptops | Feature disappoints | Label experimental, cap FPS, ship a Tier B preset, default off on weak hardware |
| Python + models make installer huge | Distribution cost | Optional model-pack component served from our own distribution; measure and document |
| CPU/GPU variance makes "average laptop" ill-defined | Unclear promise | Tiered requirements from measured data |
| Multi-process DirectML contention | Crashes/stalls | Provider policy, single active worker, dynamic ports, health checks |

---

## 12. Decisions (resolved 2026-11-16)

1. **Virtual camera meaning.** Our own camera driver means the **output**
   device: replace OBS Virtual Camera with "Moonlight Studio Camera". Input
   stays the physical webcam capture path.
2. **Driver scope.** A user-mode x64 DirectShow COM filter is approved, with
   one-time elevated registration during install and code signing for
   production. No kernel driver, no Store requirement.
3. **Model licensing.** We will license and bundle the InSwapper weights.
   Provenance, hash, licence text, and NOTICE ship with the release; the
   installer may offer them as an optional signed model-pack component served
   from our own distribution.
4. **Target hardware.** Tier A and Tier B are both first-class: every engine
   gets a preset for each, and `docs/hardware-requirements.md` reports measured
   FPS for both. Tier C (HD 515) remains the dev floor, not a support promise.

Remaining open items (non-blocking, decide during execution):

- Exact direct-show filter base: vendor UnityCapture (MIT) vs a minimal
  in-house filter — decide after the M4.1 spike.
- Whether Windows 10 support is required for v1; it affects filter testing.
- Installer tech: Inno Setup vs WiX — decide in M8 after the vcam registration
  test.
