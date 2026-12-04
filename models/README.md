# Models

This directory is the legacy developer location for downloaded model
weights, one subdirectory per engine. Nothing here is included in the
repository. Installed builds use the **Models** tab, which downloads
runtimes and weights under
`%LOCALAPPDATA%\Moonlight Studio\engines\<model-id>` and keeps each engine's
Python environment beside them. The catalog lives at
`app/assets/models/catalog.json`.

Expected developer layout once populated:

```
models/
├── liveportrait/    # see docs/engine-evaluation.md before downloading
├── faceswap/        # local InSwapper-compatible swap/recognition ONNX files
├── musetalk/
└── wav2lip/
```

For face swapping, the Models tab can download `inswapper_128.onnx` and the
ArcFace recognition model into the managed `inswapper` folder. Local
alternates can also live at `models/faceswap/inswapper_128.onnx` and
`models/faceswap/recognition_model.onnx`, or be chosen in the Effects panel.
Use only weights whose license and provenance permit your intended use.
The face-swap runtime requires the packages in
`python/requirements/faceswap.txt`; the existing detector and 106-point
landmark ONNX files live under the LivePortrait pretrained-weight directory
or the managed `face-tracker` folder.

The Models tab downloads, checks, and installs the runtimes and the engines
with a complete public artifact set:

* **Python runtime** — a compatible Python already on the PC (3.10–3.12) is
  used first. The portable 3.11 archive is a fallback for machines without
  Python and for the legacy Wav2Lip/MuseTalk pins, which stop at 3.11.
* **FFmpeg**, **Face tracker**, **InSwapper**, and **Seed-VC** — pinned
  archives or files from their upstream releases.
* **MeanVC2** — the pinned GitHub checkout, the official Hugging Face
  checkpoints, and a bundled 1.3 KB WavLM config.
* **Wav2Lip** — `wav2lip_gan.pth` from the Google Drive link in the upstream
  README. Per-frame streaming is still being wired, so the engine reports
  itself as not ready even after the checkpoint is installed. Wav2Lip is
  limited to personal, research, and non-commercial use by its own licence,
  so check that before monetizing a stream.
* **LivePortrait** — the public ONNX exports from
  `myn0908/Live-Portrait-ONNX` plus the InsightFace detector. The worker
  discovers each graph's tensor names at load time, so the public graphs and
  locally exported ones both work.
* **Beatrice 2** — the official VST3 bundle and model pack, downloaded
  directly from `prj-beatrice.com` with the same browser headers a normal
  download uses. The vendor terms prohibit redistributing the files, but
  downloading them into the user's own install is allowed.
* **VB-CABLE** — the official audio-driver pack, downloaded from VB-Audio and
  verified against its SHA-256. Models runs the vendor's signed setup through
  UAC, then detects the `CABLE` device. A reboot finishes the driver install.

**MuseTalk** still uses **Install from file** because its inference is not
wired into the app yet. Its model archive is not a drop-in replacement for
the missing streaming adapter.
