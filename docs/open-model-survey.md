# Open-model survey: is there a local "Lucy"?

_Last checked: 2026-11-18._

Goal under test: animate an uploaded portrait with the user's live movement while keeping the
real camera background — i.e. a live identity/character swap of the whole frame, at webcam
frame rates.

Short answer: **no open-weight model does what Lucy 2.x does (live 1080p/30 fps whole-frame
video editing).** But the feature described above does not need a Lucy-class model: it is
portrait reenactment, and LivePortrait already does it. The blocker on this laptop is the
GPU, not missing model capability.

---

## 1. What Lucy actually is

| | Decart Lucy 2.x (product) | Lucy Edit Dev (open weights) |
|---|---|---|
| Type | Closed, API/product | Open-weight research model |
| Task | Live webcam → edited video, 1080p-class, ~30 fps | Offline text-guided video edit |
| Input | Video stream + prompt | 81 frames, 480×832 typical |
| Weights | Not released | 5B, Wan2.2-5B derivative |
| Licence | Commercial API terms | `lucy-edit-dev-model-non-commercial-license` |
| Speed | Real-time product | Diffusion sampling, seconds-to-minutes per clip |

Sources: <https://huggingface.co/decart-ai/Lucy-Edit-Dev>,
<https://huggingface.co/decart-ai/Lucy-Edit-1.1-Dev>,
<https://github.com/DecartAI/lucy-edit-comfyui>.

Lucy Edit Dev is the closest *open* thing Decart has published, and it is explicitly offline
and non-commercial. There is no open Lucy 2 checkpoint on Hugging Face.

## 2. The model that matches the stated goal already exists

**LivePortrait** (Kuaishou / KlingAIResearch) animates a still portrait from a driving video
or webcam: appearance from the uploaded image, motion (expression, head pose, eyes, lips)
from the user. That is the requested identity behaviour — the output keeps the portrait's
identity and takes the user's movement.

- Official speed: **12.8 ms/frame on an RTX 4090** with PyTorch — ~78 fps of model compute,
  comfortably inside a 30 fps budget before detection/paste-back/IO overhead.
- Repo: <https://github.com/KlingAIResearch/LivePortrait> (19.5k stars, code MIT).
- Licensing caveat: the code is MIT, but the bundled **InsightFace detection models are
  non-commercial**. Production/commercial shipping requires swapping the face detector.

Measured in this repo on the dev laptop (Intel HD 515): **~51.8 s/frame**, of which warping
23.9 s + SPADE 21.0 s. That is a hardware limit, not a model limit.

This repo already composites LivePortrait output back onto the **camera** frame
(`MOONLIGHT_LIVEPORTRAIT_PASTE_TARGET=avatar` restores upstream behaviour), handles
transparent PNG avatars, and sizes output to the camera. So the intended feature is
implemented; it is not yet fast on this machine.

## 3. Everything else that was checked

### Motion-driven portrait / character animation

| Model | What it really does | Live? | Hardware | Licence |
|---|---|---|---|---|
| **LivePortrait** | Portrait reenactment from a still image | Near-real-time on dGPU (12.8 ms/4090) | Any CUDA GPU; runs on CPU/iGPU slowly | Code MIT; InsightFace weights non-commercial |
| **Wan2.2-Animate-14B / Animate-2-14B** | Animation **and replacement** of a character in a video; background preserved; holistic body + expression | No — offline diffusion, preprocess + sampling, minutes per clip | 14B; single GPU with `--offload_model`, realistically 24 GB+; GGUF/NF4 variants exist | Apache-2.0 |
| **SCAIL-2** (`zai-org/SCAIL-2`) | End-to-end character animation + **cross-identity replacement**, pose-free, multi-character | No — 14B diffusion, 512p/704p, default 40 steps | 14B, single-GPU with offload; GGUF/MLX variants | MIT on HF / Apache-2.0 in repo |
| **MimicMotion / SCAIL-1 / MoCha** | Pose-guided human video generation | No | 14B-class | Mixed |
| **Krea Realtime 14B** | Streaming **video-to-video** restyle/edit with prompt; accepts webcam stream | 11 fps at 4 steps on a **B200** | Datacenter GPU (B200/H100) | Apache-2.0 |
| **StreamDiffusionV2** | Streaming video-to-video; reference configs run 480×832 @ 16 fps | Streaming, but high-end NVIDIA only, Linux | 1.3B causal DiT + DMD; needs modern NVIDIA GPU | Apache-2.0 |
| **MiniMax-H3 + Character-Swap LoRA** | Offline video generation / character swap | No | Very large; ComfyUI/quantised | `other` |
| **LiveAvatar (Alibaba-Quark)** | Audio-driven streaming avatar (talking head), infinite length | Streaming | Datacenter-class | Apache-2.0 |
| **Ditto / EchoMimic / InfiniteTalk** | Audio-driven talking heads | Some near-real-time | GPU | Mixed |

Key distinctions:

- **Wan-Animate and SCAIL-2 are the closest open equivalents of "replace the person in my
  video with my character".** Both keep the scene/background and copy motion from the driving
  video. Both are *offline* diffusion pipelines: you feed a video file, wait, and get a video
  file. Neither is a webcam filter.
- **Krea Realtime and StreamDiffusionV2 are the only open streaming video-to-video stacks**,
  and their published numbers are 11 fps on a B200 (Krea, 14B) and 480×832 @ ~16 fps
  (StreamDiffusionV2, 1.3B). Neither is 1080p30, and neither is identity-locked to a
  reference portrait without extra conditioning that is not part of the release.

### Real-time face swappers (the InSwapper family)

| Project | Scope | Real-time | Licence |
|---|---|---|---|
| InSwapper / `inswapper_128` (used here) | Face region only | Yes on dGPU; ~10.5–12 s/frame on this laptop's CPU fallback | Model weights non-commercial; user is licensing them |
| DeepFaceLive | Face only, webcam/video-call | Yes | GPL-3.0, repo **archived** (last push 2024-11) |
| FaceFusion | Face/head manipulation suite | Yes (GPU) | Custom `NOASSERTION` licence |
| VisoMaster | Face swap + editing GUI | Yes (GPU) | GPL-3.0 |
| Deep-Live-Cam | Face swap, one image | Yes (GPU); slow on CPU | AGPL-3.0 |

None of these animate the uploaded portrait as a whole subject — they paste a swapped face
into the live frame. That is why InSwapper felt wrong for this goal while LivePortrait fits.

### Audio-driven avatars

LiveAvatar, Ditto, EchoMimic, InfiniteTalk, Wan2.2-S2V drive a portrait from **speech**, not
from the user's movement. They solve a different product (talking presenter), so they are not
candidates here.

## 4. Why no open model is a drop-in Lucy

1. **Whole-frame diffusion at 30 fps is a compute problem, not a weights problem.** Krea
   Realtime needs a B200 for 11 fps at 14B/4 steps. Consumer GPUs are 10–30× short.
2. **Open streaming stacks are lower resolution.** StreamDiffusionV2's reference configs run
   480×832 @ 16 fps. Upscaling to 1080p does not restore detail that was never generated.
3. **Identity locking is not in the release.** Krea/StreamDiffusionV2 are prompt-conditioned
   restylers. Reference-identity conditioning (IP-Adapter/InstantID-style) is an add-on and
   flickers under motion; it is not the temporally coherent character replacement that
   Wan-Animate/SCAIL-2 produce offline.
4. **The offline replacements are minutes-per-clip.** Wan-Animate/SCAIL-2 are 14B diffusion
   models with multi-stage preprocessing (pose/mask extraction). Real-time streaming would
   need a causal/distilled retrain, which does not exist openly.

## 5. Cloud fallback, costed

Runpod on-demand, checked 2026-11-12 (<https://www.runpod.io/pricing>):

| GPU | Community | Secure | What it buys |
|---|---|---|---|
| RTX 3090 24 GB | $0.22/hr | $0.50/hr | LivePortrait well above 30 fps at 512 crop |
| RTX 4090 24 GB | $0.34/hr | $0.89/hr | Official LivePortrait 12.8 ms/frame |
| RTX 5090 32 GB | $0.69/hr | $1.39/hr | More headroom; 1080p paste-back |
| A100 80 GB | $1.19/hr | $2.09/hr | Wan-Animate/SCAIL-2 offline batches |
| B200 180 GB | $5.98/hr | $7.99/hr | Krea Realtime at 11 fps |

Implication: if the goal is *animate my portrait with my movement, keep my camera
background*, the cloud fallback is a **$0.22–0.34/hr GPU running LivePortrait**, not a
$6–8/hr B200 running a 14B video model. That is roughly two orders of magnitude cheaper per
hour than the Lucy-class route, and it is the same engine already integrated here.

If the goal later becomes *Lucy-style scene/outfit/whole-body edits*, that is a separate
offline feature (Wan-Animate-2 / SCAIL-2 batch jobs) or the Decart API — not a local
real-time mode.

## 6. Recommendation

1. **Keep LivePortrait as the live avatar engine** and finish the camera-background path
   (already verified: camera-sized output, four borders match the driving frame exactly).
2. **Treat speed as a hardware tier problem.** Tier A/B dGPUs should hit interactive rates;
   the HD 515 dev floor cannot. Measure on the user's real machine before optimising.
3. **For the cloud fallback, host LivePortrait, not a 14B diffusion model.** A 3090/4090 pod
   at $0.22–0.34/hr is enough for 30 fps.
4. **Only add Wan-Animate-2/SCAIL-2 as an offline "replace me in this clip" feature** if
   full-body/background-coherent replacement is wanted; budget 24 GB+ VRAM and
   minutes-per-clip.
5. **Licensing before shipping:** replace InsightFace detection models for commercial use,
   and keep InSwapper weights out of the bundle until licensed.

## 7. Evidence index

- LivePortrait project/speed: <https://liveportrait.github.io>
- LivePortrait repo + MIT/non-commercial InsightFace note:
  <https://github.com/KlingAIResearch/LivePortrait>
- Wan2.2-Animate model card (animation vs replacement, single-GPU, offload):
  <https://huggingface.co/Wan-AI/Wan2.2-Animate-14B>
- SCAIL-2 model card + license: <https://huggingface.co/zai-org/SCAIL-2>
- Krea Realtime (11 fps on B200, 4 steps):
  <https://huggingface.co/krea/krea-realtime-video>
- StreamDiffusionV2 (480×832, 16 fps, Linux/NVIDIA):
  <https://huggingface.co/jerryfeng/StreamDiffusionV2>
- Lucy Edit Dev (5B, offline, non-commercial):
  <https://huggingface.co/decart-ai/Lucy-Edit-Dev>
- MiniMax-H3 character-swap LoRA: <https://huggingface.co/akatz-ai/MiniMax-H3-Character-Swap-LoRA>
- LiveAvatar: <https://github.com/Alibaba-Quark/LiveAvatar>
- DeepFaceLive (archived, GPL-3.0): <https://github.com/iperov/DeepFaceLive>
- FaceFusion: <https://github.com/facefusion/facefusion>
- VisoMaster: <https://github.com/visomaster/VisoMaster>
- Deep-Live-Cam: <https://github.com/hacksider/Deep-Live-Cam>
- GPU pricing: <https://www.runpod.io/pricing>
