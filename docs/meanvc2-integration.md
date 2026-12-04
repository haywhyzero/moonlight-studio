# MeanVC2 integration

MeanVC2 is the fourth voice path, next to passthrough, DSP effects, and
Seed-VC. It converts the live microphone toward a reference recording with
zero-shot inference on the **CPU**.

Status: **implemented and verified against a real checkout on the development
laptop.** The real worker loaded both models and produced full-length converted
audio; the `120ms` model measured RTF 1.162 with no dropped blocks in throughput
mode. The retained measurement is
[`docs/perf/2026-11-28-meanvc2-120ms-throughput.json`](perf/2026-11-28-meanvc2-120ms-throughput.json).

## How the source is delivered

MeanVC2's README and Hugging Face card describe the project as Apache-2.0, but
the repository has no `LICENSE` file and GitHub reports `license: null`. Until
that is unambiguous:

* Moonlight Studio does **not** include MeanVC2 source, checkpoints, or the
  project's prebuilt Windows executable in the installer binary.
* The **Models** tab downloads the pinned upstream checkout from GitHub and the
  official checkpoints from Hugging Face into
  `%LOCALAPPDATA%\Moonlight Studio\engines\meanvc2`, then writes the checkout
  path into Voice Studio.
* The download happens on the user's machine, so the app package itself still
  does not redistribute those files.

See [`voice-engine-audit.md`](voice-engine-audit.md) for the evidence.

## Install

1. Open **Models**, find **MeanVC2**, and press **Download**. This installs the
   upstream checkout, both `40ms`/`120ms` checkpoints, the Fast-U2++ ASR
   files, the Vocos vocoder, the WavLM speaker checkpoint, and the tiny WavLM
   config. No `initialization.py` step is needed.
2. Press **Set up Python** to create the per-engine environment from
   `python/requirements/meanvc2.txt` (CPU torch, torchaudio, soxr, and the
   worker's other imports).
3. Choose the model and reference recording in Voice Studio. The checkout
   path is filled in automatically.

Entries in the Models tab are SHA-256 checked before they are unpacked. The
WavLM config is shipped as a 1.3 KB bundled asset because upstream only
publishes it inside the 1.26 GB base checkpoint; the fine-tuned speaker weights
come from the `hidoba/wavlm_large_finetune` mirror that MeanVC2's Hugging Face
Space uses.

For a developer working from a git clone instead of the Models tab, the manual
path is still:

```powershell
git clone https://github.com/ASLP-lab/MeanVC2 C:\models\MeanVC2
cd C:\models\MeanVC2
python -m venv .venv
.\.venv\Scripts\activate
pip install torch torchaudio --index-url https://download.pytorch.org/whl/cpu
pip install -r requirements.txt
pip install soxr
python initialization.py --task train_40ms    # or train_120ms
```

`python/requirements/meanvc2.txt` lists the modules the worker imports and the
streaming resampler it adds. The checkout's own `requirements.txt` stays
authoritative.

Model files the worker validates before it loads anything:

| Model | Checkpoint | Config | ASR |
| --- | --- | --- | --- |
| `40ms` | `ckpts/pretrained_models/meanvc2_40ms_40ms.safetensors` | `src/config/config_40ms_40ms.json` | `preprocess/ckpts/fastu2pp_80ms.pt` |
| `120ms` | `ckpts/pretrained_models/meanvc2_120ms_40ms.safetensors` | `src/config/config_120ms_40ms.json` | `preprocess/ckpts/fastu2pp_160ms.pt` |

Both models also need `runtime/run_rt.py`, `ckpts/vocos/vocos.pt`,
`preprocess/ckpts/wavlm_large_finetune.pth`, and
`preprocess/ckpts/wavlm_large_cfg.pt`.

### WavLM speaker checkpoint

`initialization.py` still treats WavLM as a manual step: its Microsoft release
URL is dead (404), and it extracts `wavlm_large_cfg.pt` from the base model.
The Models tab handles both pieces without downloading the 1.26 GB base
checkpoint:

* `wavlm_large_cfg.pt` is a 1.3 KB bundled asset
  (`app/assets/models/meanvc2/wavlm_large_cfg.pt`) containing only the `cfg`
  dict, in the torch zip format `torch.load` expects.
* `wavlm_large_finetune.pth` (1.30 GB, 711 tensors, ~325 M params) comes from
  the `hidoba/wavlm_large_finetune` Hugging Face mirror used by MeanVC2's own
  Hugging Face Space; the catalog pins its SHA-256.

The worker validates the file layout before it loads anything. If a file is
missing, it reports the missing asset instead of loading a partial model. A
real WavLM/ECAPA speaker test returns a 256-dim embedding (observed norm
≈ 2.68).

## Configure

In **Voice Studio** choose **MeanVC2**, then set:

* **MeanVC2 checkout** — the folder containing `runtime/run_rt.py`. Models
  fills this in after a download; it is only blank for a developer checkout.
* **Python interpreter** — the venv `python.exe` with the dependencies above.
  Empty resolves to the per-engine environment created by **Set up Python**,
  then `python` on `PATH`.
* **Model** — `120ms` (default; lighter on CPU) or `40ms` (lower latency,
  more CPU). On a weak CPU the difference is large: measured here `40ms` ran
  at ~0.28× real time and `120ms` at ~0.68×, so `120ms` is the usable choice.
* **Reference recording** — shared with Seed-VC; a clean 5–20 s sample.

**Check environment** verifies the checkout, the selected model's files, and
that the interpreter can locate the required modules. It does not load a
checkpoint.

`MOONLIGHT_MEANVC2_REPO` overrides the checkout path for worker launches.

## Data flow

```
mic @ 48 kHz
  → MeanVc2VoiceEngine (Dart)          sends f32le frames over the shared IPC
    → meanvc2_worker (Python)          soxr 48k → 16k, buffers 2560 samples
      → VCRunner.process_chunk         CPU inference, 160 ms blocks
    ← audio_result @ 48 kHz            soxr 16k → 48k
  ← converted frames for the pipeline
```

* `VCRunner` is built with `device="cpu"` and the chosen model, then warmed up
  on three silent 2560-sample blocks and reset, mirroring upstream's realtime
  mode.
* MeanVC2 needs about two blocks before its first output. During priming the
  worker returns an **empty** payload with `inputSamples`, which releases the
  app's input credit so backpressure does not stall. The app emits silence for
  missing output rather than leaking the unconverted voice.
* Input credit is one second of queued capture audio. Converted output keeps at
  most two seconds; older samples are dropped so the result stays aligned with
  the live mic when the CPU cannot keep up.
* The watchdog starts counting only once microphone audio has actually been
  sent, and resets on every `audio_result`. If nothing is exchanged for ten
  seconds, the engine marks itself degraded and the microphone returns to
  passthrough without stopping video. Measuring from model load instead would
  degrade a healthy engine whenever the first mic frame arrives late (camera
  discovery and startup can take longer than ten seconds).

No existing path was modified: capture, passthrough, DSP, Seed-VC, the virtual
microphone, `WorkerManager`, IPC framing, and the worker protocol are unchanged.

## Worker protocol

The worker is `python/workers/meanvc2_worker/main.py` and speaks the standard
protocol in [`worker-protocol.md`](worker-protocol.md):

* `init {backend: "meanvc2", meanvc2RepoPath, referenceAudioPath, model,
  sampleRate, device: "cpu"}` → `ready` or `degraded`.
* binary `audio` frames (header + f32le payload) → `audio_result` frames with
  `inputSamples` and optional payload.
* `ping`, `shutdown`.

`ready` on the socket only means the listener is up; the multi-gigabyte load
happens after `init` so a slow load does not look like a hung process. The app
waits up to 15 minutes for `ready` and then reports the worker log.

## Measured results

Measured on the development laptop (Core m7-6Y75, 2 cores / 4 threads, 8 GB,
Windows 10 22H2) with the real worker, `--speed 0` throughput mode, 12 s of
source speech:

| Model | Cold load | First audio | RTF | Dropped |
| --- | --- | --- | --- | --- |
| `120ms` | 75.8 s | 0.165 s | 1.162 | 0 % |

Notes:

* This CPU is the floor, not a target. Load time and RTF are dominated by CPU
  inference; a modern desktop is far faster.
* Real-time pacing is not a stable measurement on this laptop. Back-to-back
  runs thermally throttle it: repeat real-time attempts reported 83–88% dropped
  blocks with cold loads of 140–236 s, so those records were discarded rather
  than published. The throughput RTF of 1.162 leaves little headroom here.
* `40ms` runs 3× more ODE steps per second than `120ms` and was ~2.4× slower on
  this CPU, so `120ms` is the usable default here despite the higher latency.
* Space heavy runs out and let the machine cool before measuring.

## What to measure

Before advertising CPU performance, record on the target machine:

1. Cold load time from `init` to `ready`.
2. Time to first converted block after speech starts.
3. Steady-state real-time factor and dropped-sample count for `40ms` and
   `120ms`.
4. CPU% and any thermal throttling with video capture + face swap also running.
5. Stability over a 30-minute session, including a mid-session model failure.

`scripts/bench/bench_meanvc2.py` drives the real worker and records items 1–3:

```powershell
.venv\Scripts\python.exe scripts/bench/bench_meanvc2.py `
    --repo C:\models\MeanVC2 `
    --python C:\models\MeanVC2\.venv\Scripts\python.exe `
    --reference C:\media\target.wav --model 40ms --seconds 15 `
    --json docs/perf/<date>-meanvc2-40ms.json
```

It runs at real-time pacing by default and reports the percentage of input
blocks the one-second credit rule would drop; `--speed 0` measures throughput.
Items 4–5 need the full app running with video, since they are about contention
with the rest of the pipeline.

The vendor's ~110 ms figure is not a promise for this integration; the audit
estimates roughly 350–500 ms of added latency from block buffering plus CPU
inference.

## Tests

```powershell
# Python worker (asset validation, resampling, framing)
.\.venv\Scripts\python.exe -m unittest python.tests.test_meanvc2_worker -v

# Flutter: engine validation, metadata, settings round-trip, fallback
cd app
flutter test
```
