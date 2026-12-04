# Architecture

Moonlight Studio is a Flutter desktop app (Windows-first) with a modular
Python AI backend, built around one non-negotiable rule:

> **No AI model is a hard dependency of the application architecture.**

## Layers

```
lib/
├── app/            # theme, bootstrap (engine registration), root widget
├── core/           # errors, logging, lifecycle, performance, DI
├── domain/         # models, interfaces, pipeline, services — pure Dart,
│                   # no dart:io, no Flutter widgets, no engine-specific code
├── infrastructure/ # camera, audio, virtual devices, IPC, process mgmt
├── engines/        # concrete engine adapters (mock/liveportrait/...)
└── features/       # UI screens (studio, avatars, audio, settings, diagnostics)
```

`domain/` only knows about interfaces (`AvatarEngine`, `LipSyncEngine`,
`VoiceEngine`, `MotionTracker`, `VirtualCameraProvider`,
`VirtualMicrophoneProvider`) and engine-independent models (`VideoFrame`,
`AudioFrame`, `MotionData`, `Avatar`). `engines/` implements those
interfaces. Nothing outside `engines/<category>/<name>/` may reference a
concrete engine class or check `if (id == 'liveportrait')`.

## Frame pipeline (video)

```
Camera Capture → [Motion Tracking] → Avatar / Identity Transform → [Lip Sync] → Preview
                                                                              → Provider
```

`StudioSession` starts the motion tracker only when the selected avatar
engine's `AvatarEngineCapabilities.motionInput` is not `MotionInput.none`.
InSwapper, LivePortrait, and the mock all declare `none` because they derive
what they need from the camera frame themselves; starting a second face
analysis worker for them only added startup cost. When a tracker is used, its
`warmUp()` runs during startup so the one-time DirectML-to-CPU provider
fallback is never paid on a live frame.

Face-swap mode uses the selected identity image and transforms only the
largest face in the camera frame, preserving the frame background. The
InSwapper-compatible adapter and local weights have been exercised at the
worker level on the development machine (13.1-13.9 s/frame); end-to-end
verification through the Studio UI is the pending manual test. The
compositor/watermark is not connected. The default output is
`MoonlightVirtualCameraProvider`, which writes frames through Dart FFI into a
named shared-memory ring read by our own user-mode DirectShow filter
(`native/moonlight-vcam/`), exposed to other apps as "Moonlight Studio Camera".
`ObsVirtualCameraProvider` remains as a fallback: its `pushFrame()` is a no-op,
OBS receives video only through a user-configured Window Capture of Moonlight,
and the provider controls OBS's own virtual-camera start/stop over
obs-websocket. The default avatar engine is a passthrough mock; LivePortrait is
experimental portrait reenactment, not identity face swapping, and is far
slower than real time on tested hardware.

`CapturePipeline` bounds video work with a latest-frame scheduler: while one
frame is processing, at most one newer frame is retained and replaced by
fresher captures. Replacements increment a dropped-frame count shown in the
studio status bar. Stopping capture clears the pending frame and waits for
the current inference to finish before tearing down its engines; on very
slow engines this can delay Stop.

### Camera capture command line

Capture is FFmpeg's DirectShow input piped as raw BGRA on stdout:

```
ffmpeg -hide_banner -loglevel error -probesize 32 -analyzeduration 0 \
       -f dshow -rtbufsize 100M \
       -video_size <native mode> -framerate <native fps> \
       [-pixel_format <native pix_fmt>] -i video=<device> \
       [-vf scale=640:360] -pix_fmt bgra -f rawvideo pipe:1
```

At startup `FfmpegCameraFormats` runs `-list_options` and the pipeline opens
the closest advertised mode to 640×360@24. The scale filter is omitted when
that mode is already 640×360, so the common case pays no scaling cost. When
FFmpeg prints `real-time buffer ... too full`, the capture layer counts it and
raises a persistent degraded banner (cleared after ten quiet seconds) instead
of dropping frames silently; capture fps, frame age, queue depth, and overrun
count are in the status bar. An in-process Media Foundation backend is not
justified yet: FFmpeg sustained the DirectShow source at ~25–30 fps on the
development laptop, and the slow stages are inference, not capture.

## Audio pipeline

```
Microphone → FFmpeg Audio Capture → Voice Engine → WASAPI render endpoint
                                                    (VB-CABLE `CABLE Input`)
```

The current capture callback does not gate asynchronous audio processing.
The default DSP engine runs in Dart; the virtual microphone provider writes
to an installed VB-CABLE render endpoint. It does not create a system
microphone device, and independent-app delivery has not been verified.

## Engine swap sequence

```
Stop old engine → Release resources → Initialize new engine → Reconnect pipeline
```

Engines are initialized fresh on every Start and torn down on every Stop
(see `StudioSession.start`/`stop`) — changing a setting in the Effects
panel and pressing Start again always picks it up. There's no separate
"swap engine mid-run" path; stopping and restarting is simple, correct,
and fast enough that it doesn't need one.

## Python workers

Heavy/GPU-bound engines (LivePortrait, MuseTalk, Wav2Lip) run as separate
Python processes, managed by `WorkerManager` and spoken to over a
localhost-only WebSocket (`WorkerIpcClient`). Video uses protocol v2: one
binary message per frame, `[u32 headerLen][JSON header][raw BGRA payload]`,
so no PNG encode or base64 expansion happens on the UI isolate. Small control
and result messages remain JSON text, and the v1 PNG+base64 envelope still
works behind the `transport: json` engine setting. The full contract is
`docs/worker-protocol.md`; the code is `python/common/protocol/` and
`app/lib/infrastructure/ipc/`. Workers never import anything Flutter-related
and never open a socket beyond `127.0.0.1`.

### Provider policy

ONNX sessions do not assume DirectML is always faster. `python/common/onnx_session.py`
reads `MOONLIGHT_ORT_PROVIDER` (`auto`/`dml`/`cpu`) and an optional per-model
JSON map (`MOONLIGHT_ORT_MODEL_PROVIDERS`, for example
`{"spade_generator": "cpu"}`). The app writes those from each engine's
`onnxProvider`/`onnxModelProviders` settings when spawning a worker, so the
choice is visible in Effects and takes effect on the next Start. The default
is `auto` (DirectML, CPU fallback). Explicit `dml` fails loudly if DirectML is
unavailable instead of silently running somewhere else.

### Frame pacing

`StudioSession` enforces a per-engine frame cap
(`frameRateCap`, defaulting to `AvatarEngineCapabilities.recommendedFps`) before
tracking or inference. A frame that arrives too early is counted as a dropped
frame and discarded, so the scheduler always works on the freshest capture
instead of queueing. Caps at or above 30 fps are treated as uncapped because
the capture path itself runs at 24-30 fps. Current defaults: InSwapper 15 fps,
LivePortrait 2 fps, mock/other avatar engines 30 (uncapped).

## Model management

The Models tab owns runtime and model downloads. Runtimes and weights install
under `%LOCALAPPDATA%\Moonlight Studio\engines\<model-id>` (portable Python,
FFmpeg, Seed-VC, the face tracker, InSwapper, and others as catalog URLs are
published), keyed by `app/assets/models/catalog.json`; engine-specific Python
packages live in a per-engine `.venv` beside them. An entry may declare
several `download` sources so upstream code archives and individual weight
files can be combined, with a SHA-256 check per source. Licensed or
vendor-gated engines (Beatrice 2, MeanVC2, LivePortrait, MuseTalk, Wav2Lip)
stay install-from-file with a **Get files** link to the upstream project.
Legacy developer checkouts under repo `models/` are still recognized.

```mermaid
flowchart TD
    A[Webcam] --> B[Motion Tracker]
    B --> C[Avatar Engine]
    C --> D{Lip Sync Engine?}
    D -->|yes| E[Lip Sync Engine]
    D -->|no| F[Compositor]
    E --> F
    F --> G[Local Preview]
    F --> H[Virtual Camera]
    I[Microphone] --> J[Voice Engine]
    J --> K[Local Monitor]
    J --> L[Virtual Microphone]
```
