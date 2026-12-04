# Engines

## Interfaces

| Interface | Purpose | v1 implementations |
|---|---|---|
| `MotionTracker` | camera frame → `MotionData` | `MockMotionTracker`, `OnnxMotionTracker` (DirectML with CPU fallback; ~0.4 s per 640×360 frame after a one-time ~13 s warm-up) |
| `AvatarEngine` | processes a prepared portrait/identity on each camera frame | `MockAvatarEngine` (passthrough), `LivePortraitEngine` (experimental portrait reenactment; not real-time on tested hardware), `InSwapperEngine` (ONNX face swap; compatible local swap and recognition weights required) |
| `LipSyncEngine` | optional audio-driven mouth refinement | `MockLipSyncEngine`, `MuseTalkEngine`, `Wav2LipEngine` (both need setup) |
| `VoiceEngine` | live mic transformation | `MockVoiceEngine`, `PassthroughVoiceEngine`, `RealtimeVoiceEffectEngine` (real DSP, runs in-process), `SeedVcVoiceEngine`, `MeanVc2VoiceEngine`, `BeatriceVoiceEngine` (user-supplied local workers/VST3) |
| `VirtualCameraProvider` | publish frames as a system camera | `MoonlightVirtualCameraProvider` (own DirectShow filter over shared memory), `ObsVirtualCameraProvider` (OBS fallback/control plane) |
| `VirtualMicrophoneProvider` | publish audio as a system mic | `VirtualAudioCableProvider` (WASAPI render to `CABLE Input`; requires VB-CABLE) |

`InSwapperEngine` uses the selected reference image as the source identity
and swaps it onto the largest face detected in each camera frame; it does
not move or replace the camera background. It uses the repository's local
InsightFace detector/landmark ONNX files, plus compatible face-swap and
recognition ONNX files. The Models tab can download the 554 MB swap model
and the ArcFace recognition model from pinned community Hugging Face mirrors
into `%LOCALAPPDATA%\Moonlight Studio\engines\inswapper`; those weights are
**not** part of the repository and carry their own non-commercial licence, so
install them only if your use complies. Alternately, place licensed copies at
`models/faceswap/inswapper_128.onnx` and
`models/faceswap/recognition_model.onnx`, or select other paths in Effects;
the managed folder wins unless an explicit path is configured. With compatible weights
present, the current harness measures **10.47 s p50 per 640×360 frame**
(`docs/perf/2026-11-17-inswapper-auto.json`); the earlier worker-level probe
recorded 13.68 s because it timed the whole worker round trip including the
PNG payload and IPC, not just the pipeline stages. Either way it is functional
but far from real time here; the per-stage breakdown is below. Licensing and
asset caveats live in
`docs/face-swap-model-evaluation.md`. Without compatible local weights it
fails startup explicitly; `mock_avatar` remains the default. LivePortrait
animates a portrait using driving motion and remains separate from identity
swapping: the generated face is composited onto the live camera frame, so the
animated portrait keeps the room behind it. Set
`MOONLIGHT_LIVEPORTRAIT_PASTE_TARGET=avatar` before starting Studio to paste
onto the uploaded portrait instead (upstream LivePortrait's image-driven
behaviour, which keeps the portrait's own background). Models installs the
public ONNX exports and InsightFace detector in one click; the worker discovers
each graph's tensor names at load time, so the public graphs and locally
exported graphs both load.

## Measured per-stage cost (M3)

All numbers come from `scripts/bench/bench_engines.py` against the production
adapters on the development laptop (Core m7-6Y75, HD 515, 8 GB, Windows 10
22H2). Provider policy is `auto` (DirectML with CPU fallback) unless stated.
Raw records: `docs/perf/2026-11-17-*.json`.

### InSwapper — 640×360, 20 frames

| Stage | p50 | Share |
|---|---|---|
| Swap (alignment + inference + paste) | 9.42 s | 90% |
| — of which swap inference | 8.91 s | 85% |
| Face detection (`det_10g`) | 0.73 s | 7% |
| 106-point landmarks | 0.03 s | <1% |
| PNG encode / BGRA convert / decode | 0.22 s | 2% |
| **Total per frame** | **10.47 s** | |

Cold start: 212 s to create the runtime, 112 s to prepare the identity
reference, 10.9 s for the first frame. Peak RSS 265 MB. Only `det_10g` hit the
one-time DirectML → CPU fallback; the swap session ran on DirectML.

**Verdict.** The swap network owns the cost. Detection reuse or a lighter
detector (YuNet, `det_500m`) can remove at most the 0.73 s detection stage
(~7%), so the ≥3× target (10.47 s → 3.5 s) is unreachable with this
`inswapper_128` model on this GPU — the floor is the 8.9 s inference. Shipping
a faster path requires replacing the 554 MB model, not tuning the pipeline.
The documented floor is therefore: InSwapper stays usable-but-not-real-time on
Tier C, and the frame cap only prevents queueing. Detection is not reused
because the measured saving does not justify a tracker in the InSwapper
worker (decision recorded in the implementation plan).

Provider comparison (3 frames, `docs/perf/2026-11-17-inswapper-cpu.json`):

| | `auto` (DirectML) | CPU only |
|---|---|---|
| Total per frame | 10.47 s | 56.58 s (5.4× slower) |
| Swap inference | 8.91 s | 54.22 s |
| Detection | 0.73 s | 1.60 s |
| Create runtime (cold) | 212 s | 111 s |
| Prepare identity (cold) | 112 s | 15 s |
| Peak RSS | 265 MB | 899 MB |

DirectML is the right provider for the swap model. CPU warm-up is faster
because DirectML compiles/queues at session creation, which is also why the
first DirectML frame is not much slower than steady state. The per-model map
still matters for the detector on GPUs where `det_10g` needs the one-time
fallback.

### LivePortrait — 512×512, 5 frames

| Stage | p50 | Share |
|---|---|---|
| `warping_module` | 23.9 s | 46% |
| `spade_generator` | 21.0 s | 40% |
| Crop + face detection | 4.6 s | 9% |
| `motion_extractor` | 1.6 s | 3% |
| Paste-back | 0.16 s | <1% |
| `stitching_retargeting_module` | 0.02 s | <1% |
| Colour conversion + numpy glue | 0.73 s | 1% |
| **Total per frame** | **51.8 s** | |

Cold start: 132 s to create the adapter, 15.6 s to prepare the source portrait,
58.7 s for the first frame. Output is 288×288 inside a 512×512 working crop
(288×288 is that portrait's own size; with the default camera paste-back the
output is the camera frame size). Peak RSS 138 MB.

**Verdict.** Warping and spade are 87% of the frame, and both are *slower* on
CPU on this GPU: spade 42.6 s (2.0× slower) and warping 114.7 s (4.8× slower),
which takes the whole frame to 154.8 s. The default policy therefore stays
DirectML for all five models; per-model placement exists for GPUs where an
individual model behaves differently, not as a workaround for this one. At
51.8 s per frame LivePortrait runs at **0.019 fps**, far below the 0.5 fps
exit target on Tier C, so it stays experimental and off by default. Reaching
0.5 fps needs roughly a 26× faster machine or a smaller/quantized generator;
the 1 fps Tier A target is still an unmeasured Tier A claim (M8).

## ONNX provider policy and frame pacing

Both Python-backed avatar engines (and the ONNX motion tracker) accept an
`onnxProvider` setting (`auto`, `dml`, `cpu`) and an optional per-model map,
shown in Effects. `auto` is DirectML-first with a CPU fallback; choosing CPU
is useful when DirectML is slower for a specific model on a specific GPU.
The provider list is recorded in the benchmark JSON, so a performance claim
always names the provider it was measured on.

The pipeline also paces frames: `frameRateCap` (default:
`recommendedFps`) drops frames that arrive too early instead of queueing them.
Defaults are InSwapper 15 fps and LivePortrait 2 fps; `Unlimited` disables
pacing. On the dev laptop the engines are slower than their caps, so the caps
matter on faster hardware and for CPU-headroom reasons, not as a speed-up.

## Voice: DSP effects vs. voice cloning

`RealtimeVoiceEffectEngine` (pitch shift, robot, radio, echo) is plain
signal processing, not AI voice conversion. It can also synthesise quiet
rain, crowd, and wind ambience under the voice; those are environment
beds generated from noise, not sampled recordings. Never present the
engine in the UI as "AI voice cloning" — see the class docstring.

Seed-VC is implemented as a separate `seed_vc` engine and worker, but it is
not bundled: the user installs the GPL-3.0 checkout and model weights, and
Models creates its own Python environment with the matching packages. If that
environment is missing, the engine reports a degraded reason and microphone
passthrough continues. See `docs/seed-vc-integration.md` for installation,
licensing, and runtime caveats.

MeanVC2 is a separate `meanvc2` engine and worker that imports an upstream
checkout, but runs on the **CPU** only. Nothing is included in the installer
binary; the Models tab downloads the pinned checkout and its checkpoints,
creates the engine's Python environment, and writes the checkout path. Its
reference, interpreter, and `40ms`/`120ms` model are configured in Voice
Studio. See `docs/meanvc2-integration.md`.

Beatrice 2 is a separate `beatrice` engine and worker. It hosts the official
Beatrice 2 VST3 through `pedalboard` and reads a model pack, so it needs no
reference recording. Beatrice 2 is free to use, but the vendor terms prohibit
redistributing the plugin and model files. Models therefore downloads both the
official VST3 bundle and the official model pack directly from
`prj-beatrice.com`, writes their paths, and creates the `pedalboard`
environment. See `docs/beatrice-integration.md` for the VST/pack layout, voice
and pitch mapping, and fallback rules.

Voice engines declare static metadata through `VoiceEngineCapabilities`
(`modelKind`, `supportsCpu`, `supportsGpu`, reference requirement) and may
implement `VoiceEngineProbe` to report whether their local prerequisites exist
without starting a worker. `VoiceEngineManager` owns the single selected engine
and enforces the two product rules: only one engine processes the microphone,
and a failure degrades to raw passthrough inside the same session rather than
silently switching to another AI engine. It never probes or loads a model on
the audio path.

## The Effects panel only shows real engines

`mock_*` engines are intentionally hidden from the Effects panel — they
exist for tests and pipeline-plumbing checks, not for a person to
select expecting output. If you're editing bootstrap.dart and want a new
engine to appear in the UI, don't prefix its id with `mock_`.

## Adding a new engine

See `docs/adding-an-engine.md`.
