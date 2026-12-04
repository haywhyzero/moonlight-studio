# Identity Face-Swap Model Evaluation

**Status:** The app has an InSwapper-compatible ONNX worker/adapter.
InSwapper-128 and Buffalo L recognition ONNX weights have been downloaded to
the local, Git-ignored `models/faceswap/` directory and verified against
their published SHA-256 hashes. The worker successfully initializes the
swapper, recognizer, detector, and landmark models with DirectML and CPU
providers available. A real input-image face swap, output quality, and
performance have not yet been verified. This distinguishes identity face
swapping from LivePortrait portrait reenactment. The candidate facts below
come from upstream documentation/source and public model metadata, not
benchmarks on Moonlight Studio's hardware.

## Candidate comparison

| Candidate | Model/runtime facts | Pre/post-processing and companion models | Hardware/ONNX status | License and maintenance | Assessment |
|---|---|---|---|---|---|
| **MobileFaceSwap** | Paper reports a 0.50M-parameter identity-aware dynamic swap network and 0.33 GFLOPs per frame, with 224×224 aligned target crops. Its demo reports video inference and the authors claim mobile real-time capability; this is not a measurement on Moonlight's hardware. | Official test scripts use a separate 112×112 identity input/ArcFace ResNet, a landmark/detection model, facial alignment, mask generation, and compositing. The official README requires PaddlePaddle 2.1.2 and InsightFace 0.2.1, and points to Baidu/Google Drive checkpoints. Checkpoint sizes and their terms are not published in the README. | No official ONNX export documented. Source uses PaddlePaddle and `paddle.load`; converting the swap network and identity-conditioned parameters requires a proof of export, operator support, and numerical parity. CPU mode is present in the test script; DirectML is not. Windows CPU/DirectML inference is unverified. | Repository code has an Apache-2.0 `LICENSE`. The linked checkpoint and companion-model licenses/terms are not independently stated; do not infer them from the code license. Public repository/source is available, but checkpoint recency and maintenance should be checked before adoption. | **Best lightweight research lead**, not yet a production choice. Its small swap network does not represent the full pipeline cost. First verify checkpoint provenance, face models, CPU throughput, temporal stability, and ONNX export. |
| **InSwapper 128** | The public `inswapper_128.onnx` mirror reports a file size of 554,253,681 bytes (about 529 MiB); `128` describes the swap model's aligned face input size, not a 128 MB model. | Requires detection, face alignment, an identity embedding/recognizer, and compositing. The current app's face tracker is not an identity recognizer. An InsightFace `buffalo_l` package is documented at 326 MB, but is not automatically licensed by the ONNX file's mirror. | Model is already ONNX, which reduces conversion work, but CPU and DirectML inference have not been tested here. ONNX Runtime loading alone would not prove DirectML kernel coverage or acceptable CPU latency. Windows provider compatibility is unknown until actual inference is run. | InsightFace states that its Python library code is MIT, while pretrained models it provides are for non-commercial research. The HF artifact is a third-party mirror with no clear model license/provenance in its model metadata. Obtain explicit rights for both swap and recognition weights before shipping. | **Simpler ONNX integration, but not lightweight and has blocking model-license uncertainty.** Do not adopt from the mirror or distribute without documented rights. |
| **GHOST / SberSwap** | The upstream release's two-block generator is 513,995,014 bytes and the corresponding discriminator is 133,868,073 bytes. Release also includes one- and three-block variants. The repository does not publish a compact parameter-count claim suitable for comparing against MobileFaceSwap. | Requires face alignment, identity/ArcFace weights, antelope/SCRFD detection models, an eye-landmark model, and a super-resolution model. The release script downloads multiple generator/discriminator variants, not just the inference generator. | Repository requirements pin Torch 1.6 CUDA 10.1, ONNX Runtime GPU 1.4, MXNet CUDA 10.1, InsightFace 0.2.1, and old supporting packages; it mentions ONNX Runtime CPU as an alternative but provides no official end-to-end ONNX generator export or DirectML benchmark. CPU fallback is not evidence of usable CPU speed. | Repository code has Apache-2.0 license. Model checkpoints are separate assets; their distribution terms and training-data terms were not established in this review. Project sources/release date are old (2022); maintenance and compatibility are risks. | **Not a fit for the first low-resource path.** Too many large companion weights and a legacy, GPU-oriented dependency stack. |
| **LivePortrait** | Existing project assets include exported ONNX graphs and a worker adapter. Recorded end-to-end smoke tests animate a prepared portrait from driving motion and preserve the background outside the paste-back mask. | Uses a prepared avatar/appearance feature, motion extraction, alignment/cropping, warping, generation, and paste-back; it is not reference-identity replacement. It uses face detection/landmark preprocessing. | ONNX Runtime DirectML/CPU code exists. On the tested Intel HD Graphics 515 machine, recorded initial setup/preparation/frame times were 621/95/198 seconds and repeated-run times were 129/31/92 seconds. It is not real-time on this system. | Vendored LivePortrait code is MIT. Verify individual checkpoints and bundled third-party model licenses before redistribution. | **Keep as a separate experimental portrait-animation capability. Not a face-swap candidate.** |

## Unmeasured criteria and caveats

No candidate has measured peak memory, complete-pipeline CPU/DirectML latency,
or real-time temporal stability on the target Intel HD Graphics 515 machine.
Model loading/inference success and provider availability are also unverified
for all swap candidates. Public image/video examples and research claims are
not substitutes for a same-input benchmark.

MobileFaceSwap's paper provides compute and quality claims but not the
checkpoint byte sizes or the full detector/recognizer memory cost. InSwapper's
public HF mirror reports a file size, but does not establish exact source,
license, target-provider compatibility, or runtime memory. GHOST's release
provides checkpoint sizes, but not a comparable full-pipeline performance
measurement. Verify the current maintenance state of each upstream repository
and exact dependency pins before adoption.

## Recommendation and next validation

There is **no production model/weight bundle selected** yet. MobileFaceSwap is the most
promising candidate by swap-network compute, but its additional identity and
landmark models, Paddle 2.1.2 runtime, unverified checkpoint terms, and lack
of a documented ONNX export prevent a responsible selection today.
InSwapper's existing ONNX format is attractive operationally, but its
checkpoint is large and licensing/provenance are not cleared. GHOST is not a
reasonable first implementation for the target hardware.

The current engine adapter implements the InsightFace InSwapper-128 input
contract and the UI accepts the swapper and recognizer ONNX paths. The default
files in `models/faceswap/` are 554,253,681 bytes (InSwapper-128, SHA-256
`e4a3f08c753cb72d04e10aa0f7dbe3deebbf39567d4ead6dce08e98aa49e16af`) and
174,383,860 bytes (Buffalo L recognizer, SHA-256
`4c06341c33c2ca1f86781dab0e829f88ad5b64be9fba56e56bc9ebdefc619e43`).
The project `.venv` has ONNX Runtime 1.23.0, ONNX 1.16.1, NumPy 1.26.4,
OpenCV 5.0.0, and scikit-image 0.24.0. The detector and 106-point landmark
ONNX files are bundled with the LivePortrait asset tree. No model is
downloaded at runtime.
The bundled InsightFace model terms remain non-commercial research only; users
must verify the terms for all model files and replace restricted weights when
their intended use requires it.

For the implemented adapter, validate end-to-end swaps with an
InSwapper-128-compatible ONNX swap model and an ArcFace-style ONNX recognizer,
and confirm the detector/landmark licenses for the intended use. The user
authorized these downloads for local non-commercial testing; the third-party
InSwapper mirror's provenance and model terms remain unclear, so do not
redistribute or use commercially without verifying rights. Benchmark the same
stills/frames on CPU and DirectML independently, reporting detector, identity
embedding, alignment, swap, compositing, total latency, initialization time,
memory, active provider, and output validity. Test temporal stability over a
short consented target clip. MobileFaceSwap remains a separate research lead
that would need its own adapter and a verified ONNX export.

No model is downloaded automatically and no benchmark numbers are claimed.

## Sources

- [MobileFaceSwap paper (arXiv 2201.03808)](https://arxiv.org/abs/2201.03808)
- [MobileFaceSwap repository README](https://github.com/Seanseattle/MobileFaceSwap)
- [MobileFaceSwap implementation](https://github.com/Seanseattle/MobileFaceSwap/blob/master/models/model.py)
- [InsightFace model documentation and model-license statement](https://github.com/deepinsight/insightface/blob/master/python-package/docs/model_zoo.md)
- [Public InSwapper 128 model metadata](https://huggingface.co/api/models/ezioruan/inswapper_128.onnx)
- [GHOST repository and ethics statement](https://github.com/ai-forever/ghost)
- [GHOST pinned requirements](https://github.com/ai-forever/ghost/blob/main/requirements.txt)
- [GHOST model-download script](https://github.com/ai-forever/ghost/blob/main/download_models.sh)
- [GHOST two-block model release](https://github.com/ai-forever/ghost/releases/tag/sber-swap-v2.0)
- [Moonlight Studio's recorded model inventory](../DEPENDENCIES.txt)
