"""
Downloads all of MuseTalk's weights — reproducing exactly what
TMElyralab/MuseTalk's own download_weights.bat does, just as a
cross-platform Python script instead of a Windows batch file (their .bat
depends on the `hf` CLI shim being on PATH, which isn't guaranteed right
after `pip install`; calling huggingface_hub's Python API directly avoids
that).

Fetches, into python/workers/musetalk_worker/musetalk/models/:
    musetalk/            (TMElyralab/MuseTalk)
    musetalkV15/          (TMElyralab/MuseTalk)
    sd-vae/                (stabilityai/sd-vae-ft-mse)
    whisper/               (openai/whisper-tiny)
    dwpose/                (yzd-v/DWPose)
    syncnet/               (ByteDance/LatentSync)
    face-parse-bisent/     (Google Drive + a direct pytorch.org URL)

Usage:
    pip install -r python/requirements/download.txt
    python scripts/setup/download_musetalk_weights.py
"""

import hashlib
import os
import sys

import requests
from huggingface_hub import snapshot_download

MODELS_ROOT = os.path.abspath(os.path.join(
    os.path.dirname(__file__), "..", "..",
    "python", "workers", "musetalk_worker", "musetalk", "models",
))
WHISPER_TINY_URL = (
    "https://openaipublic.azureedge.net/main/whisper/models/"
    "65147644a518d12f04e32d6f3b26facc3f8dd46e5390956a9424a650c0ce22b9/tiny.pt"
)
WHISPER_TINY_SHA256 = "65147644a518d12f04e32d6f3b26facc3f8dd46e5390956a9424a650c0ce22b9"

# Pinned Hugging Face revisions (M13). Weights are loaded with
# torch.load(..., weights_only=True), but pinning the commit still stops a
# poisoned or rewritten repo from silently changing what we download. Bump
# these deliberately, never implicitly via "latest".
HF_REVISIONS = {
    "TMElyralab/MuseTalk": "c9ac4cdcedcae22c186fbbf67261961e246c4760",
    "stabilityai/sd-vae-ft-mse": "31f26fdeee1355a5c34592e401dd41e45d25a493",
    "openai/whisper-tiny": "169d4a4341b33bc18d8881c4b69c2e104e1cc0af",
    "yzd-v/DWPose": "1a7144101628d69ee7a3768d1ee3a094070dc388",
    "ByteDance/LatentSync": "405eda8eab9f65c1a6e0c292a5dee5a08089e2ae",
}


def hf(repo_id, subdir=None, allow_patterns=None):
    dest = os.path.join(MODELS_ROOT, subdir) if subdir else MODELS_ROOT
    os.makedirs(dest, exist_ok=True)
    revision = HF_REVISIONS.get(repo_id)
    if revision is None:
        raise RuntimeError(
            f"{repo_id} has no pinned revision in HF_REVISIONS; "
            "resolve the current commit and pin it before downloading."
        )
    print(f"Downloading {repo_id} @ {revision[:12]} -> {dest} ...")
    snapshot_download(
        repo_id=repo_id,
        revision=revision,
        local_dir=dest,
        local_dir_use_symlinks=False,
        allow_patterns=allow_patterns,
    )
    if allow_patterns:
        missing = [
            pattern for pattern in allow_patterns
            if not os.path.isfile(os.path.join(dest, pattern))
        ]
        if missing:
            raise RuntimeError(
                f"Download from {repo_id} completed without expected files: "
                + ", ".join(missing)
            )


def download_face_parse_bisent():
    dest = os.path.join(MODELS_ROOT, "face-parse-bisent")
    os.makedirs(dest, exist_ok=True)

    try:
        import gdown
    except ImportError:
        print("gdown not installed — pip install -r python/requirements/download.txt", file=sys.stderr)
        raise

    ckpt_path = os.path.join(dest, "79999_iter.pth")
    print(f"Downloading face-parse-bisent checkpoint -> {ckpt_path} ...")
    downloaded = gdown.download(
        id="154JgKpzCPW82qINcVieuPH3fZ2e0P812",
        output=ckpt_path,
        quiet=False,
    )
    if not downloaded or not os.path.isfile(ckpt_path) or os.path.getsize(ckpt_path) == 0:
        raise RuntimeError(f"Google Drive did not produce the checkpoint: {ckpt_path}")

    resnet_path = os.path.join(dest, "resnet18-5c106cde.pth")
    print(f"Downloading resnet18 backbone -> {resnet_path} ...")
    resp = requests.get("https://download.pytorch.org/models/resnet18-5c106cde.pth", stream=True)
    resp.raise_for_status()
    with open(resnet_path, "wb") as f:
        for chunk in resp.iter_content(chunk_size=1 << 20):
            f.write(chunk)
    if os.path.getsize(resnet_path) == 0:
        raise RuntimeError(f"PyTorch did not produce the ResNet checkpoint: {resnet_path}")


def download_whisper_tiny():
    dest = os.path.join(MODELS_ROOT, "whisper")
    os.makedirs(dest, exist_ok=True)
    target_path = os.path.join(dest, "tiny.pt")
    partial_path = target_path + ".part"
    print(f"Downloading OpenAI Whisper tiny checkpoint -> {target_path} ...")

    complete = False
    try:
        digest = hashlib.sha256()
        response = requests.get(WHISPER_TINY_URL, stream=True, timeout=(15, 120))
        response.raise_for_status()
        with open(partial_path, "wb") as checkpoint:
            for chunk in response.iter_content(chunk_size=1 << 20):
                if chunk:
                    digest.update(chunk)
                    checkpoint.write(chunk)
        if digest.hexdigest() != WHISPER_TINY_SHA256:
            raise RuntimeError("Whisper tiny checkpoint SHA-256 verification failed")
        os.replace(partial_path, target_path)
        complete = True
    finally:
        if not complete and os.path.exists(partial_path):
            os.remove(partial_path)


def main():
    os.makedirs(MODELS_ROOT, exist_ok=True)

    # MuseTalk's own script fetches v1.0 and v1.5 checkpoints from the same
    # repo into two different local subfolders via separate allow_patterns
    # calls — mirrored here rather than pulling the whole repo twice.
    hf("TMElyralab/MuseTalk", allow_patterns=["musetalk/musetalk.json", "musetalk/pytorch_model.bin"])
    hf("TMElyralab/MuseTalk", allow_patterns=["musetalkV15/musetalk.json", "musetalkV15/unet.pth"])
    hf("stabilityai/sd-vae-ft-mse", "sd-vae-ft-mse", allow_patterns=["config.json", "diffusion_pytorch_model.bin"])
    hf("openai/whisper-tiny", "whisper", allow_patterns=["config.json", "pytorch_model.bin", "preprocessor_config.json"])
    download_whisper_tiny()
    hf("yzd-v/DWPose", "dwpose", allow_patterns=["dw-ll_ucoco_384.pth"])
    hf("ByteDance/LatentSync", "syncnet", allow_patterns=["latentsync_syncnet.pt"])
    download_face_parse_bisent()

    print("\nAll MuseTalk weights downloaded into:", MODELS_ROOT)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:  # noqa: BLE001
        print(f"Download failed: {exc}", file=sys.stderr)
        print(
            "If huggingface.co is unreachable from your network, try setting\n"
            "HF_ENDPOINT=https://hf-mirror.com before re-running this script.",
            file=sys.stderr,
        )
        sys.exit(1)
