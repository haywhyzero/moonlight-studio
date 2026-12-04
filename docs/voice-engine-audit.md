# Voice engine audit — MeanVC2 and Beatrice V2 (Phase 1)

Status: **Phase 1 (audit) and Phase 2 (capabilities/manager) complete; Phase 3
(MeanVC2) and Phase 4 (Beatrice 2, user-supplied VST3) implemented and
unit-tested, but not yet measured with real checkpoints/assets.** Real Beatrice
inference needs a local official VST3 and model pack, which are not in this
repository.

Verified: 2026-11-24. This document is the go/no-go input for the additive
voice-engine work described in `docs/seed-vc-integration.md` and
`docs/worker-protocol.md`.

---

## Bottom line

| Engine | CPU on Windows | Integration decision | Bundling decision |
| --- | --- | --- | --- |
| Passthrough | n/a | Keep exactly as-is | n/a |
| DSP effects | n/a | Keep exactly as-is | n/a |
| Seed-VC | Existing worker path | Keep exactly as-is | Not bundled (GPL-3.0) |
| **MeanVC2** | Yes, upstream supports `--device cpu` | **GO** — user supplies the MeanVC2 checkout; Moonlight ships only a thin worker that imports it | **NO** — do not ship upstream code or weights |
| **Beatrice V2** | Official VST3 | **GO** — user supplies the official VST3 and model pack; Moonlight ships only a thin `pedalboard` host | **NO** — do not ship the VST, models, or installers |

The existing pipeline already satisfies the two hard product rules:

1. **One voice engine at a time.** `PipelineConfig.voiceEngineId` is a single
   string, `StudioSession` holds a single `_voiceEngine`, and no other voice
   worker is spawned unless that engine's `initialize()` runs.
2. **No silent switching.** A voice engine that fails during start or during a
   run is torn down and the microphone continues on the **raw passthrough**
   inside the same session. That is a *degradation of the selected engine*, not
   an automatic switch to another AI engine, and it is surfaced as a warning.

MeanVC2 can be added without changing passthrough, Seed-VC, DSP, audio capture,
the virtual microphone, `WorkerManager`, the IPC client, or the worker
protocol. Beatrice 2 follows the same additive pattern by hosting the
user-supplied official VST3; no existing path changes.

---

## 1. Current audio path

### 1.1 Capture

`app/lib/infrastructure/audio/ffmpeg_audio_capture.dart`:

* FFmpeg `dshow` microphone capture.
* Default format: **48 kHz, mono, 32-bit float little-endian (`f32le`)**.
* Frame size: **960 samples = 20 ms** at 48 kHz (configurable, but this is the
  Studio default).
* Partial stdout chunks are reassembled into exact `AudioFrame` sizes, so
  engines always receive whole frames.

`AudioFrame` carries `Float32List samples`, `sampleRate`, `channels`, and a
timestamp. It does **not** carry a "converted / original" flag; the engine
decides what to return.

### 1.2 Routing and lifecycle

`app/lib/infrastructure/capture_pipeline.dart` subscribes microphone frames to
`StudioSession.processAudioFrame`. `app/lib/domain/pipeline/studio_session.dart`:

```
mic frame
  -> _voiceEngine.process(frame)     (one engine, selected at Start)
  -> _virtualMicrophone.pushAudio(out)
  -> return out
```

* Engines are resolved from `EngineRegistry` by id at `start()`.
* Engines are initialized **fresh on every Start** and disposed on Stop. The
  same registry instances are reused, so `initialize()` must reset state.
* Engine settings come from `PipelineConfig.engineSettings[engineId]`, wrapped
  in `EngineConfig` by `_settingsFor`.
* `PipelineConfig` is derived from persisted `AppSettings` in
  `settings_mapping.dart`; settings changes take effect on the next Start.
* If a voice engine throws during `initialize()`, the session clears
  `_voiceEngine` and keeps the raw microphone path alive
  (`_voiceWarning`, `PipelineHealth.degraded`).
* If `process()` throws later, the same fallback happens and the warning is
  reported once.
* Missing virtual microphone does not stop audio; it just stops publishing.

### 1.3 Output

`app/lib/infrastructure/virtual_microphone/virtual_audio_cable_provider.dart`:

* WASAPI render endpoint (typically `CABLE Input`).
* Accepts any `AudioFrame.sampleRate` and resamples to the endpoint format
  internally.
* Bounds its queue to `sampleRate ~/ 4` frames (≈250 ms), so a slow engine
  cannot grow an unbounded output backlog.
* The engine may return a different sample rate than the capture rate; the
  provider handles it.

### 1.4 Invariants to preserve

1. Capture stays 48 kHz mono f32; no new engine may change capture settings.
2. Only the selected engine runs. Probes and UI must not preload models.
3. A failed AI engine degrades to **raw mic passthrough**, never to a different
   AI engine.
4. Audio stays on the machine: localhost IPC only, no uploads.
5. The virtual microphone remains the only output sink, and it keeps its own
   250 ms bound.
6. Existing profile JSON, Seed-VC settings, and engine ids keep working.

---

## 2. Engine inventory

| Id | Class | Runs | Reference audio | Latency profile | Failure behaviour |
| --- | --- | --- | --- | --- | --- |
| `passthrough` | `PassthroughVoiceEngine` | In-process | No | None (returns the same frame) | Cannot fail meaningfully |
| `realtime_effects` | `RealtimeVoiceEffectEngine` | In-process DSP | No | Per-frame | Returns processed/raw frame |
| `seed_vc` | `SeedVcVoiceEngine` | Python worker + localhost WebSocket | Yes | Block-based (default 500 ms) | Worker reports `degraded`; session falls back to passthrough |
| `mock` | `MockVoiceEngine` | In-process | No | n/a | Test/dev only; hidden from UI |

Registered in `app/lib/app/bootstrap.dart`:
`mock`, `passthrough`, `realtime_effects`, `seed_vc`.

`VoiceEngineCapabilities` currently exposes only:

* `isRealtime`
* `requiresReferenceAudio`
* `recommendedSampleRate`

That is enough for the current UI switch, but not enough to describe CPU-only
vs GPU, zero-shot vs prepared model, or an availability state. Section 6
proposes additive fields only.

---

## 3. Reusable interfaces and patterns

### 3.1 `VoiceEngine` — unchanged

`app/lib/domain/interfaces/voice_engine.dart`:

```dart
abstract class VoiceEngine {
  String get id;
  String get name;
  VoiceEngineCapabilities get capabilities;

  Future<void> initialize(EngineConfig config);
  Future<AudioFrame> process(AudioFrame input);
  Future<void> stop();
  Future<void> dispose();
}
```

A new engine is a new implementation plus one registration line. No pipeline
change is required.

### 3.2 Registry and selection

`EngineRegistry` stores one instance per id and returns it by id. The UI reads
the registry to populate dropdowns; `EffectsPanel` hides ids starting with
`mock_`. Adding an engine to `bootstrap.dart` makes it selectable without a
`switch` on concrete names.

Selection reaches the pipeline through `PipelineConfig.voiceEngineId`. For the
Voice Studio, `VoiceMode` is mapped to an engine id in `app_settings.dart`:

```dart
VoiceMode.original  -> 'passthrough'
VoiceMode.seedVc    -> 'seed_vc'
VoiceMode.effects   -> 'realtime_effects'
```

This mapping must be extended for every new engine, otherwise the selection
silently collapses to `original` on reload.

### 3.3 Worker pattern to copy

`SeedVcVoiceEngine` is the reference implementation. It provides, in order:

1. **Validate local inputs** (`referenceAudioPath` exists) before spawning.
2. **Allocate a loopback port** (`allocateLoopbackPort`).
3. **Spawn** `WorkerManager(workerName, scriptPath, port, pythonExecutable,
   environment)`.
4. **Wait for stdout `READY`** (socket listening), then connect
   `WorkerIpcClient` with an abort/timeout path.
5. **Send `init`** and wait for a JSON `ready` or `degraded` message, with a
   model-load timeout.
6. **Stream** binary `audio` frames (protocol v2: `[u32 headerLen][JSON][raw
   f32le]`).
7. **Receive** `audio_result` frames with `sampleRate` and `inputSamples` (the
   credit used for backpressure).
8. **Bound memory** with a two-second converted-sample backlog and a
   capture-block input queue.
9. **Emit silence while priming**, not the unconverted voice.
10. **Watchdog** (`_watchdogExpired`, 8 s) and degrade to passthrough when the
    worker stops producing audio.
11. **Stop cleanly**: `shutdown` message, close socket, `WorkerManager.stop()`
    (kills the process tree).

`python/workers/voice_worker/main.py` is the Python template:

* WebSocket server bound to localhost.
* Text JSON control messages: `init`, `ping`, `shutdown`.
* Binary audio with `python/common/protocol/frames.py`.
* Heavy work in `asyncio.to_thread`.
* Reports `ready` / `degraded` / `error`; never fabricates audio.
* Resamples capture rate → model rate and back inside the worker.

**No protocol change is needed for MeanVC2.** The existing `audio` /
`audio_result` messages already support aggregated block output and a
different result sample rate.

### 3.4 Settings and profiles

`app/lib/app/settings/app_settings.dart`:

* `VoiceSettings` currently mixes user-facing mode with Seed-VC transport
  fields (`seedvcRepoPath`, `pythonExecutable`, `device`, `fp16`,
  `diffusionSteps`, `blockTimeMs`).
* `VoiceProfileRecord` persists `id`, `name`, `referencePath`, `createdAt`.
  **It has no `engineId`** even though the domain `VoiceProfile` does.
* `toJson`/`fromJson` are tolerant: unknown keys are ignored and missing keys
  get defaults. That is the migration surface we must keep.
* `settings_mapping.dart` writes Seed-VC and DSP settings into
  `PipelineConfig.engineSettings`. New engines need their own block there.

`app/lib/features/voice/voice_studio_dialog.dart` is the main UI:

* Mode radio list (Original / Seed-VC / DSP).
* Reference recording picker and profile save/load.
* Seed-VC environment probe and runtime controls.
* `_selectMode` explicitly moves to Seed-VC when a reference is chosen.
* The dialog currently assumes `VoiceMode.seedVc` is the only reference-based
  mode in several `if` branches.

### 3.5 Environment probes

`app/lib/infrastructure/voice/seedvc_environment_probe.dart` runs a real Python
check (checkout exists, modules import) rather than trusting a setting. MeanVC2
needs an equivalent probe. It must be cheap: no model loading, no worker spawn.

---

## 4. MeanVC2

### 4.1 What it is

MeanVC2 (ASLP-lab, arXiv 2606.09050) is a streaming, zero-shot voice converter:

```
mic -> FastU2++ ASR (JIT) -> BN features -> DiT (GTM + TVT) -> Vocos -> audio
```

It needs **one reference WAV**; the speaker embedding is extracted once at
startup and the GTM KV cache is precomputed for the session. It is not a
per-utterance clone and it does not train on the user's voice.

Upstream ships `runtime/run_rt.py` with a `VCRunner` class. This is the
integration point.

### 4.2 Verified runtime contract

From `runtime/run_rt.py` (main branch, fetched 2026-11-24):

* `VCRunner(target_wav: str, device: str = "cpu", model: str = "120ms")`
* `model` is `"120ms"` (120 ms chunk + 40 ms future) or `"40ms"` (40 ms chunk +
  40 ms future).
* `device` is `"cpu"` or `"cuda"`; the upstream README explicitly supports
  `--device cpu`.
* `process_chunk(samples: np.ndarray) -> np.ndarray | None`
  * input: **16 kHz, mono, float32**
  * `None` until enough frames are buffered
  * output: **16 kHz, mono, float32**, variable length (up to four chunks per
    call)
  * internal sample cache carries the partial 320-sample remainder; input must
    be contiguous, no dropped blocks
* Upstream realtime mode uses `blocksize = 2560` samples = **160 ms** at
  16 kHz. The runner's frame grid and ASR offsets are tuned for that block
  size. Do not feed arbitrary tiny chunks without re-validating output.
* `VCRunner.__init__` calls `torch.set_num_threads(1)` and disables cuDNN.
  That is good for coexistence with the video pipeline, but it caps CPU
  throughput; measure before changing it.
* `run_realtime()` warms up with three silence blocks and then calls
  `_init_cache()`. Our worker should replicate that before reporting ready so
  the first real utterance does not inherit warm-up state.
* `run_realtime()` imports `sounddevice`; our worker must **not** call it. We
  use the existing localhost IPC instead.

### 4.3 Required assets

`initialization.py --task train_40ms` (or `train_120ms`) downloads into the
checkout. Runtime paths are relative to the MeanVC2 repo root:

| Asset | Path |
| --- | --- |
| VC checkpoint (40 ms) | `ckpts/pretrained_models/meanvc2_40ms_40ms.safetensors` |
| VC checkpoint (120 ms) | `ckpts/pretrained_models/meanvc2_120ms_40ms.safetensors` |
| Vocoder (JIT) | `ckpts/vocos/vocos.pt` |
| Speaker model | `preprocess/ckpts/wavlm_large_finetune.pth` |
| WavLM config | `preprocess/ckpts/wavlm_large_cfg.pt` |
| ASR (JIT, 160 ms) | `preprocess/ckpts/fastu2pp_160ms.pt` |
| ASR (JIT, 80 ms) | `preprocess/ckpts/fastu2pp_80ms.pt` |
| Model configs | `src/config/config_*.json` (in the repo) |

Upstream states Windows 10+, 8 GB RAM, and ~4 GB free disk. The prebuilt
Windows executables are distributed **only via Google Drive**, so they are not
a reproducible installer input and must not be bundled.

### 4.4 Dependency compatibility (Windows CPU)

Upstream: Python 3.11, `torch==2.5.1`, `torchaudio==2.5.1`.

| Dependency | Needed at runtime? | Windows CPU notes |
| --- | --- | --- |
| `torch` / `torchaudio` 2.5.1 | Yes | CPU wheels exist for cp311. Upstream's install command uses `cu121`; CPU installs must use the CPU index, otherwise the download is multi-GB and may look for CUDA libs. |
| `numpy >=1.26,<2.1` | Yes | Avoid NumPy 2.x. |
| `einops` | Yes (`src/dit.py`) | Pure Python. |
| `x-transformers==2.2.11` | Yes (`src/dit.py`) | Pure Python. |
| `safetensors` | Yes | Wheel available. |
| `s3prl` (source) | Yes (WavLM speaker embedding) | Pure Python but not verified on Windows here; probe the import. |
| `soundfile` | Yes (reference decode) | Wheel bundles libsndfile. |
| `soxr >=0.5` | Yes (streaming resample) | Wheel available; use `ResampleStream` to preserve continuity across blocks. |
| `librosa` | File mode only | Not needed for our streaming path if `soxr` is used. |
| `funasr`, `fairseq` | No | List in upstream `requirements.txt` for training/evaluation; avoid installing on Windows. |
| `sounddevice` | No | Upstream realtime I/O only; our worker uses IPC. |
| CUDA | No | CPU path is supported; no NVIDIA GPU required. |

**Use a separate Python environment per AI engine.** Seed-VC and MeanVC2 pin
different Torch versions and dependency trees. `VoiceSettings` already stores
one `pythonExecutable` for Seed-VC; MeanVC2 needs its own interpreter path and
repo path so the two cannot break each other.

### 4.5 Integration design (Phase 3)

Additive files only:

* `app/lib/engines/voice/mean_vc2/mean_vc2_voice_engine.dart`
  * Near-copy of the Seed-VC engine skeleton (same worker lifecycle, credit,
    watchdog, silence priming).
  * `capabilities`: `isRealtime: true`, `requiresReferenceAudio: true`,
    `recommendedSampleRate: 48000`.
* `python/workers/meanvc2_worker/main.py`
  * Localhost WebSocket + protocol v2 framing.
  * On `init`: validate repo path, reference WAV, model files; import
    `VCRunner` from `<repo>/runtime/run_rt.py`; construct with
    `device="cpu"`, `model=config["model"]`.
  * Stream 48 kHz capture → `soxr.ResampleStream(48000 -> 16000)` → accumulate
    exactly 2560 samples → `process_chunk` → `soxr.ResampleStream(16000 ->
    48000)` → send `audio_result` at 48 kHz with `inputSamples` set to the
    number of 48 kHz input samples represented by the block(s).
  * Warm up three silence blocks, call `_init_cache()`, then send `ready`.
  * Report `degraded` with a human-readable reason for missing repo, missing
    checkpoints, import failure, or CPU-only policy violation.
* `app/lib/infrastructure/voice/meanvc2_environment_probe.dart`
  * Check repo path, `runtime/run_rt.py`, required checkpoint files, and
    `import torch, torchaudio, s3prl`.
* Registration in `bootstrap.dart`, mapping in `app_settings.dart`, settings
  block in `settings_mapping.dart`, UI section in `voice_studio_dialog.dart`.

Reference validation: require a real file, decodable audio, and warn for
references shorter than ~3 s or longer than ~30 s. Do not copy the reference
into app storage; keep the path-only privacy model.

No changes to `SeedVcVoiceEngine`, `voice_worker`, `RealtimeVoiceEffectEngine`,
`PassthroughVoiceEngine`, `FfmpegAudioCapture`, `VirtualAudioCableProvider`,
`WorkerManager`, `WorkerIpcClient`, or `python/common/protocol/*`.

### 4.6 Latency expectations

Do not advertise the upstream numbers as product numbers.

| Source | Latency |
| --- | --- |
| Upstream algorithmic (40 ms model) | 40 ms chunk + 40 ms future = 80 ms |
| Upstream first-packet claim | 110 ms |
| Upstream algorithmic (120 ms model) | 120 ms chunk + 40 ms future = 160 ms |
| Our worker input buffering | At least 160 ms (2560 samples @ 16 kHz) per call |
| First real output | Typically after **two** 160 ms blocks, because the runner needs a second block before it can emit BN frames |
| Capture buffering | 20 ms |
| IPC + resampling + scheduling | a few ms to tens of ms |
| **Expected added latency (40 ms model)** | **≈350–500 ms, to be measured** |

The 160 ms worker block is inherited from upstream's tuned realtime path.
Smaller blocks would require revalidating the ASR frame grid and DiT chunk
logic (the runner's sample/frame caches and ASR offsets are tuned for 2560
samples); do not do that in Phase 3. The vendor's 110 ms figure is not a
prediction for this pipeline because it does not include the two-block priming
described above.

Vendor claim: full-pipeline RTF < 0.633 on a single CPU core. Measure on the
project's target Windows hardware, with the video pipeline running, before
publishing any CPU or latency statement. Record the measurement in
`docs/voice-engine-audit.md` or a dedicated benchmark note.

### 4.7 Licensing

Verified 2026-11-24:

* GitHub README and Hugging Face model card both **claim Apache-2.0**.
* The GitHub repository has **no `LICENSE` file**, and the GitHub API reports
  `license: null`.
* Model weights are hosted on Hugging Face under `license: apache-2.0`.
* The README includes an acceptable-use/disclaimer paragraph (consent,
  no impersonation, user responsibility).
* Training data includes Emilia; the speaker backbone is WavLM Large
  (Microsoft, MIT) with a fine-tuned checkpoint from the MeanVC2 project.

Decision:

* **Do not bundle** MeanVC2 source or weights in the installer until upstream
  adds a LICENSE file or provides written clarification.
* Integrate the user's own checkout and downloads at runtime (the Seed-VC
  pattern). This keeps redistribution with the user and avoids shipping
  un-noticed Apache-2.0 code.
* If any code is later copied into this repository, add the Apache-2.0 notice,
  a `NOTICE` entry, and attribution.
* Add a consent/acceptable-use line to the MeanVC2 section of Voice Studio.

---

## 5. Beatrice V2

> Historical gate (verified 2026-11-24). The implemented engine now hosts the
> official Beatrice 2 VST3 and a user-supplied pack; setup and current behavior
> are in [`beatrice-integration.md`](beatrice-integration.md).

### 5.1 What the spec assumes

The feature request describes a **Beatrice V2 CPU** engine alongside MeanVC2,
with **prepared/compatible models** (not zero-shot), sourced from
`Project-Beatrice-V2/beatrice-voice-models`.

### 5.2 What can be verified

Verified 2026-11-24:

* At the time of verification, `https://github.com/Project-Beatrice-V2/beatrice-voice-models`
  (and the exact-cased variant) returned **404** through both `github.com` and
  the GitHub API, even though the organisation listing still advertises the
  name. The model repository is therefore **not reliably inspectable**: no
  README, no license file, no model format, no runtime contract.
* The `Project-Beatrice-V2` organisation is a third-party GitHub organisation
  (India, created 2026-06-25, unverified), not the original Project Beatrice
  (`prj-beatrice.com`, Japan).
* Its public repos claim MIT, but those are wrappers/trainers/GUIs; the
  underlying Beatrice engine and model terms are not established by those
  licenses.
* The only verifiable Beatrice distribution used by a mainstream project is
  **w-okada/voice-changer's Beatrice API (1.1.0 JVS Corpus Edition)**. Its
  README states, verbatim:
  * “COMMERCIAL USE IS PROHIBITED.”
  * Redistribution beyond the scope of copyright law requires **prior
    permission from Project Beatrice**.
  * The JVS Corpus used for training is proprietary/non-commercial.
* w-okada's repository is MIT, but its `LICENSE-NOTICE` explicitly points to
  the Beatrice README for the Beatrice-specific terms. The repository license
  does not relicense the Beatrice engine.

There is no verified Windows CPU runtime, no verified model file format, and
no verified commercial redistribution grant.

### 5.3 Decision

**NO-GO for bundling.** The licensing analysis above was the Phase 1 gate and
is retained as background. Moonlight Studio still does not ship the Beatrice
runtime, models, or installers; the implemented engine only hosts a
user-supplied official VST3 and pack. See
[`beatrice-integration.md`](beatrice-integration.md) for the current
implementation.

Do **not** substitute a different model and label it Beatrice. That would be
exactly the "mocked engine" outcome the project rules forbid.

---

## 6. Required additive changes (Phase 2–6)

### 6.1 Domain and model

* `VoiceEngineCapabilities`: add optional fields with safe defaults:
  * `supportsCpu`, `supportsGpu`
  * `modelKind` (`zeroShotReference` / `preparedModel` / `effect` /
    `passthrough`)
  * `engineAvailability` is better kept in a separate probe/status object, not
    in `capabilities` (capabilities are static; availability changes).
* `VoiceProfile`: already has `engineId`; keep it.
* `VoiceProfileRecord`: add **optional** `engineId` defaulting to `'seed_vc'`.
  Missing key in old JSON must keep loading. Do not add Beatrice model fields
  until the licensing gate passes.

### 6.2 Engine manager and status

* Keep `EngineRegistry` as the only place that knows engine ids.
* Add a read-only `VoiceEngineStatus`/probe result (available, reason) that the
  UI can query without starting a worker.
* No runtime engine switching. The existing “settings apply on next Start”
  contract stays. A failed engine degrades to passthrough, not to another AI
  engine.

### 6.3 Settings and persistence

Add (with defaults, so old JSON parses):

* `VoiceMode.meanVc2` (persisted as `meanVc2`) and mapping
  `'meanvc2' <-> VoiceMode.meanVc2`.
* `VoiceSettings.meanvc2RepoPath` (empty = not configured).
* `VoiceSettings.meanvc2PythonExecutable` (separate venv from Seed-VC).
* `VoiceSettings.meanvc2Model` (`'120ms'` default, `'40ms'` for lower
  latency on faster CPUs).
* MeanVC2 is CPU-only; do not expose a CUDA choice for it.
* `settings_mapping.dart`: `engineSettings['meanvc2']` with the above.
* Keep every existing Seed-VC key and profile record untouched.

### 6.4 UI

* Voice Studio: add a MeanVC2 row only when the engine is implemented; add an
  environment section (repo, interpreter, model, probe result) and a reference
  picker; keep the Seed-VC section unchanged.
* `voiceModeForEngine`/`_modeLabel`/`_selectMode` must handle the new mode, or
  the UI will show “Original” for a saved MeanVC2 selection.
* Effects panel: the dropdown auto-populates from the registry; give the engine
  an honest name such as “MeanVC2 (local, CPU, zero-shot)” and do not imply
  cloud processing.
* Show the degraded warning with the reason returned by the worker.

### 6.5 Tests and measurement

Add:

* Engine unit tests: missing reference, missing repo, CPU-only policy,
  capabilities, `process` while not ready emits silence.
* Settings tests: round-trip and **old JSON** (no `meanVc2`, no `engineId`)
  still loads with defaults.
* Mapping tests: every `VoiceMode` maps to a registered engine and back.
* Session tests: failing MeanVC2 falls back to raw passthrough; non-selected
  engines spawn no worker; stop/dispose kills the worker.
* Worker tests: fake IPC handshake, degraded message, protocol framing.
* Regression: passthrough identity, DSP output, Seed-VC existing tests,
  capture frame assembly, virtual mic queue bound.
* Benchmark: real latency/CPU/RTF and mixed video+voice workload on target
  Windows hardware. Do not publish a number before this runs.

### 6.6 Explicitly not changed

* `app/lib/engines/voice/seed_vc/seed_vc_voice_engine.dart`
* `python/workers/voice_worker/main.py`
* `app/lib/engines/voice/realtime_effects/realtime_voice_effect_engine.dart`
* `app/lib/engines/voice/passthrough/passthrough_voice_engine.dart`
* `app/lib/infrastructure/audio/ffmpeg_audio_capture.dart`
* `app/lib/infrastructure/virtual_microphone/virtual_audio_cable_provider.dart`
* `app/lib/infrastructure/process/worker_manager.dart`
* `app/lib/infrastructure/ipc/worker_ipc_client.dart`
* `python/common/protocol/frames.py`, `messages.py`
* `docs/worker-protocol.md` (no new message types)

---

## 7. Go/no-go summary

| Item | Result |
| --- | --- |
| Add MeanVC2 without touching existing paths | **GO** |
| MeanVC2 CPU on Windows | **GO, subject to local measurement** |
| MeanVC2 bundling | **NO** (missing LICENSE file; user-supplied checkout) |
| Add Beatrice 2 (user-supplied official VST3/pack) | **GO** (implemented) |
| Bundle Beatrice runtime/models | **NO** (user-supplied only) |
| One engine at a time | Already enforced |
| Silent engine switching | Already prohibited; failures degrade to passthrough |
| Backward-compatible profiles/settings | Planned via optional fields and tolerant JSON |

Exit criteria for Phase 1: this document reviewed, and the MeanVC2 integration
design accepted. Phase 2 added capabilities/status and adapted the existing
engines with no behavior change. Phase 3 implemented the MeanVC2 worker. Phase
4 implemented the Beatrice 2 worker against the user-supplied official VST3.

**Phase 2 status (implemented):** `VoiceEngineCapabilities` now declares
`modelKind` / CPU / GPU expectations; `VoiceEngineStatus` and
`VoiceEngineProbe` provide a cheap availability check; `VoiceEngineManager`
owns the single active engine and preserves the passthrough fallback. Passthrough,
DSP, mock, and Seed-VC declare their metadata and probe availability without
changes to their processing paths. Regression tests cover one-engine
enforcement, start/mid-run failure fallback, and teardown of a failed worker.

**Phase 3 status (MeanVC2 implemented, not yet measured):**
`python/workers/meanvc2_worker/main.py` imports the user's own checkout and
drives `VCRunner(device="cpu")` with streaming 48 kHz ↔ 16 kHz resampling and
upstream's 2560-sample blocks. The Dart engine validates the reference,
checkout, and model before starting the worker, gives priming blocks input
credit, caps the backlog, and degrades to passthrough on failure. Settings and
the pipeline config carry the checkout, interpreter, and `40ms`/`120ms` choice
with backward-compatible defaults; profiles are shared with Seed-VC and no
existing voice path changed. Worker tests pass, and the Flutter suite covers
validation, metadata, persistence, and fallback. Still open: install the
checkout/checkpoints and measure cold load, time-to-first-output, RTF, CPU, and
a mixed video+voice session before advertising CPU performance. Setup and the
measurement checklist are in [`meanvc2-integration.md`](meanvc2-integration.md).

**Phase 4 status (Beatrice 2 implemented, not yet measured):**
`python/workers/beatrice_worker/main.py` hosts the official Beatrice 2 VST3
through `pedalboard`, writes the model TOML into the plugin's JUCE state,
maps voice/pitch/formant/gain parameters, and streams 48 kHz blocks. It
validates the VST, TOML, and five pack binaries, then rejects a silent load
before reporting ready. The Dart engine declares a prepared model (no reference
recording), buffers converted audio, gives priming blocks input credit, and
degrades to passthrough on failure or a 10-second output stall. Settings,
pipeline mapping, Voice Studio, Voice Library, and tests cover the new path
without changing existing engines. Still open: install the official VST3 and a
model pack, then measure cold load, time-to-first-output, RTF, CPU, and a mixed
session. Setup and the measurement checklist are in
[`beatrice-integration.md`](beatrice-integration.md).

---

## Appendix — evidence collected

Fetched 2026-11-24:

* `https://raw.githubusercontent.com/ASLP-lab/MeanVC2/main/README.md`
* `https://raw.githubusercontent.com/ASLP-lab/MeanVC2/main/requirements.txt`
* `https://raw.githubusercontent.com/ASLP-lab/MeanVC2/main/runtime/run_rt.py`
* `https://raw.githubusercontent.com/ASLP-lab/MeanVC2/main/runtime/src/speaker.py`
* `https://raw.githubusercontent.com/ASLP-lab/MeanVC2/main/runtime/src/dit.py`
* `https://huggingface.co/ASLP-lab/MeanVC2/raw/main/README.md`
* `https://api.github.com/repos/ASLP-lab/MeanVC2` (`license: null`)
* `https://raw.githubusercontent.com/w-okada/voice-changer/master/LICENSE`
* `https://raw.githubusercontent.com/w-okada/voice-changer/master/LICENSE-NOTICE`
* `https://raw.githubusercontent.com/w-okada/voice-changer/master/server/voice_changer/Beatrice/README.md`
* `https://api.github.com/orgs/Project-Beatrice-V2` and its repository listing
  (repos advertised, direct repository GET returns 404)
