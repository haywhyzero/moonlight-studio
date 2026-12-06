"""
Wav2Lip worker adapter.

WHAT'S ACTUALLY HERE:
  - Real Wav2Lip source vendored at ./wav2lip/ (models/, face_detection/,
    audio.py, hparams.py, inference.py) from Rudrabha/Wav2Lip.
  - python/requirements/wav2lip.txt has the real upstream pinned deps —
    note they're old (torch 1.1.0, numpy 1.17) and may need adjusting for
    a modern environment; see that file's comments.
  - Weights are not in the setup. The Models tab downloads
    `wav2lip_gan.pth` into
    `%LOCALAPPDATA%\Moonlight Studio\engines\wav2lip\checkpoints` and the
    app passes it through MOONLIGHT_WAV2LIP_CHECKPOINT. A copy under
    ./wav2lip/checkpoints/ is still used as a developer fallback.

LICENSE FLAG (read this before shipping):
  Wav2Lip's README states the repo is for personal/research/non-commercial
  use only; commercial use requires contacting the authors. Re-check this
  if Moonlight Studio's stream is ever monetized.

INTEGRATION STATE: the checkpoint loads through the vendored `Wav2Lip`
class (models/wav2lip.py), but `Wav2LipAdapter.process()` still raises
NotImplementedError. The remaining work is the per-frame adaptation of
inference.py's batch pipeline: face crop/alignment, a sliding 16-frame
mel window, and paste-back into the full frame. Until that lands, the
worker reports "streaming pre/post-processing is not implemented" and the
engine stays experimental even when the checkpoint is installed. It has
NOT been run against real weights/GPU in this sandbox (no GPU here).

Run standalone:
    python main.py --port 8803
"""

import argparse
import asyncio
import base64
import io
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "common"))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "wav2lip"))

import numpy as np
import websockets
from protocol import auth, messages
from runtime import health

BUNDLED_CHECKPOINT = os.path.join(
    os.path.dirname(__file__), "wav2lip", "checkpoints", "wav2lip_gan.pth"
)
CODE_VENDORED = os.path.isdir(os.path.join(os.path.dirname(__file__), "wav2lip", "models"))


def checkpoint_path() -> str:
    """Prefer the model manager's copy, then the bundled worker copy."""
    configured = os.environ.get("MOONLIGHT_WAV2LIP_CHECKPOINT", "").strip()
    if configured and os.path.isfile(configured):
        return configured
    if os.path.isfile(BUNDLED_CHECKPOINT):
        return BUNDLED_CHECKPOINT
    return configured or BUNDLED_CHECKPOINT


def _weights_installed() -> bool:
    return os.path.isfile(checkpoint_path())


class Wav2LipAdapter:
    def __init__(self):
        import torch
        from models import Wav2Lip

        device = "cuda" if torch.cuda.is_available() else "cpu"
        checkpoint = torch.load(
            checkpoint_path(), map_location=device, weights_only=True
        )
        model = Wav2Lip()
        state_dict = checkpoint["state_dict"]
        # Wav2Lip checkpoints save keys prefixed with "module." (DataParallel)
        new_state = {k.replace("module.", ""): v for k, v in state_dict.items()}
        model.load_state_dict(new_state)
        self.model = model.to(device).eval()
        self.device = device

    def process(self, face_png_bytes: bytes, audio_pcm_bytes: bytes) -> bytes:
        # A real single-frame + audio-chunk forward pass needs Wav2Lip's
        # face-crop + mel-spectrogram preprocessing (see face_detect() and
        # audio.melspectrogram() in the vendored inference.py) applied
        # here before calling self.model(...). That preprocessing is
        # per-batch in the upstream script; adapting it to a single
        # streaming frame is the remaining wiring work — flagged rather
        # than faked. Until then, this raises clearly instead of
        # returning a silently-wrong frame.
        raise NotImplementedError(
            "Wav2Lip model loads correctly, but per-frame streaming "
            "pre/post-processing (face crop + mel spectrogram windowing) "
            "still needs to be adapted from the vendored inference.py's "
            "batch datagen() function. See this method's docstring."
        )


_adapter = None


def _ensure_adapter():
    global _adapter
    if _adapter is None:
        _adapter = Wav2LipAdapter()
    return _adapter


async def handle(websocket):
    async for raw in websocket:
        msg = messages.parse(raw)
        msg_type = msg.get("type")

        if msg_type == "init":
            health.ready()
            continue

        if msg_type == "frame":
            seq = msg["seq"]
            try:
                if not _weights_installed():
                    raise RuntimeError(
                        f"Wav2Lip checkpoint not found at {checkpoint_path()}. "
                        "Install the Wav2Lip model from the Models screen."
                    )
                adapter = _ensure_adapter()
                video_bytes = base64.b64decode(msg["video_payload_b64"])
                audio_bytes = base64.b64decode(msg["audio_payload_b64"])
                out_bytes = adapter.process(video_bytes, audio_bytes)
                await websocket.send(messages.result(seq, base64.b64encode(out_bytes).decode("ascii")))
            except Exception as exc:  # noqa: BLE001
                await websocket.send(messages.error(str(exc)))
            continue

        if msg_type == "shutdown":
            break


async def main(port: int):
    health.loading_model()
    if not CODE_VENDORED:
        health.degraded("wav2lip source not vendored")
    elif not _weights_installed():
        health.degraded("wav2lip checkpoint not installed")
    else:
        health.degraded(
            "wav2lip streaming pre/post-processing is not implemented"
        )
    health.ready()
    async with websockets.serve(auth.guard(handle), "127.0.0.1", port):
        await asyncio.Future()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    args = parser.parse_args()
    asyncio.run(main(args.port))
