"""
MuseTalk worker adapter.

WHAT'S ACTUALLY HERE:
  - Real MuseTalk source vendored at ./musetalk/ (MIT license,
    TMElyralab/MuseTalk) — the musetalk/ Python package (models, whisper
    audio-feature extraction, blending utils) plus configs/.
  - python/requirements/musetalk.txt has the real upstream pinned deps.
  - Weights are NOT included — hosted on Hugging Face
    (https://huggingface.co/TMElyralab/MuseTalk), a host this sandbox's
    network policy cannot reach. Download per the upstream README's
    "Download weights" section into ./musetalk/models/.

INTEGRATION STATE: MuseTalk's own real-time mode is a documented feature
of the upstream project (unlike LivePortrait's CLI-only interface), but
wiring it means driving musetalk/models/unet.py's UNet directly with
Whisper audio features (musetalk/whisper/audio2feature.py) in a
persistent loop — nontrivial glue code that needs the actual weights and
a GPU to write correctly and verify shapes against. Not attempted blind
here; this worker honestly reports NotImplementedError with a pointer to
exactly which vendored modules that glue code needs, rather than
guessing at an unverified integration.

Run standalone:
    python main.py --port 8802
"""

import argparse
import asyncio
import base64
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "common"))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "musetalk"))

import websockets
from protocol import auth, messages
from runtime import health

WEIGHTS_DIR = os.path.join(os.path.dirname(__file__), "musetalk", "models")
CODE_VENDORED = os.path.isdir(os.path.join(os.path.dirname(__file__), "musetalk", "musetalk"))


def _weights_installed() -> bool:
    return os.path.isdir(WEIGHTS_DIR) and any(
        os.path.isfile(os.path.join(WEIGHTS_DIR, f)) or os.path.isdir(os.path.join(WEIGHTS_DIR, f))
        for f in os.listdir(WEIGHTS_DIR)
    ) if os.path.isdir(WEIGHTS_DIR) else False


async def handle(websocket):
    async for raw in websocket:
        msg = messages.parse(raw)
        msg_type = msg.get("type")

        if msg_type == "init":
            health.ready()
            continue

        if msg_type == "frame":
            seq = msg["seq"]
            await websocket.send(messages.error(
                "MuseTalk model wiring not implemented yet — see this "
                "file's module docstring for exactly what's vendored "
                "(musetalk/models/unet.py, musetalk/whisper/) and what "
                "glue code still needs writing against real weights."
            ))
            continue

        if msg_type == "shutdown":
            break


async def main(port: int):
    health.loading_model()
    if not CODE_VENDORED:
        health.degraded("musetalk source not vendored")
    elif not _weights_installed():
        health.degraded("musetalk weights not installed")
    else:
        health.degraded("musetalk inference loop not wired yet — see module docstring")
    health.ready()
    async with websockets.serve(auth.guard(handle), "127.0.0.1", port):
        await asyncio.Future()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    args = parser.parse_args()
    asyncio.run(main(args.port))
