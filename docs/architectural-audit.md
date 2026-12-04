# Moonlight Studio Architectural Audit

**Scope:** Static review of the Flutter/Dart app, Python workers, runtime
configuration, model inventory, device adapters, tests, and directly related
documentation. This is an implementation audit, not a claim that hardware
was tested. Findings are ordered by user impact and implementation priority.

## Current end-to-end status

- The application has a Flutter/Riverpod UI, FFmpeg camera/microphone
  capture, a modular engine registry, and a `StudioSession` that routes
  video and audio through selected engines.
- The default runtime uses ONNX face tracking, a passthrough mock avatar,
  no lip-sync, Dart DSP voice effects, the Moonlight Studio Camera, and
  VB-CABLE output. The YAML in `config/default.yaml` is not currently loaded
  by the app.
- An InSwapper-compatible ONNX face-swap adapter and worker are now wired
  into the avatar-engine registry and Effects panel. The checkout has no
  compatible swap or identity-recognition weights, and the worker has not
  completed real model inference; face swapping is therefore not yet
  operational in this installation. LivePortrait remains a separate
  experimental portrait reenactment engine and is not face swapping.
- Moonlight now publishes frames to its own user-mode DirectShow filter
  (`native/moonlight-vcam/`) through a named shared-memory ring; the device is
  selectable as "Moonlight Studio Camera". Verified through ffmpeg's
  DirectShow graph; Chrome/Zoom/Discord enumeration is still manual. OBS
  remains an optional fallback that receives video only via Window Capture and
  is controlled over obs-websocket.
- The WASAPI provider renders audio to VB-CABLE's `CABLE Input`; it relies on
  the installed VB-CABLE driver, and the calling application must use
  `CABLE Output`. The local loopback is verified with a probe tone; selecting
  `CABLE Output` in a specific third-party app is still a manual check.
- Seed-VC is integrated as the separately selectable `seed_vc` engine backed
  by `python/workers/voice_worker/`, and DSP effects remain in-process. The
  Seed-VC path has not been run end-to-end on this machine because it needs a
  CUDA/MPS host, the external GPL-3.0 checkout, and model weights; when that
  environment is missing the engine reports a degraded reason and microphone
  passthrough continues.

## Findings and smallest reasonable corrections

| Priority | Finding and evidence | Smallest reasonable correction |
|---|---|---|
| P0 — resolved at worker level (2026-11-16) | **Identity face-swap output is now verified outside the UI.** The app registers `InSwapperEngine`, accepts local compatible swap/recognition ONNX paths, prepares an identity reference, detects the largest camera face, swaps only that face, and keeps the background via the worker's paste-back stage. Motion tracking is skipped for this mode. Licensed weights were supplied locally (not committed) and real inference produced output PNGs (see `artifacts/probes/faceswap_probe_out.png`): 8 consecutive frames measured **13.06–13.93 s** (p50 13.68 s), confirming a steady compute cost rather than warm-up. | Remaining: confirm the same output through the Studio UI on a live camera, then decide whether InSwapper is shippable at this FPS or needs the M2/M3 optimizations. Keep LivePortrait separate. |
| P0 — addressed in code (2026-11-18) | **Moonlight-owned virtual camera implemented.** `MoonlightVirtualCameraProvider` writes BGRA frames through FFI into `Local\MoonlightStudioCamera`; the x64 DirectShow filter `native/moonlight-vcam/` exposes "Moonlight Studio Camera" and handles format conversion and pacing. Registration works per-user without admin. A Dart-written test pattern was captured by ffmpeg with correct colour order at 640×480 and 1280×720. | Remaining: enumerate and capture in Chrome, Zoom, and Discord on Windows 11, sign the DLL, and add the installer step (M8). OBS is now the documented fallback. |
| P1 — resolved | **Voice-effects choices did not match DSP capabilities.** The UI previously exposed ambience keys that the engine silently mapped to `none`. | The engine now implements `rain`, `crowd`, and `wind` as synthesised ambience beds, the UI shares one label map with the engine's supported names, and invalid configured effect names fail explicitly. Configuration and ambience tests cover all values. |
| P1 — addressed | **LivePortrait UI/status text contradicted current evidence.** Metadata and UI implied animation was unavailable because ONNX was missing, while inventory and smoke-test notes say the graphs and adapter exist. | The engine/UI now identify it as experimental portrait animation and explicitly distinguish it from face swapping. Recorded performance remains too slow for real-time use on the tested hardware. |
| P1 | **Configuration and docs disagree with runtime.** `PipelineConfig.developmentDefault()` selects `mock_avatar`, while `config/default.yaml` selects `liveportrait`; no YAML loader is on the active path. `PipelineConfig.copyWith()` also does not expose changes to either virtual-device provider. `docs/development.md` describes a `SimpleAvatarEngine` flow not present in the registry. | Keep one explicit source of active defaults, expose supported provider selection deliberately, and update YAML/docs only when they are actually wired. |
| P1 — addressed | **Selected providers could be absent without an early validation error.** `StudioSession.start()` previously checked motion/avatar/voice registration but not configured virtual camera/microphone IDs. | Startup now checks every configured component ID and names missing components. A regression test passes. |
| P1 — addressed | **Cleanup errors were hidden.** `StudioSession._teardownEngines()` previously discarded stop/dispose failures. | Teardown now attempts every component, resets references, then raises an aggregate `StateError`; startup preserves its original failure and adds cleanup failure details. A test verifies later device providers are still disposed after an avatar disposal error. |
| P1 — addressed in part | **Worker startup was not consistently checked.** `WorkerManager.start()` returned after spawning a process; IPC connection alone proved only that a socket accepted connections. | Engine initialization now waits for worker stdout `READY` and fails on `DEGRADED`, `FATAL`, unexpected exit, or timeout. Parser tests cover lifecycle states. This is a startup gate, not a universal model-ready guarantee: LivePortrait loads avatar-specific state during `prepareAvatar`, and every model still needs an inference smoke test. MuseTalk, Wav2Lip, and the placeholder Seed-VC voice worker report degraded because their runtime paths are incomplete. |
| P1 — addressed in part | **Frame scheduling previously dropped all frames while busy.** `CapturePipeline.start()` initially used a boolean gate; it has now been replaced by a one-frame latest-pending scheduler with a dropped-replacement counter shown in the UI. | Scheduler tests pass. Session run-generation checks prevent late inference results from being published after stop. Sequence IDs are not propagated through the whole pipeline, and stopping can wait for an active inference to finish. |
| P1 | **Audio callbacks have no explicit in-flight/backpressure policy.** `CapturePipeline` sends each audio chunk to the async `processAudioFrame()` callback. This is currently cheap for Dart DSP but would permit overlapping asynchronous work if a slow conversion engine is added. The output cable itself bounds its queue to about 250 ms and drops stale samples. | Before adding inference, define a bounded chunk scheduler and underrun/overrun metrics; preserve the current low-latency DSP path and test audio continuity. |
| P1 — addressed in code; live validation pending | **Seed-VC is now an app feature with an external runtime.** The `seed_vc` engine and `python/workers/voice_worker/` drive upstream realtime inference; missing checkout, weights, reference audio, CUDA/MPS, or a crashed worker degrade to microphone passthrough without stopping video. | Remaining: run end-to-end conversion on a CUDA/MPS host, measure latency/quality, and document the supported upstream revision. Keep DSP as the dependency-free default and Seed-VC GPL-3.0 code out of the distributed bundle. |
| P1 | **Lip-sync adapters are registered but not operational.** MuseTalk returns an explicit not-implemented error; Wav2Lip loads a checkpoint if available but its streaming face-crop/mel preprocessing raises `NotImplementedError`. UI hints also identify these paths as unavailable. | Keep unavailable engines visibly disabled or clearly labeled. Implement and test each real stream path only when required models and supported runtime are available. |
| P2 | **Video transport cost is unmeasured.** `OnnxMotionTracker` and `LivePortraitEngine` encode frames as PNG then Base64 over JSON WebSockets. Python decodes the image; LivePortrait returns Base64 PNG. No timing isolates encoding, transport, decoding, inference, or compositing. | Instrument each segment first. Change to binary WebSocket or shared memory only if measurements show a material bottleneck; retain the WebSocket control channel. |
| P2 — addressed in part | **Metrics cover only part of pipeline diagnostics.** `MetricsCollector` reports processed FPS, capture-to-record latency, CPU, memory, and cumulative dropped video frames. CPU/RAM now come from `GetSystemTimes`/`GlobalMemoryStatusEx` via kernel32 FFI instead of `wmic`. Capture/output FPS, stage timings, provider identity, queue depth, and audio buffer health remain absent. | Dropped frames are visible in the status bar, the metrics FFI has a fallback to "N/A", and metric tests pass. Add remaining low-volume aggregate metrics. |
| P2 — addressed in part | **Documentation/model inventory was internally inconsistent.** Evaluation/development/architecture docs contained stale LivePortrait, runtime-flow, and configuration claims. | Updated engine, development, model-evaluation, and architecture docs to match the inventory and current runtime. Other historical documentation should still be reviewed as those modules change. |
| P2 | **Tests do not verify real end-to-end outputs.** Dart tests mostly use mock engines; Python tests cover landmark/pose helpers. There are no automated identity-swap, actual model-load/inference, OBS publication, or independent VB-CABLE consumer tests. The documented independent-device checks remain unverified. | Add deterministic unit tests for selection, provider errors, scheduling, worker readiness, and audio chunk handling. Maintain separately documented Windows model/device integration tests; do not make downloads prerequisites for unit tests. |

## Risks and dependencies

- A production Windows virtual camera may require a native component/driver,
  administrator installation, and signing. Windows Media Foundation's
  software virtual-camera API starts at build 22000 and does not by itself
  address the existing Windows 10 target.
- A virtual microphone endpoint similarly requires a driver or external
  virtual cable. WASAPI render-to-cable is a bridge, not a newly created
  microphone device.
- Candidate face-swap model code, checkpoints, face-recognition models,
  detectors, and restorers can have distinct licenses and runtime constraints.
  None should be adopted based solely on repository license or model size.
- The isolated Seed-VC dependency installation stalled on a SciPy wheel;
  no Seed-VC weights or inference benchmark are available. Its archived
  upstream license and model-weight terms require separate review.
- LivePortrait verified output proves the animation path can run, not that it
  is suitable for live use. Recorded target-machine times are far outside
  real-time requirements.

## Recommended implementation sequence

1. Reconcile runtime/config/docs and fix the voice-effect selection mismatch.
2. Make session/provider/worker failures and readiness explicit; add tests.
3. Measure video/audio stages and improve the frame scheduler based on those
   measurements.
4. Research and benchmark candidate identity models on CPU and DirectML before
   selecting an engine or claiming support.
5. Select a legitimate native Windows virtual-camera and virtual-audio
   distribution path; implement and validate each with independent consumers.
6. Evaluate Seed-VC separately without replacing the existing DSP engine.

No native camera, Seed-VC inference, or independent virtual-device
verification was performed as part of this audit. Face-swap inference was
verified later, at the worker level, on 2026-11-16 (see the P0 row).

## Follow-up changes in this audit session

- Replaced the root `AGENT.md` with repository-specific instructions and
  checked its runtime/configuration and command descriptions against source.
- Fixed the Effects panel choices to match the DSP engine's supported effect
  names, and made unsupported configured effects raise an explicit error
  instead of silently selecting clean audio.
- Updated LivePortrait's name/capabilities and UI warning to describe the
  implemented but experimental portrait-animation path and its poor
  real-time performance, without implying identity face swapping.
- `StudioSession.start()` now checks all configured engine and provider IDs
  and names missing components in its startup error; mock providers were
  added to the session tests and the regression test passes.
- Replaced the drop-while-busy video gate with a bounded latest-pending
  scheduler; replacing an already pending frame increments a dropped-frame
  counter. The status bar now displays the cumulative dropped-frame count.
- `StudioSession` now invalidates in-flight work when a run stops and avoids
  sending late video/audio output to virtual providers. Teardown attempts all
  stop/dispose steps, then surfaces collected failures; failed startup keeps
  its original exception and includes any cleanup failure.
- Updated `docs/architecture.md` to describe latest-pending scheduling,
  dropped-frame diagnostics, and stop behavior.
- Worker-backed engine initialization now waits for a parsed `READY` state;
  degraded/incomplete worker paths fail startup instead of appearing usable.
  Worker stdout parsing is line-based, fatal stderr lines set error state,
  and status-transition parser tests cover ready/degraded/fatal states.
  Terminal worker states cannot be revived by late stdout; stopping startup
  fails the readiness gate promptly. Forced termination is limited to timeout
  fallback, and other stop failures propagate.
- Added an InSwapper-compatible ONNX frame transform and local worker. The
  source image is used as the identity reference; only the largest detected
  camera face is transformed. The Effects panel selects local swap and
  recognition ONNX files; no weights are downloaded automatically. **Update
  2026-11-16:** licensed weights are now present locally (ignored by git) and
  worker-level inference produced real swapped output at 13.06–13.93 s/frame
  (p50 13.68 s over 8 frames); see `docs/perf/2026-11-16-hd515.json`.
- Focused Flutter tests passed (20 tests across session, face-swap selection,
  worker status parsing, scheduling, metrics, and voice effects). The two
  focused Python face-swap worker tests and Python syntax compilation passed.
  Scoped Dart analysis reported no issues. A startup probe initialized the
  bundled detector/landmark sessions and, once weights were present, completed
  real swap inference.
- Reconciled the directly related engine, development, architecture, and
  model-evaluation documentation with the implementation and its remaining
  model/license caveats.

The remaining findings above are open; in particular, this follow-up does
not provide native virtual devices, Seed-VC, or independent hardware
verification. Face-swap inference itself is now verified at the worker level,
but the live-camera Studio path is still awaiting manual verification.
