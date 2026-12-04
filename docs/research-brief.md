# Moonlight Studio — live avatar pipeline: implementation brief and open-model survey

**Prepared:** 2026-11-19
**Purpose:** self-contained technical brief for an external research partner. It explains what is built, what was measured, what was discovered about InSwapper, and what the open-model landscape looks like for a "Lucy/Decart-like" offline alternative.
**Repo state:** one commit (`00b9de87`) plus a large uncommitted working tree. Nothing in this document depends on unmerged code being public; all paths are given so the claims can be re-checked later.
**Reading rule:** numbers marked **measured** come from dated JSON records in `docs/perf/`. Numbers marked **projected** are estimates from GPU class or vendor material and have not been run on the target hardware.

---

## 0. Executive summary

1. **Moonlight Studio is a Flutter (Windows-first) desktop app with a Python AI backend.** Its architecture rule is that no AI model is a hard dependency: every model sits behind an interface, and a mock passthrough engine can replace it.
2. **The live path is real.** FFmpeg captures a DirectShow webcam as raw BGRA, a latest-frame scheduler feeds a `StudioSession`, and output goes to the preview and to a user-mode DirectShow virtual camera. Audio goes through a voice DSP stage to a VB-CABLE render endpoint.
3. **Two different features were initially conflated:**
   - *Portrait reenactment*: animate an uploaded portrait with the user's movement, keeping the camera background. This is **LivePortrait**.
   - *Identity face swap*: replace the face in the live camera frame with another identity. This is **InSwapper**.
4. **InSwapper was integrated, benchmarked, and run end-to-end. That is where the mismatch became concrete.** InSwapper is a face-region identity swapper. It detects the largest face, aligns a 128×128 crop, swaps identity, and pastes the face back. It does not animate the uploaded portrait, transfer head pose from the portrait, preserve the portrait's hair/body/clothes, or composite a cut-out subject. It only edits the face box; the camera background survives because everything outside the face box is untouched.
5. **LivePortrait is the engine that matches the stated product goal**, and it is already integrated: appearance from the uploaded portrait, motion from the driving face, paste-back onto the live camera frame by default. On the Tier C dev laptop it is **51.8 s/frame (measured)**, which is a hardware limit, not a missing capability. Official speed is **12.8 ms/frame on an RTX 4090**.
6. **No open-weight model matches Lucy 2.x** (live, 1080p-class, ~30 fps, whole-frame video editing). The closest open streaming stacks are Krea Realtime 14B (11 fps on a B200 at 4 steps) and StreamDiffusionV2 (480×832 @ ~16 fps, Linux/NVIDIA). The closest open *character replacement* models (Wan2.2-Animate-14B, SCAIL-2) are offline diffusion pipelines that take minutes per clip.
7. **The practical conclusion:** the user's actual feature does not need a Lucy-class model. It needs LivePortrait on adequate hardware, or a cheap 3090/4090 cloud pod running LivePortrait, not a $6–8/hr B200 running a 14B video model.

---

## 1. Product goal

The desired user-visible behaviour, stated precisely:

> The user uploads a portrait. In a live call, the uploaded portrait's identity and appearance should move with the user's face and head — expression, blinks, head pose, mouth — while the real room behind the user stays visible, and the result is published as a normal webcam to Zoom/Meet/Discord.

Three properties matter and are easy to confuse:

| Property | Meaning | Which engine provides it |
|---|---|---|
| **Identity** | Who the output face looks like | InSwapper (source face embedding), LivePortrait (source portrait appearance) |
| **Motion** | How the output moves | InSwapper inherits the live face's motion because it edits the live face; LivePortrait explicitly transfers driving motion onto the source portrait |
| **Scene / body** | Background, hair, shoulders, clothes | InSwapper preserves the live camera scene including the user's body/hair; LivePortrait pastes a generated head/face crop, optionally masked by the portrait's alpha silhouette |

This distinction is the core of the brief. "Animate my portrait with my movement" is a *reenactment* problem. "Put someone else's face on me" is an *identity swap* problem. They produce superficially similar demos but have different failure modes, costs, and licences.

---

## 2. System architecture

### 2.1 Layering and the hard rule

The repository rule is:

> **No AI model is a hard dependency of the application architecture.**

```
app/lib/
├── app/            # theme, bootstrap (the single engine-registration point), root widget
├── core/           # errors, logging, lifecycle, performance, DI
├── domain/         # models, interfaces, pipeline, services — pure Dart:
│                   # no dart:io, no Flutter widgets, no engine-specific code
├── infrastructure/ # camera, audio, virtual devices, IPC, process management
├── engines/        # concrete adapters (mock / inswapper / liveportrait / ...)
└── features/       # UI (studio, avatars, audio, settings, diagnostics)
```

`domain/` knows only interfaces and engine-independent models:

- `MotionTracker`: camera frame → `MotionData`
- `AvatarEngine`: prepared portrait/identity + camera frame → output frame
- `LipSyncEngine`: optional audio-driven mouth refinement
- `VoiceEngine`: live mic transformation
- `VirtualCameraProvider`: publish frames as a system camera
- `VirtualMicrophoneProvider`: publish audio as a system mic

Nothing outside `engines/<category>/<name>/` may reference a concrete engine class or branch on an engine id. `app/lib/app/bootstrap.dart` is the single registration point; adding an engine is one registration line plus the adapter. `StudioSession`, the UI, and the compositor depend only on `AvatarEngine`.

The default pipeline is a camera passthrough (`mock_avatar`) plus real ONNX face tracking. Mock engines are hidden from the Effects panel; they exist for tests and plumbing checks.

### 2.2 Video pipeline

```
Webcam
  │  FFmpeg DirectShow → raw BGRA on stdout
  ▼
FfmpegCameraCapture  (640×360 @ 24 fps default)
  │
  ▼
CapturePipeline
  │  LatestFrameScheduler: serial processing, keep only the newest pending frame
  ▼
StudioSession.processVideoFrame
  │
  ├─ optional MotionTracker   (only if engine.capabilities.motionInput != none)
  ├─ AvatarEngine.process     (InSwapper / LivePortrait / mock)
  ├─ optional LipSyncEngine
  │
  ├─ preview stream
  └─ VirtualCameraProvider.pushFrame
        └─ shared-memory ring → native x64 DirectShow filter ("Moonlight Studio Camera")
```

Frame pacing happens inside `StudioSession` *before* tracking/inference: if a frame arrives earlier than the engine's cap, it is counted as dropped and discarded. Caps at or above 30 fps are treated as uncapped because capture itself is 24–30 fps. Defaults: InSwapper 15 fps, LivePortrait 2 fps, mock 30 (effectively uncapped). The cap is a ceiling, not a promise; on the dev laptop the engines are far slower than their caps.

The scheduler is deliberately lossy:

- while one frame is being processed, at most one newer frame is retained;
- each newer arrival replaces the retained frame and increments `droppedFrames`;
- stopping capture clears the pending frame and waits for the in-flight inference to finish before teardown.

This means latency stays bounded at "one frame behind" instead of growing an unbounded queue. On a slow engine the user sees a slideshow, but the UI stays responsive and Stop can take as long as the current inference.

### 2.3 Audio pipeline

```
Microphone → FFmpeg audio capture → VoiceEngine (DSP, in-process)
                                      ├─ local monitor
                                      └─ VirtualMicrophoneProvider
                                            └─ WASAPI render to VB-CABLE "CABLE Input"
```

Audio is optional. A missing or busy virtual cable produces a persistent degraded banner; video processing continues. The provider does not create a system microphone by itself — VB-CABLE must be installed. Independent-app delivery has not been verified on this machine.

### 2.4 Startup, teardown, and engine swapping

`StudioSession.start()` initializes every selected component fresh, in order:

1. motion tracker (only if the avatar engine declares a non-`none` motion input), including `warmUp()`;
2. avatar engine (`initialize`, then `prepareAvatar`, then `start`);
3. lip-sync engine (optional);
4. voice engine;
5. virtual camera;
6. virtual microphone (failure is non-fatal);
7. capture devices are then attached by `CapturePipeline`.

`stop()` tears everything down in reverse order through a best-effort collector: one failing component does not prevent the others from stopping, but the collected errors are rethrown after cleanup. Engines are initialized fresh on every Start, so changing a setting always takes effect. There is no mid-run hot-swap path; Stop → change → Start is the model, and it is fast enough.

A run generation counter prevents a frame that finishes after Stop from being published.

### 2.5 Camera capture

`FfmpegCameraCapture` runs FFmpeg's DirectShow input and parses raw BGRA from stdout:

```
ffmpeg -hide_banner -loglevel error -probesize 32 -analyzeduration 0 \
       -f dshow -rtbufsize 100M \
       -video_size <native mode> -framerate <native fps> \
       [-pixel_format <native pix_fmt>] -i video=<device> \
       [-vf scale=640:360] -pix_fmt bgra -f rawvideo pipe:1
```

At startup the app enumerates the camera's advertised modes and opens the closest one to 640×360@24. The scale filter is omitted when the native mode already matches, so the common case pays no scaling cost.

Frame assembly keeps raw chunks in a queue and copies once into the final buffer, instead of re-copying the accumulated buffer on every chunk (an earlier O(n²) pattern that pegged CPU/RAM). A frame's timestamp is when its first byte arrived, not when its last chunk was assembled.

FFmpeg prints `real-time buffer ... too full` when capture outruns consumption. The layer counts overruns and raises a degraded banner (cleared after ten quiet seconds) rather than silently dropping frames. Capture fps, frame age, queue depth, and overrun count are shown in the status bar. On the dev laptop FFmpeg sustained the DirectShow source at ~25–30 fps; capture is not the bottleneck.

An in-process Media Foundation backend is not justified yet: inference is the slow stage, not capture.

### 2.6 Flutter ↔ Python transport (protocol v2)

Heavy engines run as separate Python processes. Each is a localhost-only WebSocket server (`127.0.0.1`), managed by `WorkerManager`, spoken to by `WorkerIpcClient`.

Two wire versions share the same port:

**v2 (default) — one binary WebSocket message per frame:**

```
offset  size        field
0       4           header length N, u32 little-endian
4       N           UTF-8 JSON header
4+N     remaining   payload bytes
```

- Header is a normal protocol object: `type`, `seq`, plus engine fields.
- Video payload is raw `bgra8888`, `width * height * 4` bytes, no row padding, alpha = 255.
- Limits: header ≤ 64 KiB, payload ≤ 64 MiB; both sides reject larger messages instead of allocating unbounded memory.
- Unknown header fields are tolerated for forward compatibility.

**v1 (fallback) — one text JSON message:** video bytes are PNG-compressed and base64-encoded in `payload_b64`. Control messages (`init`, `prepare`, `shutdown`) are always text JSON in both versions; only pixel-bearing frames use binary framing. The engine setting `transport: json` selects v1 for A/B measurement.

Size math: a 640×360 BGRA frame is **921,600 bytes**. The same frame as PNG is ~220 KB, but producing it costs a pure-Dart PNG encode on the UI isolate plus base64 expansion (~293 KB of text). Measured transport record: Dart PNG encode **214 ms p50** → binary send **1.30 ms p50**. v2 moves 921 KB over loopback (~1 ms) with one copy per side and no compression work.

If an engine receives a frame that is not raw BGRA (e.g. a PNG produced by another engine), it falls back to the v1 PNG+base64 path even in binary mode; relabelling compressed bytes as raw pixels would corrupt them.

Workers also print plain-text status lines to stdout for `WorkerManager`'s state parser: `LOADING_MODEL`, `READY`, `PROCESSING`, `DEGRADED`. A `FATAL ...` line or a traceback marks the worker failed. `waitUntilReady()` waits for `READY`; a degraded worker is not accepted for an engine that must produce output.

Current v2 support:

| Worker | v2 request | v2 reply |
|---|---|---|
| `motion_worker` | raw BGRA | text JSON (`motion_result`) |
| `faceswap_worker` | raw BGRA | raw BGRA |
| `liveportrait_worker` | raw BGRA | raw BGRA |
| `wav2lip_worker` | v1 only (video + audio payloads) | v1 |
| `musetalk_worker` | v1 only (not implemented) | v1 |
| `voice_worker` | audio-only; not part of frame transport | v1 |

Wav2Lip's two-payload frame does not fit the single-payload v2 message yet.

### 2.7 Capability gating

`AvatarEngineCapabilities` declares what an engine actually needs. The key field is `motionInput`:

```dart
enum MotionInput { none, landmarks, headPose }
```

`StudioSession` starts the motion tracker **only** when the selected engine declares a non-`none` input. InSwapper, LivePortrait, and mock all declare `none` because they derive face information from the camera frame themselves. Starting a second face-analysis process for them only added startup cost.

Other flags (`supportsGpu`, `supportsCpu`, `supportsMotionTransfer`, `supportsIdentitySwap`, `supportsAudioDrivenLipSync`, `supportsRealtime`, `recommendedWidth/Height/Fps`, `minimumMemoryMb`) drive UI wording, pacing, and diagnostics — not pipeline special-casing.

This fixed an earlier design where `!supportsIdentitySwap` was used as a proxy for "needs motion tracking", which was wrong for InSwapper.

### 2.8 ONNX provider policy

DirectML is not assumed to be faster. `python/common/onnx_session.py` reads:

- `MOONLIGHT_ORT_PROVIDER` = `auto` | `dml` | `cpu`;
- `MOONLIGHT_ORT_MODEL_PROVIDERS` = optional JSON map, e.g. `{"spade_generator": "cpu"}`.

The app writes these from each engine's `onnxProvider` / `onnxModelProviders` settings when spawning the worker. `auto` is DirectML-first with CPU fallback. Explicit `dml` fails loudly if DirectML is unavailable rather than silently running elsewhere. Per-model placement exists because one model can behave differently on one GPU.

Known concrete case: `det_10g.onnx` (the InsightFace detector) fails on DirectML with `Reshape_223, 80070057 The parameter is incorrect`. The session is rebuilt on CPU once per process; inference then succeeds. It is a recoverable fallback, not a crash.

### 2.9 Virtual camera and microphone

**Virtual camera.** `MoonlightVirtualCameraProvider` writes frames through Dart FFI into a named shared-memory ring. A user-mode x64 DirectShow source filter (`native/moonlight-vcam/`) reads it and exposes **"Moonlight Studio Camera"** to other apps.

- No kernel driver, no WDK.
- Development registration is per-user HKCU via `regsvr32`-equivalent, so no admin.
- Production installer will register for all users.
- The filter is x64-only; 32-bit apps do not see it.
- `ObsVirtualCameraProvider` remains as a fallback/control plane: its `pushFrame()` is a no-op, OBS receives video through a Window Capture, and the provider controls OBS's virtual camera over obs-websocket.

**Virtual microphone.** `VirtualAudioCableProvider` renders audio to the WASAPI endpoint `CABLE Input` (VB-CABLE). It requires VB-CABLE to be installed. The COM out-parameter ownership bug in this provider was fixed and verified with a real COM smoke run. Failure at startup or mid-run is reported as a degraded banner, never a video failure.

### 2.10 Errors and diagnostics

`PipelineHealth { ok | degraded | failed, stage, message, detail }` is exposed by `StudioSession`. `CapturePipeline` reports into it. Repeating the same failure does not flood the UI.

`SessionLog` writes to `%LOCALAPPDATA%\MoonlightStudio\logs\session-*.log`. "Copy diagnostics" saves `diagnostics-*.txt`. Worker stdout/stderr is captured with the last ~15 lines kept for error messages; ANSI colour codes are stripped.

A camera or virtual-device setup problem keeps its banner until it clears; a successful inference frame cannot hide a broken capture device.

### 2.11 What is deliberately not built

- No compositor/watermark stage in the live path.
- No model auto-download; weights live in Git-ignored `models/` and are user-provided.
- No mid-run engine hot-swap.
- No claim that a virtual camera is visible to Chrome/Zoom/Discord until it is validated on hardware. Local oracles so far are FFmpeg and a `vcam_probe` utility; the real conferencing-app matrix is an open test.

---

## 3. InSwapper: implementation and the discovery

### 3.1 What InSwapper is

InSwapper is an **identity face swapper**. Its job is:

> Given a source face image and a target image containing a face, generate the target image with the target face's pose/expression but the source face's identity.

The model operates on a small aligned face crop (128×128 for `inswapper_128`). Everything outside the face region is copied from the target image.

It is **not** a portrait animation model. It has no notion of the uploaded portrait's hair, body, clothes, background, or full head shape, and it does not transfer head pose from a source portrait. It uses a face-recognition embedding (ArcFace) as the identity condition, not an appearance feature volume.

### 3.2 Worker pipeline, step by step

`python/workers/faceswap_worker/main.py`:

1. **Validate local model files.** Required:
   - swapper: `models/faceswap/inswapper_128.onnx`
   - recognition: `models/faceswap/recognition_model.onnx`
   - bundled detector: `.../insightface/models/buffalo_l/det_10g.onnx`
   - bundled 106-point landmarks: `.../insightface/models/buffalo_l/2d106det.onnx`
   No model is downloaded by the app. Missing files fail startup with a human-readable message.

2. **Create runtime** (`create_runtime`):
   - `FaceAnalysisDIY` with `buffalo_l`, modules `detection` + `landmark_2d_106`, `det_size=(320,320)`, `det_thresh=0.15`, providers from the ONNX policy.
   - `ArcFaceONNX` recognizer.
   - `INSwapper` from the vendored InsightFace code path.
   All are `PickableInferenceSession` objects; DirectML-first with CPU fallback.

3. **Prepare identity** (`prepare_identity`):
   - decode the identity image;
   - detect all faces, keep the **largest** by bounding-box area;
   - run the recognizer to populate `normed_embedding`;
   - fail if no face or no embedding.
   The prepared object is kept in the worker for the session.

4. **Per frame** (`swap_frame`):
   - decode v2 raw BGRA (or v1 PNG);
   - detect faces, keep the largest target face;
   - if no target face: return the original frame unchanged (pipeline stays alive);
   - `swapper.get(image, target_face, source_face, paste_back=True)`:
     - align the target face to the model crop,
     - run the swap network conditioned on the source embedding,
     - paste the swapped crop back into the target image using the inverse alignment and a paste-back mask.

5. **Encode result**: raw BGRA in v2, PNG in v1; return real `width`, `height`, `format`.

6. **No face → original frame.** InSwapper is a face-region operation; the rest of the image is never touched.

### 3.3 Dart adapter

`app/lib/engines/avatar/inswapper/inswapper_engine.dart`:

- id `inswapper_onnx`, name "ONNX Face Swap (local weights required)".
- Capabilities: GPU + CPU, **identity swap true**, **motion transfer false**, realtime false, `motionInput: none`, recommended 512×512, 15 fps cap, minimum 3000 MB.
- Resolves model paths relative to the repo; refuses to start if either weight is missing.
- Allocates a loopback port, spawns the worker with `--swapper-model` / `--recognition-model`, waits for `READY`, connects.
- `prepareAvatar` sends `{"type":"prepare","imagePath":...}` and waits for `prepare_result` (2-minute timeout).
- `process` sends one binary frame and waits for `result` with a **3-minute timeout** (raised from 60 s because a CPU-fallback frame measured ~57 s and the old timeout turned a working frame into a false failure).
- `start()` refuses to run without a prepared identity; the UI says "Choose an identity image containing a clear face".
- Frames are logged with wall time; timeouts and failures are logged before rethrow.

### 3.4 Measured performance on the Tier C dev laptop

Machine: Intel Core m7-6Y75 (2C/4T), Intel HD Graphics 515, 7.88 GB RAM, Windows 10 Pro 22H2, ONNX Runtime 1.23.0, DirectML + CPU.

`docs/perf/2026-11-17-inswapper-auto.json` (20 frames, 2 warm-up, 640×360 driving frame):

| Stage | p50 | Share |
|---|---|---|
| Swap (align + inference + paste) | 9.42 s | 90% |
| — of which swap inference | 8.91 s | 85% |
| Face detection (`det_10g`) | 0.73 s | 7% |
| 106-point landmarks | 0.03 s | <1% |
| PNG encode + BGRA convert + PNG decode | 0.22 s | 2% |
| **Total per frame** | **10.47 s** | |

Other measurements:

| Metric | `auto` (DirectML) | CPU only |
|---|---|---|
| Total per frame p50 | 10.47 s | 56.58 s (5.4× slower) |
| Swap inference p50 | 8.91 s | 54.22 s |
| Detection p50 | 0.73 s | 1.60 s |
| Create runtime (cold) | 212 s | 111 s |
| Prepare identity (cold) | 112 s | 15 s |
| Peak RSS | 265 MB | 899 MB |

End-to-end worker run through the app path (warm):

- init **25.8 s**, prepare **21.6 s**, one frame **12.07 s**;
- `FRAME_OK ... 498x501 bgra8888` — output dimensions match the driving image, and the payload is raw BGRA v2.

The `Reshape_223` DirectML failure on `det_10g` appeared once per process and fell back to CPU, after which inference succeeded. This is why the provider policy is measured rather than "DirectML always".

### 3.5 What the InSwapper work proved

- The worker/IPC/virtual-camera plumbing is sound: a real model can be spawned, prepared, fed live-sized frames, and return real output with correct metadata.
- The measured cost is dominated by swap inference (85%), so a faster GPU is the only lever that materially changes it.
- **Product mismatch:** the output is the user's live face shape and expression with a different identity pasted in. The uploaded portrait contributes only a face embedding. Hair, body, clothes, and background remain the user's, and the portrait's own head shape/pose is not used.

That mismatch is what made the project re-evaluate the goal and land on LivePortrait as the actual "bring my portrait to life" engine.

### 3.6 Licensing

- InSwapper/`inswapper_128` weights are **non-commercial** in the upstream release. The project owner intends to license/bundle them properly; they must not ship unlicensed.
- The bundled InsightFace `buffalo_l` detector and 106-point landmark models are also non-commercial. Commercial shipping requires replacing the detector/landmark stack as well as licensing the swapper.
- The worker contains no download logic; weights are user-provided and Git-ignored.

---

## 4. LivePortrait: the engine that matches the goal

### 4.1 What it is

LivePortrait (Kuaishou / KlingAIResearch) is **portrait reenactment**. It extracts an appearance feature and source keypoints from a still portrait, extracts motion (rotation, expression, scale, translation, implicit keypoints) from each driving frame, warps the source feature with the driving keypoints, generates the reenacted face with a SPADE generator, and pastes the generated crop back into a full frame.

That is exactly the requested behaviour: identity/appearance from the uploaded portrait, motion from the user, background chosen by the paste target.

Official speed: **12.8 ms/frame on an RTX 4090** with PyTorch (from the project page). Repo code is MIT, but the bundled InsightFace detection models are non-commercial; a commercial build must replace the detector.

### 4.2 Runtime implementation

`python/workers/liveportrait_worker/`:

- `main.py` is the WebSocket server. It refuses preparation until all five ONNX exports exist:
  `appearance_feature_extractor`, `motion_extractor`, `warping_module`, `spade_generator`, `stitching_retargeting_module`.
- `onnx_adapter.py` holds persistent ONNX sessions (created once, reused for every frame) and all pre/post-processing.
- v2 frames are raw BGRA; the worker converts to BGR, runs inference, converts the RGB result back to BGRA, and replies with real output dimensions.
- v1 frames are PNG; the worker decodes and re-encodes PNG.
- The adapter is lazily created on first use and kept alive for the process.

`app/lib/engines/avatar/live_portrait/live_portrait_engine.dart`:

- id `liveportrait`, name "LivePortrait Portrait Animation (Experimental)".
- Capabilities: motion transfer true, identity swap false, `motionInput: none`, 512×512 recommended, 2 fps cap, minimum 6000 MB.
- `prepareAvatar` timeout 15 minutes (cold ONNX adapter creation is ~132 s on this laptop).
- Per-frame timeout 5 minutes.
- `process` still forwards coarse head pose in the header for diagnostics, but the worker derives motion from the frame itself; the tracker is not started.

### 4.3 Preparation and paste-back

Preparation:

1. Decode the avatar image. If it has alpha, composite over white for the RGB path **and keep the alpha channel**.
2. Crop the source portrait to the aligned 256×256 working crop; fail if no face.
3. Compute the paste-back mask for the source crop.
4. Warp the avatar's alpha into crop space and store it as `source_crop_alpha`.
5. Extract source motion/keypoints and the appearance feature; cache them for the session.
6. Reset the "first driving frame" baseline so motion is relative, not absolute.

Per frame:

1. Crop the driving frame; if no face, **pass the camera frame through unchanged** (looking away or a hand over the lens must not kill the stream).
2. Extract driving motion.
3. Transfer motion relative to the first driving frame: rotation composition, expression delta, scale ratio, translation delta; then run the stitching/retargeting module to correct keypoints.
4. Run `warping_module` with source feature + source/driving keypoints.
5. Run `spade_generator` to produce the reenacted face crop.
6. Composite.

Paste target is controlled by `MOONLIGHT_LIVEPORTRAIT_PASTE_TARGET`:

- `camera` (default) — the generated face is pasted with the **driving frame's own crop transform** onto the live camera frame, so the real room stays visible. The output is the camera frame's size.
- `avatar` — upstream image-driven behaviour: paste with the source portrait's transform onto the portrait. Useful for comparison and for a pure "talking portrait" output.

### 4.4 Alpha cut-out mask

For a transparent PNG avatar:

- RGB is composited over white so the model does not learn black fringes;
- the alpha channel is warped into crop space and multiplied into the LivePortrait paste mask.

Effect: the generated head is pasted only inside the portrait's silhouette, so the camera background shows around the head and shoulders instead of a rectangular portrait patch. For an opaque avatar the upstream mask is used unchanged.

This is a deliberate product behaviour: "cut-out avatar over my real room", not "rectangular sticker over my room".

### 4.5 Measured performance on the Tier C dev laptop

`docs/perf/2026-11-17-liveportrait-auto.json` (5 frames, 1 warm-up, 512×512 driving input, 288×288 portrait):

| Stage | p50 | Share |
|---|---|---|
| `warping_module` | 23.9 s | 46% |
| `spade_generator` | 21.0 s | 40% |
| Crop + face detection | 4.6 s | 9% |
| `motion_extractor` | 1.6 s | 3% |
| Paste-back | 0.16 s | <1% |
| `stitching_retargeting_module` | 0.02 s | <1% |
| Colour conversion + NumPy glue | 0.73 s | 1% |
| **Total per frame** | **51.8 s** | |

Cold path: adapter creation **132 s**, prepare **15.6 s** (up to **84.9 s** in the first end-to-end worker run on 2026-11-16), first frame **58.7 s**. Peak RSS 138 MB. That is **0.019 fps**, far below the 0.5 fps Tier C exit target.

The benchmark above used the avatar paste target (square portrait output). The default camera paste target is measured separately in §4.6; its per-frame model cost is the same, and only the compositing target/output size changes.

CPU-vs-DirectML for the two dominant stages:

| Stage | DirectML (p50) | CPU (p50) | CPU slowdown |
|---|---|---|---|
| `spade_generator` | 21.0 s | 42.6 s | 2.0× |
| `warping_module` | 23.9 s | 114.7 s | 4.8× |
| Whole frame with both on CPU | — | 154.8 s | — |

So the default policy stays DirectML for all five models; per-model CPU placement is for GPUs where an individual model behaves differently, not a workaround here.

### 4.6 End-to-end verification of camera compositing

A synthetic wide driving frame (640×360) was used to verify paste-back, because the available test portraits are square:

- output size equals the camera frame size (640×360);
- all four output borders match the driving frame independently: `max_abs_diff = 0.0` per border;
- with a transparent avatar, the cut-out alpha mask leaves camera pixels visible around the silhouette;
- with no face in the driving frame, the raw camera frame is returned.

This verifies the compositing path, not subjective quality or speed.

### 4.7 InSwapper vs LivePortrait

| | InSwapper (`inswapper_128`) | LivePortrait |
|---|---|---|
| Task | Identity swap in the face region | Portrait reenactment (appearance + motion) |
| Source contribution | ArcFace identity embedding | Appearance feature + source keypoints + source mask |
| What moves | The live face's own pose/expression, with swapped identity | The source portrait is driven by the live face's motion |
| Background | Live camera (face box only is edited) | Live camera (default paste target) |
| Hair/body/clothes | The user's | The user's outside the paste mask; the portrait's inside the generated crop |
| Portrait alpha | Not used | Used to restrict the paste mask |
| Per-frame cost on HD 515 | 10.47 s p50 | 51.8 s p50 |
| Realtime on dGPU | Yes (commonly used live) | Yes at ~12.8 ms/frame on RTX 4090 |
| Licence | Weights non-commercial; user licensing | Code MIT; InsightFace detector non-commercial |
| Matches "animate my portrait" | **No** | **Yes** |

---

## 5. Verification status

### Verified with real output

- FFmpeg DirectShow capture at 640×360 BGRA; framed assembly and timestamps.
- Latest-frame scheduling and drop counting.
- Protocol v2 binary frame round-trip, including BGRA size validation and real output dimensions.
- InSwapper worker startup, identity preparation, and per-frame swap on a real image; `FRAME_OK` with correct dimensions and format.
- InSwapper DirectML `Reshape_223` error is recoverable via CPU rebuild.
- LivePortrait ONNX preparation and per-frame inference on a real portrait.
- LivePortrait default camera paste-back: camera-sized output and exact border preservation on a synthetic wide frame.
- Transparent-avatar alpha mask restricts paste-back to the silhouette.
- No-face pass-through in both engines.
- Virtual camera shared-memory path and native filter registration; local pacing ~26–30 fps once a consumer connects.
- Virtual microphone COM out-parameter ownership fix, via a real COM smoke run.
- Flutter tests **59/59**, Python `unittest` **33/33**, `dart analyze lib test` clean except one pre-existing info in `compositor.dart`.

### Not verified

- Chrome / Zoom / Discord / Meet enumerating and consuming the virtual camera on this Windows 10 machine. Local oracles are FFmpeg and `vcam_probe`; the conferencing matrix needs the user's real hardware.
- Subjective visual quality of either engine (no side-by-side human evaluation recorded).
- Sustained live-camera run with audio and A/V drift measurement (M5).
- Tier A/B laptops: all performance numbers there are projections, not runs.
- Commercial licence clearance for InSwapper weights and for the InsightFace detector in LivePortrait.

---

## 6. The Lucy/Decart question

### 6.1 What Lucy is

| | Decart Lucy 2.x (product) | Lucy Edit Dev (open weights) |
|---|---|---|
| Type | Closed API/product | Open-weight research model |
| Task | Live webcam → edited video, 1080p-class, ~30 fps | Offline text-guided video edit |
| Input | Video stream + prompt | 81 frames, 480×832 typical |
| Weights | Not released | 5B, Wan2.2-5B derivative |
| Licence | Commercial API terms | `lucy-edit-dev-model-non-commercial-license` |
| Speed | Real-time product | Diffusion sampling, seconds-to-minutes per clip |

Sources: <https://huggingface.co/decart-ai/Lucy-Edit-Dev>, <https://huggingface.co/decart-ai/Lucy-Edit-1.1-Dev>, <https://github.com/DecartAI/lucy-edit-comfyui>.

Lucy Edit Dev is the closest *open* thing Decart has published. It is offline, 5B, non-commercial, and not a webcam filter. There is **no open Lucy 2 checkpoint**.

### 6.2 Why no open model is a drop-in Lucy

1. **Whole-frame diffusion at 30 fps is a compute problem, not a weights problem.** Krea Realtime needs a B200 for 11 fps at 14B/4 steps. Consumer GPUs are 10–30× short.
2. **Open streaming stacks are lower resolution.** StreamDiffusionV2's reference configs run 480×832 @ ~16 fps. Upscaling to 1080p does not restore detail that was never generated.
3. **Identity locking is not in the release.** Krea and StreamDiffusionV2 are prompt-conditioned restylers. Reference-identity conditioning (IP-Adapter/InstantID-style) is an add-on, flickers under motion, and is not temporally coherent character replacement.
4. **The offline replacements are minutes-per-clip.** Wan-Animate and SCAIL-2 are 14B diffusion models with multi-stage preprocessing (pose/mask extraction). Real-time streaming would need a causal/distilled retrain that does not exist openly.

### 6.3 Survey table

#### Motion-driven portrait / character animation

| Model | What it really does | Live? | Hardware | Licence |
|---|---|---|---|---|
| **LivePortrait** | Portrait reenactment from a still image | Near-real-time on dGPU (12.8 ms/4090) | Any CUDA GPU; runs on CPU/iGPU slowly | Code MIT; InsightFace weights non-commercial |
| **Wan2.2-Animate-14B / Animate-2-14B** | Animation **and replacement** of a character in a video; background preserved; holistic body + expression | No — offline diffusion, preprocess + sampling, minutes per clip | 14B; single GPU with `--offload_model`, realistically 24 GB+; GGUF/NF4 variants exist | Apache-2.0 |
| **SCAIL-2** (`zai-org/SCAIL-2`) | End-to-end character animation + cross-identity replacement, pose-free, multi-character | No — 14B diffusion, 512p/704p, default 40 steps | 14B, single-GPU with offload; GGUF/MLX variants | MIT on HF / Apache-2.0 in repo |
| **MimicMotion / SCAIL-1 / MoCha** | Pose-guided human video generation | No | 14B-class | Mixed |
| **Krea Realtime 14B** | Streaming video-to-video restyle/edit with prompt; accepts a webcam stream | 11 fps at 4 steps on a B200 | Datacenter GPU (B200/H100) | Apache-2.0 |
| **StreamDiffusionV2** | Streaming video-to-video; reference configs 480×832 @ 16 fps | Streaming, high-end NVIDIA only, Linux | 1.3B causal DiT + DMD; modern NVIDIA GPU | Apache-2.0 |
| **MiniMax-H3 + Character-Swap LoRA** | Offline video generation / character swap | No | Very large; ComfyUI/quantised | `other` |
| **LiveAvatar (Alibaba-Quark)** | Audio-driven streaming avatar (talking head), infinite length | Streaming | Datacenter-class | Apache-2.0 |
| **Ditto / EchoMimic / InfiniteTalk** | Audio-driven talking heads | Some near-real-time | GPU | Mixed |

#### Real-time face swappers (the InSwapper family)

| Project | Scope | Real-time | Licence |
|---|---|---|---|
| InSwapper / `inswapper_128` (used here) | Face region only | Yes on dGPU; 10.5–56.6 s/frame on this laptop | Weights non-commercial; user licensing |
| DeepFaceLive | Face only, webcam/video-call | Yes | GPL-3.0, repo archived (last push 2024-11) |
| FaceFusion | Face/head manipulation suite | Yes (GPU) | Custom `NOASSERTION` licence |
| VisoMaster | Face swap + editing GUI | Yes (GPU) | GPL-3.0 |
| Deep-Live-Cam | Face swap, one image | Yes (GPU); slow on CPU | AGPL-3.0 |

None of these animate the uploaded portrait as a whole subject; they paste a swapped face into the live frame.

#### Audio-driven avatars

LiveAvatar, Ditto, EchoMimic, InfiniteTalk, Wan2.2-S2V drive a portrait from **speech**, not from the user's movement. They solve a different product (talking presenter), so they are not candidates here.

### 6.4 Cloud fallback, costed

Runpod on-demand, checked 2026-11-12 (<https://www.runpod.io/pricing>):

| GPU | Community | Secure | What it buys |
|---|---|---|---|
| RTX 3090 24 GB | $0.22/hr | $0.50/hr | LivePortrait well above 30 fps at 512 crop |
| RTX 4090 24 GB | $0.34/hr | $0.89/hr | Official LivePortrait 12.8 ms/frame |
| RTX 5090 32 GB | $0.69/hr | $1.39/hr | More headroom; 1080p paste-back |
| A100 80 GB | $1.19/hr | $2.09/hr | Wan-Animate/SCAIL-2 offline batches |
| B200 180 GB | $5.98/hr | $7.99/hr | Krea Realtime at 11 fps |

If the goal is *animate my portrait with my movement, keep my camera background*, the cloud fallback is a **$0.22–0.34/hr GPU running LivePortrait**, not a $6–8/hr B200 running a 14B video model. That is roughly two orders of magnitude cheaper per hour, and it is the same engine already integrated here.

If the goal later becomes *Lucy-style scene/outfit/whole-body edits*, that is a separate offline feature (Wan-Animate-2 / SCAIL-2 batch jobs) or the Decart API — not a local real-time mode.

### 6.5 Conclusions

1. Keep LivePortrait as the live avatar engine; the camera-background path is implemented and compositing-verified.
2. Treat speed as a hardware-tier problem. Tier A/B dGPUs should hit interactive rates; the HD 515 dev floor cannot.
3. For a cloud fallback, host LivePortrait on a 3090/4090, not a 14B diffusion model.
4. Only add Wan-Animate-2/SCAIL-2 as an offline "replace me in this clip" feature if full-body/background-coherent replacement is wanted; budget 24 GB+ VRAM and minutes per clip.
5. Licensing before shipping: replace InsightFace detection models for commercial use, and keep InSwapper weights out of the bundle until licensed.

---

## 7. Where a new model would plug in

Adding an engine does **not** require touching the UI, the scheduler, or the virtual camera. The required surface is:

1. Implement `AvatarEngine` in `app/lib/engines/avatar/<name>/`:
   - `id`, `name`, `capabilities`;
   - `initialize(EngineConfig)`;
   - `prepareAvatar(AvatarSource)` (cache the result keyed by engine id; never write it back onto `Avatar`);
   - `start`, `process(frame, motion, audio)`, `stop`, `dispose`.
2. Register it in `app/lib/app/bootstrap.dart` (the one registration point).
3. Declare capabilities honestly:
   - `motionInput: none` if the engine analyses the camera frame itself (avoids spawning a second tracker);
   - `supportsIdentitySwap` vs `supportsMotionTransfer` for correct UI wording;
   - `recommendedFps` for pacing;
   - `minimumMemoryMb` for diagnostics.
4. If it is a Python worker:
   - expose a localhost WebSocket server speaking the envelope in `python/common/protocol/`;
   - accept v2 raw BGRA and reply with real `width`/`height`/`format`;
   - print `LOADING_MODEL` / `READY` / `PROCESSING` / `DEGRADED`;
   - fail startup with `FATAL ...` on stderr;
   - never download weights at runtime.
5. If it needs a new transport shape (e.g. two payloads like Wav2Lip), extend the protocol rather than silently reinterpreting fields.

The architecture is deliberately model-agnostic: a Lucy-class model, if one appears, becomes another adapter, not a rewrite.

---

## 8. Open questions for the research partner

1. **Streaming identity-locked editing.** Is there any open model or technique (2025–2026) that does reference-identity-conditioned, temporally coherent whole-frame editing at ≥15 fps on 8–24 GB VRAM? If yes, what is the evidence, and what is the minimum resolution at which it is honest?
2. **LivePortrait acceleration.** What is the most credible path from 51.8 s/frame on an HD 515 (and 12.8 ms/frame on a 4090) to interactive rates on consumer hardware: TensorRT, OpenVINO, ONNX quantization, reduced generator, or distillation? What speedup is realistic without visible quality loss?
3. **Small streaming DiT feasibility.** Could a ≤1B causal video model with reference conditioning run 512×512 @ 30 fps on a 4090 using DMD/distillation? Are there published numbers, not demos?
4. **Cloud architecture.** For a live avatar product, is per-session pod allocation the right model, or is a shared GPU with MPS/time-slicing plus WebRTC the better latency/cost trade-off? What latency budget should be assumed for camera → GPU → virtual camera?
5. **Licensing.** What is the cleanest commercial replacement for InsightFace `buffalo_l` detection/landmarks in LivePortrait (SCRFD, RetinaFace, YuNet, MediaPipe)? Which of those have commercially usable weights?
6. **Evaluation protocol.** How should "does this look like Lucy?" be measured beyond vibes — identity similarity, temporal flicker, lip-sync offset, head-pose error, background preservation, user study?
7. **InSwapper scope.** Assuming licensed weights, is InSwapper the right identity-swap component for a commercial product, or is there a better-licensed, better-quality swap model with a documented ONNX path?

---

## 9. Glossary

- **BGRA** — 4 bytes per pixel, blue/green/red/alpha, no row padding. The internal video currency.
- **DirectShow** — Windows media framework used both for camera capture and for the virtual camera filter.
- **DirectML** — Windows GPU acceleration backend for ONNX Runtime.
- **ONNX Runtime** — inference runtime used by the Python workers.
- **Latest-frame scheduler** — serial processor that keeps only the newest pending frame, bounding latency by dropping stale work.
- **Paste-back** — compositing a generated face crop back into a full frame using an inverse crop transform and a mask.
- **Motion input** — whether an avatar engine consumes externally tracked landmarks/head pose or derives motion itself.
- **Reenactment** — source appearance + driving motion.
- **Identity swap** — source identity + target pose/expression, face region only.
- **v2 / protocol v2** — binary WebSocket framing: `[u32 headerLen][JSON header][raw BGRA payload]`.

---

## 10. Evidence index

### Repo files (provenance)

| Path | Contents |
|---|---|
| `app/lib/app/bootstrap.dart` | Single engine-registration point |
| `app/lib/domain/pipeline/studio_session.dart` | Start/stop, capability gating, pacing, health, output fan-out |
| `app/lib/domain/pipeline/pipeline_config.dart` | Declarative engine wiring and per-engine settings |
| `app/lib/domain/models/engine_capabilities.dart` | `MotionInput`, capability flags |
| `app/lib/infrastructure/capture_pipeline.dart` | FFmpeg capture → scheduler → session |
| `app/lib/infrastructure/camera/ffmpeg_camera_capture.dart` | DirectShow capture, BGRA framing, overrun detection |
| `app/lib/infrastructure/latest_frame_scheduler.dart` | Lossy serial scheduler |
| `app/lib/infrastructure/process/worker_manager.dart` | Worker spawn, state parsing, teardown |
| `app/lib/infrastructure/ipc/worker_ipc_client.dart` | Localhost WebSocket client, v1/v2 |
| `app/lib/infrastructure/ipc/frame_transport.dart` | Frame send/decode, v2↔v1 fallback |
| `app/lib/engines/avatar/inswapper/inswapper_engine.dart` | InSwapper adapter, 3-minute frame timeout |
| `app/lib/engines/avatar/live_portrait/live_portrait_engine.dart` | LivePortrait adapter, 5-minute frame timeout |
| `python/workers/faceswap_worker/main.py` | Detect → swap → paste pipeline |
| `python/workers/liveportrait_worker/main.py` | LivePortrait WebSocket server |
| `python/workers/liveportrait_worker/onnx_adapter.py` | Persistent ONNX inference, camera paste-back, alpha mask |
| `python/common/protocol/frames.py` | v2 binary framing |
| `python/common/protocol/messages.py` | Protocol envelope and message types |
| `native/moonlight-vcam/` | User-mode x64 DirectShow virtual camera |
| `docs/architecture.md` | Layers, pipelines, transport, provider policy, pacing |
| `docs/engines.md` | Engine interfaces and measured stage tables |
| `docs/worker-protocol.md` | Full IPC contract and size limits |
| `docs/hardware-requirements.md` | Measured Tier C floor and projected tiers |
| `docs/face-swap-model-evaluation.md` | InSwapper/MobileFaceSwap/GHOST evaluation and licensing |
| `docs/open-model-survey.md` | Full Lucy/open-model survey with links |
| `docs/perf/*.json` | Dated benchmark records |

### Benchmark records

| File | What it measures | Key result |
|---|---|---|
| `docs/perf/2026-11-16-hd515.json` | Baseline smoke run | InSwapper 13.68 s p50; LivePortrait prepare 84.9 s, 50.4/47.4 s per frame |
| `docs/perf/2026-11-17-transport.json` | JSON+base64 vs binary transport | Dart PNG encode 214 ms p50 → binary 1.30 ms p50 |
| `docs/perf/2026-11-17-inswapper-auto.json` | InSwapper stages, `auto` provider | 10.47 s/frame p50; swap 9.42 s; peak 265 MB |
| `docs/perf/2026-11-17-inswapper-cpu.json` | InSwapper stages, CPU | 56.58 s/frame p50; peak 899 MB |
| `docs/perf/2026-11-17-liveportrait-auto.json` | LivePortrait stages, `auto` | 51.8 s/frame p50; warping 23.9 s + spade 21.0 s |
| `docs/perf/2026-11-17-liveportrait-spade-cpu.json` | SPADE on CPU | 42.6 s, 2.0× slower |
| `docs/perf/2026-11-17-liveportrait-warping-cpu.json` | Warping on CPU | 114.7 s, 4.8× slower |

### External references

- LivePortrait project/speed: <https://liveportrait.github.io>
- LivePortrait repo and licence note: <https://github.com/KlingAIResearch/LivePortrait>
- Wan2.2-Animate model card: <https://huggingface.co/Wan-AI/Wan2.2-Animate-14B>
- SCAIL-2 model card: <https://huggingface.co/zai-org/SCAIL-2>
- Krea Realtime: <https://huggingface.co/krea/krea-realtime-video>
- StreamDiffusionV2: <https://huggingface.co/jerryfeng/StreamDiffusionV2>
- Lucy Edit Dev: <https://huggingface.co/decart-ai/Lucy-Edit-Dev>
- MiniMax-H3 character-swap LoRA: <https://huggingface.co/akatz-ai/MiniMax-H3-Character-Swap-LoRA>
- LiveAvatar: <https://github.com/Alibaba-Quark/LiveAvatar>
- DeepFaceLive (archived, GPL-3.0): <https://github.com/iperov/DeepFaceLive>
- FaceFusion: <https://github.com/facefusion/facefusion>
- VisoMaster: <https://github.com/visomaster/VisoMaster>
- Deep-Live-Cam: <https://github.com/hacksider/Deep-Live-Cam>
- Runpod pricing: <https://www.runpod.io/pricing>
