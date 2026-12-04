# Development Mode

Run the app using the runtime defaults wired in `app/lib/app/bootstrap.dart`
and `PipelineConfig.developmentDefault()`:

```
Camera → OnnxMotionTracker → MockAvatarEngine (passthrough) → Preview
Microphone → RealtimeVoiceEffectEngine → VB-CABLE output (if installed)
```

The app does not load `config/default.yaml`. The default avatar engine is
passthrough; the compositor/watermark is not connected to the active
`StudioSession` path. LivePortrait is an experimental portrait-reenactment
engine, not identity face swapping, and is far slower than real time on the
tested Intel HD Graphics 515. See `docs/engine-evaluation.md`.

## Running Python workers standalone (for debugging)

From the repository root, use the project's Python environment:

```powershell
.\.venv\Scripts\python.exe -m pip install -r python\requirements\base.txt
.\.venv\Scripts\python.exe python\workers\liveportrait_worker\main.py --port 8801
```

The worker reports missing exports or setup errors on stdout. Consult its
docstring and the model inventory before attempting inference.

## Tests

```
cd app
flutter test
```

`app/test/` contains Flutter/Dart tests using mock engines and small
fixtures; they do not prove model-backed inference or real virtual-device
delivery.

## Paid access and onboarding

The subscription service, device policy, daily usage limit, and onboarding
flow are documented in
[subscriptions-and-onboarding.md](./subscriptions-and-onboarding.md). The
local service runs on `http://127.0.0.1:8787` with `PAYMENT_PROVIDER=mock` by
default.
