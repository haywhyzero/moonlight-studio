# Moonlight Studio

A personal, local-first real-time AI avatar/voice transformation studio.
The project is being built to take a self-designed avatar image, drive it
from a webcam and microphone, and make the result available to streaming
and communications apps.

The current app has a Flutter desktop studio shell, FFmpeg-based capture,
modular processing engines, its own "Moonlight Studio Camera" virtual camera
(with OBS Window Capture as a fallback), a virtual microphone through
VB-CABLE, a local LivePortrait avatar engine, a cloud JoyAI-Video-Edit engine,
and a separate Voice Studio with Seed-VC, MeanVC2, Beatrice 2, and a
DSP-effects fallback. Live cloud video needs a GPU host, and Seed-VC needs its
own CUDA/MPS environment; local video, capture, settings, virtual devices,
MeanVC2 on CPU, the Beatrice VST path, and the DSP voice path run on the app
machine. See [`docs/implementation-guide.md`](docs/implementation-guide.md) for
the current implementation status.

## Architecture in one sentence

Every AI component (motion tracking, avatar animation, lip sync, voice
transformation, virtual camera/mic) sits behind a small Dart interface in
`domain/interfaces/`; nothing else in the app is allowed to know which
concrete engine is running. See `docs/architecture.md`.

## Requirements

- **Windows 10/11** (primary target)
- **Flutter SDK** (stable channel) — <https://docs.flutter.dev/get-started/install/windows>
- **FFmpeg** for camera/microphone discovery and capture, either on `PATH`
  or from the **Models** tab (`ffmpeg` runtime entry)
- **Python 3.10+** for the ONNX motion worker and optional model-backed
  workers, either on `PATH` / a repository `.venv` or from the **Models** tab
  (`python-runtime` entry). Models then creates one isolated environment per
  engine and installs that engine's packages.
- The **Moonlight Studio Camera** is registered by the Windows setup; no manual
  `regsvr32` step.
- **VB-CABLE** is optional and only needed for the virtual microphone. The
  setup dialog and the **Models** tab download the official driver and open
  its signed installer.
- A GPU is optional; ONNX Runtime can fall back to CPU, with lower
  performance

## First run

```powershell
cd app
flutter create --platforms=windows .   # generates windows/ platform runner (not hand-written here)
flutter pub get
flutter run -d windows
```

The current Dart development default selects the ONNX face-tracking worker,
passthrough `mock_avatar`, no lip-sync engine, and in-process DSP voice
effects. The ONNX tracker needs a Python interpreter and the InsightFace
detector/landmark models; the **Models** tab installs both (the `face-tracker`
entry, ~21 MB, plus `python-runtime`) under
`%LOCALAPPDATA%\Moonlight Studio\engines`. To exercise the camera-to-preview
path without those models, select `mock_motion`; the mock avatar still passes
the camera frame through rather than animating an image. See
`docs/development.md` and the implementation guide for details.

## Building the Windows installer

`installer/` builds a signed-capable Inno Setup installer that bundles the
Flutter release, the Python worker scripts, and the DirectShow virtual camera,
and whose uninstaller asks before deleting downloaded models:

```powershell
powershell -ExecutionPolicy Bypass -File installer\build-installer.ps1 -SelfSign
```

The portable Python runtime, FFmpeg, model weights, and licensed engine packs
are not in the setup. The **Models** tab installs them per user under
`%LOCALAPPDATA%\Moonlight Studio\engines`, creates each engine's `.venv`, and
the app prefers those copies over `PATH`. The setup dialog and the **Models**
tab can also download and launch the official VB-CABLE installer. See
[`installer/README.md`](installer/README.md) for prerequisites, code signing
(including a free local self-signed certificate), what the setup stages, and
what the uninstaller removes.

## Enabling a real avatar engine (LivePortrait)

`python/workers/liveportrait_worker/liveportrait/` already contains
LivePortrait's actual source (MIT license, vendored from
KwaiVGI/LivePortrait — not a stub). What's left:

1. Read `docs/engine-evaluation.md` for current export, runtime, and
   validation status.
2. Download the pretrained weights when required:
   ```powershell
   pip install -r python/requirements/download.txt
   python scripts/setup/download_liveportrait_weights.py
   ```
   (or `download_all_weights.py` to fetch LivePortrait + MuseTalk +
   Wav2Lip in one go). These scripts run the exact same
   huggingface_hub/gdown calls the upstream projects' own download
   scripts use — see docs/engine-evaluation.md for exactly what each
   fetches and from where.
3. Follow the documented ONNX export and worker setup steps. The app
   currently does not load `config/default.yaml`; engine selection is
   supplied by `PipelineConfig` in Dart.

MuseTalk and Wav2Lip follow the same pattern — real vendored code, real
pinned dependencies, and a real automated weight-download script for
each. Where the streaming-inference glue code still needs writing/testing
against a real GPU, the worker reports a specific `NotImplementedError`
rather than faking output — see `docs/engine-evaluation.md` for exactly
what's missing in each case. Wav2Lip's license also restricts commercial
use — read that section before enabling it if the stream is ever
monetized.

## Cloud video (JoyAI-Video-Edit 1.1)

The cloud engine streams camera frames directly from the app to the official
JoyAI WebSocket server; it does not use Supabase or a request/response API.
The service origin is built into the app from `--dart-define`, so release
builds have no server-address field:

1. Read [`docs/joyai-integration.md`](docs/joyai-integration.md) for the exact
   protocol, server flags, TLS/auth options, and the intended Lium shape.
2. Open **Settings → Cloud**, review the built-in **Service origin**, add an
   access token only if your proxy requires one, then use **Test connection**.
   The token is never written to disk. Debug builds may override the origin
   locally; release builds ignore the override.
3. Select **JoyAI-Video-Edit 1.1 (Cloud)** in the Studio inspector, add a
   reference image and prompt, and press Start. The first cloud Start asks for
   explicit consent before any frame leaves the machine.
4. No GPU host yet? Enable **Mock mode**. It exercises the handshake and UI
   states only and never pretends to edit a frame.

Live cloud inference has not been run from this repository because no
Linux/CUDA host is configured. Cloud failure returns the last/raw frame and
never stops local video or audio.

## Voice Studio (Seed-VC, MeanVC2, Beatrice 2 and DSP effects)

**Open Voice Studio** in the Studio inspector chooses the audio path:

- **Original** — raw microphone passthrough.
- **Seed-VC** — real-time zero-shot voice conversion via a local worker.
  Requires a separate checkout and CUDA/MPS environment; the **Models** tab
  can download it, or install it from a file. See
  [`docs/seed-vc-integration.md`](docs/seed-vc-integration.md).
- **MeanVC2** — zero-shot voice conversion on the CPU through your own local
  MeanVC2 checkout. Not bundled; the **Models** tab can install it, or
  see [`docs/meanvc2-integration.md`](docs/meanvc2-integration.md).
- **Beatrice 2** — conversion through the official Beatrice 2 VST3 hosted
  locally, using a prepared model pack instead of a reference recording. Not
  bundled; the **Models** tab can install both pieces, or see
  [`docs/beatrice-integration.md`](docs/beatrice-integration.md).
- **DSP effects** — pitch/robot/radio/echo. These are effects, not cloning.

Reference recordings stay local, are validated by extension, and are stored as
paths in voice profiles. Only one voice path runs at a time. If the selected
engine is missing or fails, the microphone falls back to passthrough and video
keeps running.

## Settings

Preferences are saved immediately to `settings.json` in the platform
application-support directory. There are General, Video, Audio, Cloud, and
About tabs, and every visible control does something. Secrets (the cloud
token) are memory-only. See
[`docs/settings-and-persistence.md`](docs/settings-and-persistence.md).

## Adding a new engine

See `docs/adding-an-engine.md` — implement the interface, register it in
`lib/app/bootstrap.dart`, done. No other file should need to change.

## Repository layout

```
app/            Flutter application, including Dart source and app tests
installer/      Inno Setup script, staging/build/signing helpers
python/         Python AI workers, shared protocol, and dependencies
models/         Local model weights, separate from application source
docs/           Architecture, implementation, engine, and setup guides
scripts/        Model setup, development, and packaging helpers
tests/          Repository-level tests grouped by layer
config/         YAML configuration example (not currently loaded by the app)
```

## Documentation index

- `docs/implementation-guide.md` — current implementation, technologies,
  engine status, and detailed folder structure
- `docs/architecture.md` — layers, frame/audio pipeline, diagrams
- `docs/engines.md` — interface list, what each v1 engine actually does
- `docs/adding-an-engine.md` — the one workflow you need for new engines
- `docs/virtual-devices.md` — Moonlight Studio Camera + virtual audio cable setup
- `docs/cloud-hybrid-and-subscriptions.md` — cloud GPU shortlist, hybrid
  processing, timed access design, and staged implementation plan
- `docs/subscriptions-and-onboarding.md` — live pricing, device policy,
  shared daily limits, activation onboarding, payments, and deployment
- `docs/licensing-security.md` — threat model, controls, residual risks, and
  the incident runbook
- `server/README.md` — website + license service setup, environment variables,
  payment providers, operator CLI, and deployment checklist
- `docs/engine-evaluation.md` — license/hardware notes on LivePortrait/MuseTalk/Wav2Lip/MediaPipe
- `docs/development.md` — running with zero AI models installed, tests
- `docs/joyai-integration.md` — JoyAI-Video-Edit protocol, settings, server
  requirements, TLS/auth, Lium, and failure behaviour
- `docs/seed-vc-integration.md` — Seed-VC install, worker protocol, profiles,
  and degraded behaviour
- `docs/meanvc2-integration.md` — MeanVC2 CPU install, worker protocol,
  reference/timing behaviour, and what still needs measurement
- `docs/beatrice-integration.md` — Beatrice 2 VST3/model-pack install, pitch
  mapping, worker protocol, and fallback behaviour
- `docs/voice-engine-audit.md` — Phase 1 audit of MeanVC2 and Beatrice V2:
  current audio path, reusable interfaces, Windows CPU dependencies, and
  licensing go/no-go
- `docs/settings-and-persistence.md` — settings file, schema, and what is never
  persisted
- `docs/worker-protocol.md` — localhost WebSocket protocol between Flutter and
  Python workers

## Privacy

Local-first by default: camera, microphone, local engines, and the DSP voice
path stay on your machine. There is no telemetry and no account.

Cloud video is the one exception, and it is opt-in: nothing is transmitted
until you confirm a cloud Start. The service origin comes from the build's
`--dart-define` defaults, not from a user-entered address. Frames are sent
only while that session runs; Stop closes the socket immediately. The cloud
token is kept in memory only and never written to `settings.json`. Reference
voice recordings are never uploaded by Voice Studio.
