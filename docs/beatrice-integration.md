# Beatrice 2 integration

Beatrice 2 is the fifth voice path, next to passthrough, DSP effects, Seed-VC,
and MeanVC2. It converts the live microphone through the **official Beatrice 2
VST3**, hosted locally in Python with `pedalboard`, and uses a prepared model
pack instead of a reference recording.

Status: **implemented and unit-tested; real inference is not verified in this
repository.** The official VST3 bundle and model pack are not checked in, so
the tests cover validation, state handling, framing, and fallback rather than a
live conversion. Install the official assets and run the smoke test below
before advertising audio quality or latency.

## Why the VST and pack are user-supplied

Moonlight Studio does **not** bundle Beatrice's VST3, model packs, or `.bin`
weights. The worker hosts the official plugin as-is; it does not contain a
ported inference graph. You install the plugin and a pack yourself and point
Voice Studio at them.

The worker is `python/workers/beatrice_worker/main.py`. It supplies the model
selection, parameter mapping, streaming buffers, and honesty checks; the audio
conversion itself is the official VST.

## Install

1. Download the official Beatrice 2 VST3 for Windows from
   <https://prj-beatrice.com/> and extract the bundle somewhere stable, for
   example `C:\VST3\Beatrice.vst3`.
2. Download and extract an official model pack, for example
   `C:\VST3\models\beatrice_paraphernalia_jvs\`.
3. Create the interpreter the worker will use:

   ```powershell
   python -m venv C:\venvs\beatrice
   C:\venvs\beatrice\Scripts\activate
   pip install -r python\requirements\beatrice.txt
   ```

   `beatrice.txt` installs `pedalboard`, `numpy`, and `websockets`. The worker
   also imports the repository's shared `protocol`/`runtime` modules, so run it
   from this checkout.

The plugin is a bundle folder. On Windows the loadable binary is
`Contents\x86_64-win\*.vst3`; the worker accepts either the bundle folder or the
binary and resolves it. `pedalboard` cannot scan the bundle folder directly.

## Configure

In **Voice Studio** choose **Beatrice 2**, then set:

* **Beatrice VST3** — the bundle folder or its
  `Contents\x86_64-win\*.vst3` binary.
* **Model pack TOML** — the `beatrice_paraphernalia_*.toml` file, or the folder
  that contains it.
* **Python interpreter** — the venv `python.exe` from above. Empty or `python`
  means "whatever is on `PATH`".
* **Voice** — an ID from the pack's `[voice.N]` sections.
* **Your average pitch** — your speaking pitch in Hz (default `52.0`).
* **Formant shift** — `-2.0` to `+2.0` semitones in `0.5` steps.
* **Pitch offset** — `-12` to `+12` semitones.
* **Output gain** — `-60` to `+20` dB.

**Check environment** verifies the VST path, the TOML, the five official
`.bin` files next to it, and that the selected interpreter can import
`pedalboard`, without loading the model. A successful check also lists the
pack's voices and their average pitches.

`MOONLIGHT_BEATRICE_VST` and `MOONLIGHT_BEATRICE_MODEL` override the two paths
for worker launches; the app sets them from the settings above.

## Pack layout

The official pack ships one TOML and five binaries in the same folder:

```
beatrice_paraphernalia_*.toml
phone_extractor.bin
pitch_estimator.bin
speaker_embeddings.bin
waveform_generator.bin
embedding_setter.bin
```

The worker validates that all five `.bin` files are present before loading the
VST. It reads only the `[voice.N]` `name` and `average_pitch` keys for the UI;
the VST reads the full TOML itself. On Python 3.11+ it uses `tomllib`; on older
interpreters without `tomli` it falls back to a small parser for those
sections.

## How the model and parameters are applied

The model is **not** a VST parameter. The worker rewrites the plugin's
`raw_state` so the JUCE `IComponent` state entry with ID `1` contains the
absolute TOML path, then verifies the plugin retained it. This is why the VST
and pack must be the same official version.

The remaining controls are ordinary VST parameters:

| Control | VST parameter |
| --- | --- |
| Voice | `voice = "ID {index}"` |
| Pitch lock | `lock = "Average Source Pitch"` |
| Your average pitch | `average_source_pitch` |
| Formant shift | `formant_shift_st` |
| Computed shift | `pitch_shift_st` |
| Output gain | `output_gain_db` |
| Latency mode | `latency_reporting = "Off — Responsive"` |

Pitch shift follows the official GUI formula, rounded to the VST's
1/8-semitone step:

```text
pitch_shift = round(clamp(
  target_average_pitch + formant_shift - average_source_pitch + pitch_offset,
  -24, +24
) * 8) / 8
```

`target_average_pitch` comes from the selected `[voice.N]` entry.

## Data flow

```
mic @ 48 kHz
  → BeatriceVoiceEngine (Dart)          capture-sized f32le frames over IPC
    → beatrice_worker (Python)          buffers whole 480-sample blocks
      → official Beatrice 2 VST3        pedalboard, raw_state selects the pack
    ← audio_result @ 48 kHz             inputSamples + converted payload
  ← converted frames for the pipeline
```

* The VST runs at 48 kHz mono in fixed 480-sample (10 ms) blocks. Capture
  frames are buffered until a whole block is available; each consumed block
  yields exactly one output block.
* `inputSamples` releases the app's input credit even while the VST is priming.
  Before converted audio is available the engine emits **silence**, never the
  unconverted voice.
* The app allows one second of queued input and keeps at most two seconds of
  converted backlog; older audio is dropped so output stays aligned with the
  live microphone. The worker also bounds its own input buffer and drops the
  oldest samples after a stall.
* The worker reports a measured VST latency of 1728 samples at 48 kHz
  (36 ms). That is the plugin's reported figure, not an end-to-end session
  latency; add block buffering, IPC, and any pipeline queues when measuring.
* The official VST emits silence when the model path is wrong or the pack does
  not match the plugin. At load time the worker passes one second of a
  synthetic vowel through the VST and rejects a peak below `1e-3`, so a bad
  pack fails at start instead of streaming silence.

No existing path was modified: capture, passthrough, DSP, Seed-VC, MeanVC2, the
virtual microphone, `WorkerManager`, IPC framing, and the worker protocol are
unchanged.

## Worker protocol

The worker speaks the standard protocol in
[`worker-protocol.md`](worker-protocol.md), version 2:

* `init {backend: "beatrice", vstPath, modelPath, sampleRate, blockSize,
  voiceIndex, averageSourcePitch, formantShift, pitchOffset, outputGainDb,
  verifyOutput}` → `ready` with the resolved voices, parameters, sample rate,
  block size, and latency, or `degraded` with a reason.
* binary `audio` frames (`header + f32le`) → `audio_result` frames with
  `inputSamples` and the converted payload. A priming call may have
  `inputSamples` with an empty payload.
* `ping`, `shutdown`.

`READY` on stdout only means the localhost socket is listening. The VST scan,
state rewrite, pack validation, and verification probe happen after `init`.
The app waits up to two minutes for the socket and three minutes for `ready`
(configurable), then reports the worker log.

## Failure and fallback behaviour

* Missing VST, missing TOML, incomplete pack, missing `pedalboard`, a version
  mismatch, or a silent VST fail during startup. `StudioSession` keeps the
  microphone on raw passthrough and leaves video running.
* A conversion exception mid-session sends `degraded`; the engine stops
  forwarding audio and returns raw microphone frames.
* If no `audio_result` arrives for ten seconds, the engine marks itself
  degraded and falls back to passthrough.
* Only one voice engine processes the microphone. Selecting Beatrice is
  explicit; a failure never silently switches to Seed-VC, MeanVC2, or DSP.
* Beatrice profiles are not used: the voice is selected from the model pack, so
  Voice Library profiles apply only to Seed-VC and MeanVC2.

## What to measure

Before publishing numbers, record on the target machine:

1. Cold load time from `init` to `ready`, including the VST scan and pack load.
2. Time to first converted block after speech starts.
3. Steady-state real-time factor and dropped-sample count for a real pack and
   several voices.
4. CPU load and thermal behaviour with video capture and face swap also
   running.
5. Stability over a 30-minute session, including a model failure.

The 1728-sample figure above is the plugin's own latency report, not a
substitute for items 1–5. `scripts/bench/bench_beatrice.py` drives the real
worker with a VST and pack and records startup, load, first audio, RTF, and
dropped blocks:

```powershell
.\.venv\Scripts\python.exe scripts/bench/bench_beatrice.py `
    --vst C:\VST3\Beatrice.vst3 `
    --model C:\VST3\models\beatrice_paraphernalia_jvs\beatrice_paraphernalia_jvs.toml `
    --python C:\venvs\beatrice\Scripts\python.exe `
    --voice 0 --input C:\media\speech.wav --seconds 15 `
    --json docs/perf/<date>-beatrice-voice0.json
```

Use the interpreter that has `pedalboard` installed for `--python` if it is not
the default.

## Smoke test

```powershell
# Worker prerequisites, without a VST
.\.venv\Scripts\python.exe -m unittest python.tests.test_beatrice_worker -v

# Flutter: settings, engine validation, metadata, fallback
cd app
flutter analyze
flutter test
```

With the real assets installed, select Beatrice in Voice Studio, press **Check
environment**, then start a local session and speak. If the session stays on
passthrough, open the worker log from the Voice Studio notice and check the
`degraded` reason.
