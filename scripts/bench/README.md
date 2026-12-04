# Benchmarks

All performance claims in docs, UI, or the implementation plan must point to a
JSON file in `docs/perf/`.

## Rules

1. Benchmark the real worker/adapter, not a mock, for model timings.
2. Report p50 and p95 over at least 20 frames after warm-up, plus the first
   frame separately (it includes provider fallback/session warm-up).
3. Record machine details, runtime versions, input resolution, and provider
   list in the JSON. A number without that context is not a benchmark.
4. Run with the machine on AC power and no other inference workloads. Note any
   exception.
5. Keep the images used for benchmarking out of git; reference them by path and
   record their dimensions and SHA-256.

## Files

- `docs/perf/<date>-<machine>.json` — the raw result record.
- `docs/hardware-requirements.md` — generated summary (M8).

## Baseline

`docs/perf/2026-11-16-hd515.json` is the pre-optimization baseline on the
development laptop (Core m7-6Y75, HD 515, 8 GB, Windows 10 22H2). It was
produced by direct adapter/worker probes, including a full WebSocket run of the
LivePortrait worker. The recorded values are the reference for M2/M3
regressions.

Key baseline facts:

- InSwapper swap is **13.68 s p50** across 8 consecutive frames — a steady
  compute cost, not session warm-up.
- LivePortrait worker: **84.9 s** prepare, **50.4 / 47.4 s** per frame.
- Motion tracker: **12.8 s** first 640x360 frame (DirectML → CPU fallback),
  **0.4 s** afterwards.
- The `det_10g.onnx` DirectML failure (`Reshape_223`, `80070057`) happens once
  per process and is recovered by a CPU session.

## Harness (M3)

`scripts/bench/bench_engines.py` measures the real adapters/workers:

```powershell
.venv/Scripts/python scripts/bench/bench_engines.py inswapper `
    --frames 20 --resolution 640x360 `
    --json docs/perf/2026-11-17-inswapper-auto.json

.venv/Scripts/python scripts/bench/bench_engines.py liveportrait `
    --frames 5 --resolution 512x512 `
    --json docs/perf/2026-11-17-liveportrait-auto.json
```

- Stages: InSwapper reports detect, 106-point landmarks, swap inference,
  alignment/paste-back, PNG and BGRA encode, and PNG decode. LivePortrait
  reports each of the five ONNX models separately plus crop, paste-back, BGRA
  conversion, and "other" (colour conversion and numpy glue).
- The first call is recorded separately (`cold`) because it includes the
  one-time DirectML -> CPU fallback.
- Provider policy uses the same env vars as the app:
  `--provider auto|dml|cpu` and repeated `--model-provider model=cpu`.
- Each provider configuration needs a fresh process (ONNX sessions bind a
  provider at creation).
- `--frames` overrides the 20-frame default for engines that are minutes per
  frame on the dev floor; record the lower count in the JSON `args`.

Until the harness existed, ad-hoc probes had to follow the same recording
rules.

## Voice worker (MeanVC2)

`scripts/bench/bench_meanvc2.py` drives the real MeanVC2 worker over its
WebSocket protocol. Point it at a real checkout and run it with the MeanVC2
interpreter installed in that checkout (the app's `.venv` only needs numpy,
soxr and websockets):

```powershell
.venv/Scripts/python scripts/bench/bench_meanvc2.py `
    --repo C:\models\MeanVC2 `
    --python C:\models\MeanVC2\.venv\Scripts\python.exe `
    --reference C:\media\target.wav --model 40ms --seconds 15 `
    --json docs/perf/<date>-meanvc2-40ms.json
```

It records worker startup, cold model load, time to first converted audio,
processed audio, wall time, RTF, and the percentage of input blocks dropped by
the one-second credit rule. `--speed 0` switches from real-time pacing to
throughput mode. A degraded worker fails the run instead of producing numbers.

## Voice worker (Beatrice 2)

`scripts/bench/bench_beatrice.py` drives the real Beatrice worker with an
official VST3 bundle and model pack. The worker interpreter must have
`pedalboard` installed:

```powershell
.venv/Scripts/python scripts/bench/bench_beatrice.py `
    --vst C:\VST3\Beatrice.vst3 `
    --model C:\VST3\models\beatrice_paraphernalia_jvs\beatrice_paraphernalia_jvs.toml `
    --python C:\venvs\beatrice\Scripts\python.exe `
    --voice 0 --input C:\media\speech.wav --seconds 15 `
    --json docs/perf/<date>-beatrice-voice0.json
```

It records worker startup, VST/pack load (including the silence check), the
plugin's reported latency, time to first converted audio, processed audio, wall
time, RTF, and dropped input blocks. `--speed 0` switches to throughput mode;
`--source-pitch`, `--formant`, `--pitch-offset`, and `--gain` set the same
controls as Voice Studio. A degraded worker fails the run instead of producing
numbers.


## Recorded M3 runs (2026-11-17, dev laptop)

| File | Configuration | Used for |
|---|---|---|
| `2026-11-17-inswapper-auto.json` | 640×360, 20 frames, `auto` | InSwapper per-stage breakdown |
| `2026-11-17-inswapper-cpu.json` | 640×360, 3 frames, `cpu` | InSwapper provider comparison |
| `2026-11-17-liveportrait-auto.json` | 512×512, 5 frames, `auto` | Per-model LivePortrait breakdown |
| `2026-11-17-liveportrait-spade-cpu.json` | `spade_generator=cpu` | Spade provider comparison |
| `2026-11-17-liveportrait-warping-cpu.json` | `warping_module=cpu` | Warping provider comparison |

Reduced frame counts are deliberate: a 512×512 LivePortrait frame takes ~52 s
on DirectML here, so 20 frames would be a 20-minute run per provider variant.
The count is recorded in each file's `args`.
