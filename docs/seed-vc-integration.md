# Seed-VC realtime voice conversion

Moonlight Studio's Voice Studio has three audio paths:

1. **Original** — raw microphone passthrough (`passthrough` engine).
2. **Seed-VC** — zero-shot AI voice conversion through the local Seed-VC
   realtime worker (`seed_vc` engine).
3. **DSP effects** — in-process pitch/robot/radio/echo effects
   (`realtime_effects` engine). Clearly labelled as effects, **not** cloning.

This document covers path 2. Seed-VC is GPL-3.0 and is **not bundled** with
Moonlight Studio; the user installs it in a separate Python environment.

---

## 1. What is implemented

* `app/lib/engines/voice/seed_vc/seed_vc_voice_engine.dart` starts the local
  worker, initializes it with the selected reference recording, streams
  microphone audio, and slices the converted audio back into capture-sized
  frames for the existing virtual microphone.
* `python/workers/voice_worker/main.py` loads the upstream Seed-VC checkout and
  drives its own realtime inference code. It is not a stub and it does not
  synthesize audio when the model is unavailable.
* `app/lib/features/voice/voice_studio_dialog.dart` chooses the mode,
  validates/previews/replaces/removes a local reference recording, saves voice
  profiles, and runs an environment check.
* `app/lib/infrastructure/voice/seedvc_environment_probe.dart` checks the
  configured interpreter and the checkout.

If anything is missing (no checkout, no reference, no CUDA/MPS, a crashed
worker, a timeout), the engine reports a degraded reason and **raw microphone
audio continues to the virtual microphone**. Video is unaffected.

---

## 2. Requirements

### Hardware

* NVIDIA CUDA GPU or Apple Silicon MPS. The upstream realtime path calls
  `torch.cuda.synchronize` / CUDA events, so **CPU-only execution is rejected**
  with a clear message rather than producing slow or fake output.
* The development laptop (Intel HD 515) cannot run this realtime path.
* Upstream reports ~300 ms algorithmic latency plus ~100 ms device latency.
  Moonlight's IPC and block size add buffering; expect a usable but not
  latency-free result.

### Software

* Python 3.10 is the upstream recommendation.
* The Seed-VC checkout must contain `real-time-gui.py` and its `modules/`
  package (a normal clone does).
* PyTorch with CUDA (or MPS), `torchaudio`, `librosa`, `soundfile`,
  `transformers`, `huggingface_hub`, `munch`, `einops`, `PyYAML`,
  `python-dotenv`, `tqdm`, `numpy`, `scipy`. These are the imports the worker
  and upstream model loader need; the upstream GUI-only packages
  (`FreeSimpleGUI`, `sounddevice`, `funasr`) are **not** required by the worker.
* The realtime tiny model (`DiT_uvit_tat_xlsr_ema.pth`,
  `config_dit_mel_seed_uvit_xlsr_tiny.yml`) and its encoder/vocoder/campplus
  companions download from Hugging Face on first inference. They are not
  committed here. The model runs at 22,050 Hz.

### Install (separate from the app repo)

```powershell
git clone https://github.com/Plachtaa/seed-vc C:\src\seed-vc
cd C:\src\seed-vc

# Use a dedicated environment; do not install into the app's .venv if the
# app's workers need a different NumPy/ONNX stack.
python -m venv .venv
.\.venv\Scripts\Activate.ps1

# Match the CUDA build to the installed driver, then the worker imports.
pip install torch torchaudio --index-url https://download.pytorch.org/whl/cu124
pip install -r <moonlight-studio-repo>\python\requirements\seedvc.txt
# Or install the checkout's own requirements instead of seedvc.txt:
# pip install -r requirements.txt
```

On macOS use the upstream `requirements-mac.txt` and select `mps`.
`triton-windows` is only needed for upstream's optional `--compile` V2 path
and is not required by this worker.

The first conversion downloads several GB of checkpoints. Allow time and disk
space; the worker's model-load timeout defaults to 15 minutes.

### Configure

Settings live in the **Voice Studio** dialog (Studio inspector → *Open Voice
Studio*). The **Voice Library** screen shows the current Seed-VC path and has
its own *Check environment* button.

| Field | Default | Notes |
| --- | --- | --- |
| Seed-VC checkout | empty | Directory containing `real-time-gui.py`. Also accepted via `MOONLIGHT_SEEDVC_REPO`. |
| Python executable | `python` | The interpreter from the environment above. |
| Device | `auto` | `auto`, `cuda`, `cuda:N`, or `mps`. CPU-only is rejected. |
| FP16 | on | Faster and smaller on supported GPUs. |
| Diffusion steps | 10 | Upstream realtime range is roughly 4–10. |
| Block time | 500 ms | Clamped to 100–2000 ms. Longer blocks are more stable on small GPUs. |
| Reference recording | empty | A local WAV/FLAC/MP3/M4A/Opus/OGG file. |

Then click **Check environment** and select **Seed-VC** as the voice path.

---

## 3. Reference recordings and profiles

* Files are chosen with the OS picker and are referenced **by path**. Audio is
  never uploaded by Voice Studio.
* Accepted extensions: `wav`, `flac`, `mp3`, `m4a`, `opus`, `ogg`.
* The dialog can preview locally, replace, and remove the reference.
* A saved voice profile stores its name, reference path, and creation time in
  `settings.json` (see `docs/settings-and-persistence.md`).
* Use a clean 5–20 second sample with one speaker, little noise, and no music.
  This is a quality recommendation, not a technical limit.

---

## 4. Data flow

```text
microphone (FFmpeg, 48 kHz mono float)
        │
        ▼
SeedVcVoiceEngine.process(frame)
        │  f32le, 20 ms blocks, credit window
        ▼
voice_worker  ── binary WebSocket ──►  Seed-VC realtime inference
        │                                   (fixed blocks, SOLA crossfade)
        │  audio_result + converted samples
        ▼
engine buffer ── capture-sized slices ──► virtual microphone (VB-CABLE)
```

The worker emits one `audio_result` per Seed-VC block (roughly `blockTimeMs`).
The engine keeps a converted-sample buffer and hands the pipeline exactly as
many samples as each microphone frame needs. Until the buffer is primed it
emits **silence**, not the raw voice, so the original speaker never leaks
mid-utterance. If the buffer exceeds two seconds the oldest audio is dropped
to stay aligned with the live microphone. An 8-second watchdog without any
result degrades the engine back to passthrough.

### Worker protocol

Text JSON:

```json
{"type":"init","config":{ "...": "..." }}
  -> {"type":"ready","backend":"seed_vc","sampleRate":48000,"modelSampleRate":22050,"blockFrame":24000}
  or {"type":"degraded","message":"..."}
{"type":"ping"} -> {"type":"pong"}
{"type":"shutdown"} -> {"type":"shutdown_ack"}
```

Binary protocol v2 (see `docs/worker-protocol.md`):

```text
header {"type":"audio","seq":N,"sampleRate":48000,"channels":1,"format":"f32le"}
       + float32 little-endian samples
  -> header {"type":"audio_result","seq":N,"sampleRate":48000,"channels":1,
             "format":"f32le","inputSamples":N,"inputs":N}
     + float32 converted samples
```

`inputSamples` is how many captured samples the worker consumed to produce
this result. The engine uses it to release send credit; it never guesses.

The worker prints `READY` when its localhost socket is listening, then loads
models during `init`. This keeps a multi-GB checkpoint download from looking
like a hung process. A model failure is reported as `degraded` over the
socket, and the app keeps passthrough.

---

## 5. How faithful the conversion is

The worker imports the user's upstream `real-time-gui.py` with
`importlib` (so it does not run the GUI), then reuses that file's
`load_models()` and `custom_infer()` with the same block framing, lookahead,
SOLA search, and crossfade math as upstream `start_vc()`/`audio_callback()`.
Two deliberate differences are documented in the worker:

1. **Silence gating.** Blocks below `silenceThresholdDb` (default −50 dB)
   skip inference and return silence. The model is never fed synthetic audio.
2. **No VAD model.** Upstream's optional fsmn-vad pass is not loaded, avoiding
   an extra model download and a dependency the app does not otherwise need.
   Silence is handled by the RMS gate instead.

Neither difference changes the speaker mapping when someone is speaking.

---

## 6. Failure behaviour

| Failure | Behaviour |
| --- | --- |
| No reference recording | The engine refuses to start with a message pointing at Voice Studio. |
| Reference path missing | The engine refuses with the missing path. |
| Checkout missing / no `real-time-gui.py` | Worker reports `degraded`; engine throws; session degrades to passthrough. |
| CPU-only machine | Clear "needs a CUDA or Apple MPS device" degradation. |
| Crash after start | IPC closes; engine degrades; raw mic keeps flowing. |
| No result for 8 s | Engine degrades and passes audio through. |
| IP camera/mic failure | Video failure is handled by the existing session logic; audio failure is independent. |

The virtual microphone provider is unchanged. If the cable is missing or the
WASAPI push fails, the session reports a degraded audio banner and video keeps
running, exactly as it did before Seed-VC support.

---

## 7. Licensing

* Seed-VC is **GPL-3.0**. Moonlight Studio does not distribute Seed-VC source
  or weights; the user fetches them separately.
* If you ever redistribute a build that bundles Seed-VC, GPL-3.0 obligations
  apply to that distribution. This document is not legal advice; review the
  upstream `LICENSE` before shipping.
* The voice reference stays local. Do not use someone else's voice without
  permission.

---

## 8. Known limitations

* Real inference has **not** been run on this machine (no CUDA device and no
  Seed-VC checkout locally). The worker is implemented against upstream
  `real-time-gui.py` and covered by unit tests for framing, validation, and
  device selection, but end-to-end quality/latency needs a GPU host.
* The worker does not implement Seed-VC V2 (CFM/AR) or singing conversion.
  Only the realtime tiny v1 checkpoint is used.
* Conversion runs in fixed blocks (default 500 ms), so there is deliberate
  latency. Lowering `blockTimeMs` reduces latency but increases GPU pressure
  and artefacts.
* Reference audio format support is extension-based; a file with a misleading
  extension will fail inside `librosa` and be reported as a degraded backend.
