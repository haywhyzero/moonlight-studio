# Performance records

Every performance number quoted in the docs or UI must have a JSON record here.
Records are produced by `scripts/bench/bench_engines.py`; the harness and its
flags are documented in `scripts/bench/README.md`.

## Records

| File | What it measures | Machine | Key result |
|---|---|---|---|
| `2026-11-16-hd515.json` | LivePortrait end-to-end smoke run | m7-6Y75 / HD 515 | 84.9 s prepare, 50.4/47.4 s per frame |
| `2026-11-17-transport.json` | JSON+base64 vs binary frame transport | m7-6Y75 / HD 515 | Dart PNG encode 214 ms p50 → binary 1.30 ms p50 |
| `2026-11-17-inswapper-auto.json` | InSwapper stages, `auto` provider | m7-6Y75 / HD 515 | 10.47 s/frame p50, swap 9.42 s, peak 265 MB |
| `2026-11-17-inswapper-cpu.json` | InSwapper stages, `cpu` provider | m7-6Y75 / HD 515 | 56.58 s/frame p50, peak 899 MB |
| `2026-11-17-liveportrait-auto.json` | LivePortrait stages, `auto` provider | m7-6Y75 / HD 515 | 51.8 s/frame p50, 288×288, peak 138 MB |
| `2026-11-17-liveportrait-spade-cpu.json` | LivePortrait spade stage on CPU | m7-6Y75 / HD 515 | 42.6 s, 2.0× slower than DirectML |
| `2026-11-17-liveportrait-warping-cpu.json` | LivePortrait warping stage on CPU | m7-6Y75 / HD 515 | 114.7 s, 4.8× slower than DirectML |

## Rules

1. Record the machine, date, provider policy, and cold/warm state in the JSON.
2. Never edit a record after publishing it; add a new dated file instead.
3. Use one process per provider configuration: mixing DirectML and CPU in one
   process can reuse a session built under the other policy.
4. Summaries belong in `docs/engines.md`, `docs/engine-evaluation.md`, and
   `docs/hardware-requirements.md`; the JSON here is the source of truth.
