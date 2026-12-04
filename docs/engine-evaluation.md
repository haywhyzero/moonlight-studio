# Engine Evaluation Notes

Updated from direct inspection of the actual upstream repos (cloned and
checked, not recalled from memory) — see each vendored engine directory
for the exact source. Re-check upstream before relying on any of this
long after this doc was written; repos change.

## Seed-VC — candidate reference-voice conversion engine
- Seed-VC is a research candidate only; no model, weights, inference code,
  or UI flow is currently integrated.
- The upstream repository is archived and GPL-3.0. Review code and weight
  licenses independently before adopting or distributing either.
- Upstream describes a 25M-parameter conversion network as "tiny", but the
  complete pipeline also loads a 300M-parameter XLS-R speech encoder and a
  vocoder. The tiny conversion checkpoint is 142 MB; the XLS-R checkpoint
  alone is about 1.27 GB, before dependencies and the other model files.
- The upstream inference code selects CUDA, then Apple MPS, then CPU. It does
  not use ONNX Runtime DirectML. The real-time GUI also calls CUDA events on
  its non-MPS path, so its CPU fallback needs a code fix before it can even
  be benchmarked there.
- Upstream strongly recommends a GPU for real-time conversion. Its published
  tiny-model result is on an RTX 3060 laptop (about 150 ms inference per
  180 ms block and 430 ms reported latency); it provides no CPU/Intel HD
  Graphics 515 result.
- Keep this an explicit reference-audio feature, separate from the default
  in-process DSP effects. Benchmark and validate memory use, latency, and
  audio quality on target hardware before claiming live conversion. The
  isolated CPU benchmark has not completed: installing the remaining
  dependencies stalled while fetching a 46.2 MB SciPy wheel, and the download
  remained at 0 bytes. No Seed-VC weights were downloaded and no inference
  benchmark ran.

## Downloading weights (automated)

`scripts/setup/download_<engine>_weights.py` automates the model downloads.
Run them where Hugging Face, Google Drive, and the OpenAI Whisper host are
reachable:

```
pip install -r python/requirements/download.txt
python scripts/setup/download_all_weights.py
```

or run one engine's script individually. Each script's docstring states
exactly which upstream repo/file it pulls from and what to do if a host
is unreachable. The scripts validate downloaded files; the MuseTalk setup
also verifies the official Whisper tiny checkpoint's SHA-256. These checks
do not validate model loading or inference.

## LivePortrait (KwaiVGI/LivePortrait)
- **License**: MIT. Vendored in full at
  `python/workers/liveportrait_worker/liveportrait/` (LICENSE included).
- **Weights**: the five required `.pth` checkpoints and five exported ONNX
  graphs are present. `DEPENDENCIES.txt` records file sizes and the export,
  parity, and runtime smoke-test status. Presence alone is not a performance
  guarantee.
- **Real API shape**: upstream `LivePortraitPipeline.execute()` is a
  batch/CLI pipeline, not a native live-frame API. The worker now has a
  persistent ONNX frame adapter that caches the avatar's appearance feature
  and motion state, animates only the aligned character crop, and pastes that
  crop back onto the unchanged avatar image/background.
- **Runtime**: the vendored architecture still uses PyTorch for model
  construction/export. `scripts/setup/export_liveportrait_onnx.py` exports
  the five local `.pth` checkpoints and checks each graph with ONNX plus a
  CPU Runtime comparison. PyTorch is confined to the separate, CPU-only
  Python 3.10 export environment; the app `.venv` remains ONNX Runtime only.
- **DirectML test**: the core ONNX graphs and landmark model have been run
  with ONNX Runtime on the current Intel HD Graphics 515 machine. The bundled
  InsightFace RetinaFace detector encounters a DirectML `Reshape_223` error
  and retries on CPU. Some core graphs use both DirectML and CPU nodes.
- **Animation status**: the persistent ONNX frame adapter and exported graphs
  are implemented. Recorded end-to-end smoke tests produced pose-driven
  output while preserving pixels outside the paste-back mask. The M3
  benchmark measured **51.8 s p50 per 288×288 frame** with the `auto`
  (DirectML) provider and 42.6 s–114.7 s per stage on CPU, against **84.9 s**
  to prepare. Earlier worker-level runs measured 50.4/47.4 s per frame; the
  621/95/198 s figures were cold, pre-export runs. This demonstrates portrait
  reenactment output, not identity face swapping or usable real-time
  performance. Keep the engine experimental and do not select it as a
  production real-time default. See
  `docs/perf/2026-11-17-liveportrait-auto.json` and
  `docs/perf/2026-11-16-hd515.json`.

## MuseTalk (TMElyralab/MuseTalk)
- **License**: MIT. Vendored at
  `python/workers/musetalk_worker/musetalk/` (LICENSE included).
- **Weights**: the expected model files are not present in the current
  worktree. `scripts/setup/download_musetalk_weights.py` fetches the
  Hugging Face models, face-parse-bisent from Google Drive, and the OpenAI
  Whisper tiny checkpoint.
- **Real-time claim**: the upstream repo does document a real-time mode,
  unlike LivePortrait — but its published fps benchmark is on an NVIDIA
  V100. Treat "real-time" as GPU-class hardware, not a low-end-CPU claim.
- **Integration state**: code is vendored, but the persistent-loop glue
  around `musetalk/models/unet.py` + `musetalk/whisper/` has not been
  written — needs real weights + GPU to do correctly. Currently reports
  `NotImplementedError` rather than faking output.

## Wav2Lip (Rudrabha/Wav2Lip)
- **License — read this before shipping**: no LICENSE file; the README
  states the repo "can only be used for personal/research/non-commercial
  purposes," with commercial use requiring direct contact with the
  authors. If Moonlight Studio's stream is ever monetized, revisit
  whether that counts as commercial use of this specific component.
- **Weights**: `wav2lip_gan.pth` is present in the current worktree;
  `scripts/setup/download_wav2lip_weights.py` fetches the exact file linked
  by the upstream README on Google Drive. The S3FD face-detection checkpoint
  is also present in the local Torch cache; upstream code downloads it there
  on first use.
- **Real API shape**: better than LivePortrait/MuseTalk here —
  `inference.py`'s `load_model()` function and the `Wav2Lip` class
  (`models/wav2lip.py`) are plain, reusable, not CLI-locked. The worker
  actually calls these directly. What's still missing is adapting the
  batch face-crop + mel-spectrogram preprocessing (`face_detect()` /
  `datagen()` in the vendored `inference.py`) to a single streaming
  frame — flagged with a clear `NotImplementedError`, not faked.
- **Pinned versions are old** (torch 1.1.0, numpy 1.17) — expect to need
  updated, compatible pins on a modern system; check the upstream repo's
  GitHub issues for community-maintained version fixes before assuming
  these exact pins install cleanly.

## MediaPipe
- Installed in the current .venv. The development motion tracker currently
  uses ONNX face detection and landmark inference. On Intel HD Graphics 515,
  detector inference falls back to CPU on the first request (about 12.8 s for
  a 640×360 frame, measured once); steady-state tracking is about 0.4 s per
  frame. The tracker now runs that first inference during startup warm-up
  instead of on a live frame. Real-face landmark accuracy is covered only by
  the worker's unit tests and still needs a visual check on the live camera.

## What "vendored" means here, precisely
Each engine's actual inference source code (not demo assets, not
training scripts, not pretrained weights) has been copied into
`python/workers/<engine>_worker/<engine>/` from the real upstream repo.
`requirements_upstream.txt` in each of those directories is the
untouched original for reference; `python/requirements/<engine>.txt` is
the version this project actually installs from, with notes on what to
install manually first (GPU-matched torch builds).

## What is not done, and why
Model availability varies by engine: LivePortrait and Wav2Lip files are
present locally, while MuseTalk assets are not. PyTorch is absent from the
app `.venv`; LivePortrait export uses a separate environment. Streaming
inference remains incomplete for MuseTalk and Wav2Lip. Seed-VC remains a
research candidate with no app integration or target-hardware benchmark.
