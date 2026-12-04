# Moonlight Studio — Agent Instructions

## Product and scope

Moonlight Studio is a Windows-first, local-first Flutter desktop app for
transforming live webcam video and microphone audio for calls and streaming.
The product goal includes identity face transformation, portrait animation,
voice effects/conversion, and output usable by other Windows applications.
Treat these as goals, not proof that a feature is implemented. Do not add
mandatory cloud inference, media uploads, or external API dependencies.

The current app is a prototype with partial end-to-end paths:

- The UI is Flutter/Dart with Riverpod. The domain models, engine interfaces,
  registry, `PipelineConfig`, and `StudioSession` live under `app/lib/`.
- `buildEngineRegistry()` in `app/lib/app/bootstrap.dart` registers ONNX and
  mock motion trackers; mock and LivePortrait avatar engines; mock, MuseTalk,
  and Wav2Lip lip-sync engines; mock and in-process DSP voice engines; an OBS
  virtual-camera controller; and a VB-CABLE/WASAPI virtual-microphone
  provider. There is no registered identity face-swap engine and no Seed-VC
  engine. Verify registration before describing a feature as selectable.
- `PipelineConfig.developmentDefault()` is the runtime default: ONNX face
  tracking, passthrough `mock_avatar`, no lip-sync, DSP `realtime_effects`,
  OBS camera control, and VB-CABLE audio output. `config/default.yaml` is an
  example and is not loaded by the current app runtime.
- The video path is capture → motion tracker → avatar engine → optional
  lip-sync → preview and camera provider. `CapturePipeline` drops a video
  frame while the previous frame is being processed; it does not maintain a
  latest-frame-wins queue. The compositor is not connected to this path.
- LivePortrait is portrait reenactment/animation, not identity face swapping.
  Its exported ONNX path has produced output in recorded smoke tests, but on
  Intel HD Graphics 515 initialization and per-frame processing took tens to
  hundreds of seconds. It is not a usable real-time engine on that hardware.
  Consult `DEPENDENCIES.txt` for recorded measurements and weight status.
- `ObsVirtualCameraProvider` controls OBS over obs-websocket. It does not
  publish frames: another user setup must add Moonlight's window as an OBS
  Window Capture source and use OBS's own virtual camera. OBS is not a
  Moonlight-owned camera device.
- `VirtualAudioCableProvider` writes processed PCM through WASAPI to the
  active VB-CABLE `CABLE Input` render endpoint. Another app must choose
  `CABLE Output` as its microphone. VB-CABLE must be installed, and delivery
  to another app has not been verified on a real device.
- `RealtimeVoiceEffectEngine` is an in-process Dart DSP engine. The
  registered mock voice engine is for development. The Python voice worker
  is not registered and currently passes audio through; it is not Seed-VC.
- MuseTalk and Wav2Lip are registered adapters but their streaming inference
  paths are incomplete. Do not confuse registration or downloaded files
  with working, real-time inference.
- Python workers run separately and communicate over loopback WebSockets
  using JSON messages; frame/audio payloads currently use Base64. The shared
  ONNX helper prefers DirectML on Windows and CPU otherwise, with logged
  CPU retry on DirectML session initialization or inference failure. This
  does not establish that each model works on DirectML.
- Model files are managed by setup scripts and local worker directories.
  Check `DEPENDENCIES.txt` for exact current inventory; update it whenever
  installing a dependency or downloading a model/weight. Do not download
  large weights at app startup or without telling the user.

## Architecture and responsibilities

- **Presentation:** `app/lib/features/` contains Flutter screens and UI
  state. Keep expensive work and blocking I/O off the UI thread.
- **Session/domain:** `app/lib/domain/` contains engine-independent models,
  contracts, registry, pipeline configuration, and `StudioSession`.
  `StudioSession` initializes and tears down selected components and routes
  captured frames/audio; inspect it before changing pipeline behavior.
- **Capture/infrastructure:** `app/lib/infrastructure/` contains FFmpeg
  DirectShow camera/microphone capture, capture orchestration, process/IPC
  helpers, and OS-specific virtual-device adapters.
- **Engines:** `app/lib/engines/` implements motion tracking, avatar
  processing, lip-sync, and voice contracts. Do not conflate tracking,
  identity transformation, portrait reenactment, and lip-sync.
- **Python workers:** `python/workers/` contains separate processes;
  `python/common/` contains protocol, runtime, and ONNX helpers.
  `WorkerManager` waits for log-derived `READY` and rejects `DEGRADED` or
  fatal startup states; process start or socket connection alone does not
  prove model readiness. Lazy per-avatar/model preparation and actual
  inference still require their own success checks.
- **Inference:** Base Python requirements use WebSockets, NumPy, and
  ONNX Runtime (DirectML on Windows; CPU ONNX Runtime on other platforms).
  Some vendored model code imports PyTorch and has separate dependencies.
  Keep export/model-specific environments isolated when dependency pins
  conflict.
- **Configuration:** `PipelineConfig.developmentDefault()` currently drives
  the app. Do not edit `config/default.yaml` and assume runtime behavior
  changes; trace the actual config loading path first.
- **Model management:** download/setup scripts are explicit, not app-startup
  operations. Record package versions, checkpoint names, destinations, and
  verified/pending status in `DEPENDENCIES.txt`.
- **Diagnostics:** expose failures and readiness clearly. Do not flood logs
  per frame/chunk; prefer aggregate timing, dropped-frame, buffer, worker,
  model, and provider status.

## Product terminology and transformation architecture

Keep these capabilities separate:

- **Identity face swapping:** transfers a reference identity onto a target
  face while retaining target pose/expression. No such engine is currently
  registered.
- **Portrait animation/reenactment:** animates a prepared portrait/avatar
  using driving motion. LivePortrait belongs here.
- **Motion tracking:** detects facial geometry/pose/expression; it does not
  change identity.

Before adding an identity engine, inspect `AvatarEngine`, `MotionTracker`,
the registry, session flow, and available model implementations. Add a
dedicated small contract only if existing interfaces cannot express the
capability. Keep engines replaceable and mocks visibly development-only.
Research model, code, and dependency licenses independently; a repository
license does not automatically cover downloaded weights or recognition
models. Do not select or claim a model based on download size or provider
availability alone.

## Mandatory engineering principles

1. Inspect relevant source, tests, documentation, and staged/unstaged changes
   before editing. Preserve unrelated work.
2. Prefer small, complete changes in existing patterns. Avoid wholesale
   rewrites, duplicate registries/services, speculative frameworks, and
   unrelated edits.
3. Keep hardware/OS-specific code in infrastructure adapters; keep video
   and audio processing independently operable.
4. Preserve working DSP effects. Do not reintroduce RVC. Seed-VC is not
   integrated; do not claim CPU real-time performance without a benchmark.
5. Keep video queues bounded and prioritize fresh frames. Do not let latency
   grow without bound or apply stale output to a newer frame.
6. Do not block Flutter UI or audio capture on slow inference. Make dropped
   frames, slow processing, and audio underruns/overruns observable.
7. Never present mocks, no-op providers, or passthrough workers as production
   transformations or devices.
8. Do not silently hide exceptions or switch inference providers. Any
   configured DirectML-to-CPU fallback must report the failed provider,
   active provider, and reason.
9. Keep worker IPC loopback-only; validate messages and paths. Keep captured
   media local; do not add remote processing or media telemetry.
10. Do not introduce model downloads or dependency installation without
    informing the user and updating `DEPENDENCIES.txt`.
11. Review licensing and distribution restrictions for model code, weights,
    and third-party runtime components before adoption.
12. Add/update tests for code changes and directly related documentation.
    Run the smallest relevant checks; report tests and device checks honestly.
13. Explain and ask the user before major architecture choices with material
    driver, signing, licensing, installation, or compatibility consequences.
14. Never claim an integration works without verifying real output.

## Windows device constraints

- OBS control is not a native Moonlight virtual camera. A provider's
  `pushFrame()` must deliver pixels to the advertised device, not return
  success without publishing them.
- Windows Media Foundation's software virtual-camera API starts at Windows
  build 22000; do not assume it solves Windows 10. A system-wide camera may
  require a native component/driver, deployment, and signing.
- Writing PCM to a render endpoint is not itself a microphone device. The
  current provider depends on an installed VB-CABLE driver and a separate
  app selecting its `CABLE Output` endpoint.
- Do not download, run, or distribute untrusted or unsigned drivers. Document
  publisher, license, signature, elevation, install/removal, and supported
  Windows versions for any external device component.
- Do not report a device ready until Windows enumerates it and an independent
  application receives video/audio. Unit tests cannot substitute for this.

## Repository commands

Run Flutter commands from `app/`:

```powershell
flutter pub get
flutter run -d windows
flutter test
dart format --set-exit-if-changed lib test
dart analyze
flutter build windows
```

The Windows app runner exists under `app/windows/`; building requires the
Flutter Windows desktop toolchain and Visual Studio C++ build tools.

Run Python commands from the repository root using the existing `.venv`:

```powershell
.\.venv\Scripts\python.exe -m pip install -r python\requirements\base.txt
.\.venv\Scripts\python.exe -m unittest discover -s python\tests -p "test_*.py"
.\.venv\Scripts\python.exe -m compileall -q python
.\.venv\Scripts\python.exe python\workers\motion_worker\main.py --port 8800
.\.venv\Scripts\python.exe python\workers\liveportrait_worker\main.py --port 8801
```

The Python test directory currently contains motion-worker and LivePortrait
ONNX tests. Worker/model requirements differ; inspect the specific
`python/requirements/` file and setup script before installing. LivePortrait
ONNX export uses a separate Python 3.10 environment and
`python/requirements/liveportrait_export.txt`, not the app `.venv`.

Before finishing, run relevant tests/analyzers and report any skipped or
incomplete runs. Record hardware/device checks separately from software
tests, and ask the user to confirm the implementation before treating a
substantial implementation task as finalized.
