# Moonlight Studio Implementation Guide

This guide describes what is implemented in the repository today, how the
main runtime pieces fit together, and where to find them. It is intended as
a codebase orientation for engineers and AI coding agents. Treat the source
code as authoritative if another document disagrees.

## What we are building

Moonlight Studio is a local-first, Windows-first desktop application for
turning a webcam and microphone feed into an avatar/voice-effects preview,
with a path to sending that output to other applications. The desktop UI is
written in Flutter/Dart. Real-time capture and lightweight processing run in
the app; heavier or model-backed inference is isolated in Python worker
processes.

The code is organized around replaceable engine interfaces. The studio
pipeline depends on contracts such as `AvatarEngine`, `MotionTracker`, and
`VoiceEngine`, rather than depending directly on a particular model library.
This keeps model integrations optional and lets the app use mock or
non-ML implementations while developing.

## Current runtime flow

```text
Windows camera --FFmpeg--> video frames --\
                                           -> CapturePipeline
Windows microphone -FFmpeg-> audio frames -/       |
                                                    v
                                            StudioSession
                                      /                    \
                         [motion tracker] -> avatar      voice effects
                                      |                    |
                              optional lip sync    virtual-mic provider
                                      |
                             preview stream + virtual camera
```

In more detail:

1. `main.dart` starts the Flutter app inside Riverpod's `ProviderScope`.
2. The studio screen gets device lists from FFmpeg DirectShow discovery.
   The user selects a camera, microphone, avatar image, and effect settings.
3. Starting the studio creates a `CapturePipeline`, starts FFmpeg camera
   and microphone capture, and starts a `StudioSession` with the selected
   registered engines.
4. Video frames go through optional motion tracking (only when the selected
   avatar engine declares a `motionInput` other than `none`), avatar
   processing, and optional lip sync. A bounded latest-frame scheduler keeps
   at most one pending frame and replaces it with fresher captures while
   inference is busy. Replaced frames are counted and shown in the status bar.
   Processed frames go to the preview stream and configured camera provider.
5. Audio frames go through the selected voice engine and then the microphone
   provider. Audio is not gated by video processing.
6. Stopping the studio cancels capture, stops engines, and disposes worker
   processes and streams.

### Important output limitations today

- The selected `mock_avatar` is a passthrough engine; it does not animate an
  image. LivePortrait has exported ONNX models and a frame adapter and has
  produced pose-driven output in smoke tests, but measured inference on the
  tested Intel HD Graphics 515 is far too slow for live use. It is portrait
  reenactment, not identity face swapping.
- The default `MoonlightVirtualCameraProvider` publishes frames through a
  shared-memory ring read by the user-mode DirectShow filter in
  `native/moonlight-vcam/` ("Moonlight Studio Camera"). The filter must be
  registered once (`regsvr32`, no admin for the per-user path); without it the
  pipeline reports a degraded camera state and preview still works.
- `ObsVirtualCameraProvider` remains a fallback: it uses OBS Window Capture for
  video, its `pushFrame` does not transmit pixels, and it only attempts to
  control OBS's virtual camera over obs-websocket.
- `VirtualAudioCableProvider` writes processed PCM through shared-mode WASAPI
  to the active `CABLE Input` playback endpoint; another app selects
  `CABLE Output` as its microphone. VB-CABLE must be installed. The local
  loopback is verified on the development machine with a 440 Hz probe tone;
  selecting `CABLE Output` inside a specific third-party app remains a manual
  check.
- The compositor/watermark is not currently connected to the active
  `StudioSession` frame path.

See [virtual-devices.md](./virtual-devices.md) and
[engine-evaluation.md](./engine-evaluation.md) for setup and model-specific
status.

## Technologies

| Area | Technologies and role |
|---|---|
| Desktop UI | Flutter, Dart, Material, Riverpod 2 |
| Device discovery and capture | FFmpeg subprocesses using Windows DirectShow |
| Model-backed inference | Python workers, ONNX Runtime DirectML or CPU per model (selectable in Effects; `MOONLIGHT_ORT_PROVIDER`/`MOONLIGHT_ORT_MODEL_PROVIDERS`) |
| Worker communication | Protocol v2 binary frames over localhost WebSockets (`[u32 headerLen][JSON header][raw BGRA]`); JSON text for control messages. v1 PNG+base64 remains selectable with `transport: json` |
| Virtual camera | Own x64 DirectShow filter over a named shared-memory ring (default). `obs_virtual_camera` keeps the obs-websocket + Window Capture fallback |
| Microphone output | WASAPI shared-mode render to a VB-CABLE `CABLE Input` endpoint |
| Models and setup | Per-engine Python requirements, separate model weights, helper scripts under `scripts/setup/` |
| Tests | Flutter unit/widget tests under `app/test/`; Python worker tests under `python/tests/` |

The Flutter package dependencies are declared in [app/pubspec.yaml](../app/pubspec.yaml).
The shared Python runtime requirements are in
[python/requirements/base.txt](../python/requirements/base.txt); AI engines
have separate requirements files in that directory. The ONNX helper prefers
DirectML on Windows and retries on CPU if DirectML initialization or inference
fails.

The **Models** tab is manifest-driven from
[app/assets/models/catalog.json](../app/assets/models/catalog.json) and installs
under `%LOCALAPPDATA%\Moonlight Studio\engines\<id>`. For each engine
environment it prefers a compatible system Python (3.10–3.12), then the
portable 3.11 runtime, then a runtime bundled beside the app. Wav2Lip and
MuseTalk stay on 3.10–3.11 because their pinned packages do not build on 3.12.

## Engine boundaries and current registrations

`app/lib/domain/interfaces/` defines the engine and device-provider
contracts. `EngineRegistry` stores implementations by id, and
`app/lib/app/bootstrap.dart` is the central registration point.

The implementations currently registered at startup are:

| Role | Registered implementations | Notes |
|---|---|---|
| Motion tracking | `onnx_face_tracker`, `mock_motion` | Started only when the selected avatar declares a non-`none` `motionInput`; warm-up runs at startup. Mock is for pipeline plumbing |
| Avatar | `mock_avatar`, `inswapper_onnx`, `liveportrait` | Mock passes frames through; InSwapper swaps the largest face using a local identity image; LivePortrait delegates to a Python worker |
| Lip sync | `mock_lipsync`, `musetalk`, `wav2lip` | Optional stage; model-backed paths require setup and validation |
| Voice | `passthrough`, `realtime_effects`, `seed_vc`, `meanvc2`, `beatrice` | DSP effects run in Dart; Seed-VC and MeanVC2 are fetched by the Models tab. Beatrice 2 is downloaded from the vendor by the Models tab. No weights ship inside the setup. Only one voice engine runs at a time |
| Virtual camera | `moonlight_studio_camera`, `obs_virtual_camera` | Default is our DirectShow filter over shared memory; OBS remains the Window Capture + obs-websocket fallback |
| Virtual microphone | `virtual_audio_cable` | Writes processed PCM to a VB-CABLE `CABLE Input` endpoint via WASAPI; requires VB-CABLE |

To add an implementation, implement the relevant interface, register it in
`app/lib/app/bootstrap.dart`, and add or update tests. Avoid adding
engine-specific branching to UI or pipeline code.

## Configuration and status of defaults

`PipelineConfig` describes engine ids and per-engine settings. The current
Riverpod provider initializes it with
`PipelineConfig.developmentDefault()` from Dart code. That development
default selects:

- `onnx_face_tracker` (selected, but not started while the avatar declares
  `motionInput: none`)
- `mock_avatar`
- no lip-sync engine
- `realtime_effects` with its default `none` effect
- `moonlight_studio_camera` (DirectShow filter over shared memory) and
  `virtual_audio_cable`

`config/default.yaml` is present as a configuration example, but it is not
currently loaded by the app. It selects `liveportrait`, which is not the
same as the active development default. Do not assume changing that YAML
file changes the running app.

The ONNX motion tracker requires FFmpeg and its Python runtime/model setup.
It is started only for avatar engines that declare `motionInput: landmarks`
(or `headPose`); the mock and the two real avatar engines declare `none`.
When started, it runs one throwaway warm-up inference during startup so the
DirectML-to-CPU provider fallback is not paid on the first live frame. The
mock tracker is available for a model-free pipeline. The selected mock avatar
means the current default pipeline is not yet an end-to-end AI avatar
animation experience.

## Repository structure

```text
moonlight-studio/
├── app/                         Flutter desktop application
│   ├── lib/
│   │   ├── app/                 App widget, theme, engine bootstrap
│   │   ├── core/                Shared errors, logging, lifecycle, performance
│   │   ├── domain/
│   │   │   ├── interfaces/      Engine and provider contracts
│   │   │   ├── models/          Frames, motion, avatars, configs
│   │   │   ├── pipeline/        Pipeline config and StudioSession lifecycle
│   │   │   └── services/        Registry, compositor, frame codec
│   │   ├── engines/             Concrete avatar, motion, voice, lip-sync adapters
│   │   ├── features/            Studio UI and feature-specific screens
│   │   └── infrastructure/
│   │       ├── audio/           FFmpeg microphone discovery and capture
│   │       ├── camera/          FFmpeg camera discovery and capture
│   │       ├── ipc/             Python worker WebSocket client
│   │       ├── process/         Python worker process lifecycle
│   │       ├── virtual_camera/  DirectShow shared-memory writer, OBS fallback
│   │       └── virtual_microphone/
│   ├── test/                    Flutter unit and widget tests
│   └── pubspec.yaml             Dart/Flutter dependencies and assets
├── python/
│   ├── common/                  Shared ONNX, protocol, and runtime helpers
│   ├── requirements/            Base plus per-engine dependency lists
│   ├── tests/                   Python worker and ONNX tests
│   └── workers/                 Isolated workers for motion, avatar, lip sync, voice
├── models/                      Local model weights; large files are not app source
├── config/                      YAML configuration example(s)
├── scripts/
│   ├── setup/                   Model downloads and ONNX export helpers
│   ├── development/             Development helpers
│   └── packaging/               Packaging helpers
├── tests/                       Repository-level test area, organized by layer
├── docs/                        Architecture, setup, engine, and implementation docs
├── DEPENDENCIES.txt             Dependency/model installation tracking
└── README.md                    Project overview and first-run instructions
```

The Python worker directories can also contain vendored upstream model
repositories. Those are third-party implementation sources, not Moonlight
Studio's shared runtime code. Model checkpoints are separate from source and
may have their own licensing and download requirements.

## Development and verification

For the Windows desktop app, install Flutter and FFmpeg, then from the
repository root:

```powershell
cd app
flutter pub get
flutter run -d windows
flutter test
```

The Windows platform runner may need to be generated once with
`flutter create --platforms=windows .` if it is absent. Model-backed Python
engines require their own dependencies and weights; they are not required
for Flutter UI or mock-engine tests. See [development.md](./development.md)
for worker setup and [DEPENDENCIES.txt](../DEPENDENCIES.txt) for recorded
environment/model state.

## Further reading

- [architecture.md](./architecture.md) — layers and data flow
- [engines.md](./engines.md) — engine concepts and model caveats
- [adding-an-engine.md](./adding-an-engine.md) — engine extension workflow
- [development.md](./development.md) — running and testing
- [virtual-devices.md](./virtual-devices.md) — camera/microphone output devices
- [engine-evaluation.md](./engine-evaluation.md) — model readiness and constraints
