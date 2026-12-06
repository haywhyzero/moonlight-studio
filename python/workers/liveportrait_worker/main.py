"""
LivePortrait ONNX worker.

The offline exporter converts the bundled .pth checkpoints using an isolated
CPU-only PyTorch environment. At runtime this worker uses ONNX Runtime with
DirectML-first/CPU fallback, caches the uploaded avatar's appearance feature,
and pastes the generated face onto the live camera frame by default, so the
animated portrait keeps the real background. Set
MOONLIGHT_LIVEPORTRAIT_PASTE_TARGET=avatar to paste onto the uploaded portrait
instead (upstream LivePortrait's image-driven behaviour). The worker refuses
preparation until all required ONNX models exist. Full-frame inference and
performance still require local validation.

Run standalone:
    python main.py --port 8801
"""

import argparse
import asyncio
import base64
import logging
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "common"))

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "liveportrait"))

import websockets
from protocol import auth, frames, messages
from runtime import health

logger = logging.getLogger(__name__)
WEIGHTS_ENV = "MOONLIGHT_LIVEPORTRAIT_WEIGHTS"
DEFAULT_WEIGHTS_DIR = os.path.join(os.path.dirname(__file__), "liveportrait", "pretrained_weights")
WEIGHTS_DIR = os.environ.get(WEIGHTS_ENV, "").strip() or DEFAULT_WEIGHTS_DIR
SOURCE_DIR = os.path.join(os.path.dirname(__file__), "liveportrait", "src")
CODE_VENDORED = os.path.isdir(SOURCE_DIR)
CORE_ONNX_MODELS = (
    "appearance_feature_extractor.onnx",
    "motion_extractor.onnx",
    "warping_module.onnx",
    "spade_generator.onnx",
    "stitching_retargeting_module.onnx",
)
ONNX_FRAME_ADAPTER_IMPLEMENTED = True


def _core_onnx_models_missing() -> list[str]:
    return [
        name for name in CORE_ONNX_MODELS
        if not os.path.isfile(os.path.join(WEIGHTS_DIR, "liveportrait", name))
    ]


def _onnx_inference_blockers() -> list[str]:
    blockers = _core_onnx_models_missing()
    if not ONNX_FRAME_ADAPTER_IMPLEMENTED:
        blockers.append("ONNX frame inference adapter is not implemented")
    return blockers


_adapter = None


def _ensure_adapter():
    global _adapter
    if _adapter is None:
        from onnx_adapter import LivePortraitOnnxAdapter

        _adapter = LivePortraitOnnxAdapter()
    return _adapter


async def handle(websocket):
    async for raw in websocket:
        frame = frames.receive(raw)
        msg_type = frame.get("type")

        if msg_type == "init":
            health.ready()
            continue

        if msg_type == "prepare":
            blockers = _onnx_inference_blockers()
            if not CODE_VENDORED or blockers:
                await websocket.send(messages.encode({
                    "type": "prepare_result",
                    "success": False,
                    "cacheData": {},
                    "error": (
                        "ONNX LivePortrait is not ready. Export the bundled "
                        "checkpoints with scripts/setup/export_liveportrait_onnx.py. "
                        "Blockers: "
                        + ", ".join(blockers)
                    ),
                }))
                continue
            try:
                adapter = _ensure_adapter()
                await asyncio.to_thread(adapter.prepare, frame["imagePath"])
                await websocket.send(messages.encode({
                    "type": "prepare_result", "success": True, "cacheData": {}, "error": None,
                }))
            except Exception as exc:  # noqa: BLE001
                logger.exception("LivePortrait ONNX preparation failed")
                await websocket.send(messages.encode({
                    "type": "prepare_result", "success": False, "cacheData": {}, "error": str(exc),
                }))
            continue

        if msg_type == "frame":
            seq = frame["seq"]
            try:
                blockers = _onnx_inference_blockers()
                if blockers:
                    raise RuntimeError(
                        "ONNX LivePortrait is not ready. "
                        "Blockers: " + ", ".join(blockers)
                    )
                adapter = _ensure_adapter()
                if frame.binary:
                    frame_bgr = frames.bgra_to_bgr(
                        frame.payload, int(frame["width"]), int(frame["height"])
                    )
                    await asyncio.to_thread(
                        adapter.process_bgr, frame_bgr, encode_png=False
                    )
                    width, height = adapter.last_output_size or (None, None)
                    await websocket.send(frames.encode(
                        {
                            "type": "result",
                            "seq": seq,
                            "width": width,
                            "height": height,
                            "format": frames.FRAME_FORMAT_BGRA,
                        },
                        frames.rgb_to_bgra_bytes(adapter.last_output_rgb),
                    ))
                else:
                    out_bytes = await asyncio.to_thread(
                        adapter.process_frame, frames.payload_bytes(frame)
                    )
                    width, height = adapter.last_output_size or (None, None)
                    await websocket.send(messages.result(
                        seq,
                        base64.b64encode(out_bytes).decode("ascii"),
                        width,
                        height,
                    ))
            except Exception as exc:  # noqa: BLE001
                logger.exception("LivePortrait ONNX frame processing failed")
                await websocket.send(messages.error(str(exc)))
            continue

        if msg_type == "shutdown":
            break


async def main(port: int):
    health.loading_model()
    if not CODE_VENDORED:
        health.degraded("liveportrait source not vendored")
    elif _onnx_inference_blockers():
        health.degraded(
            "LivePortrait ONNX exports are missing; run the offline exporter"
        )
    health.ready()
    async with websockets.serve(auth.guard(handle), "127.0.0.1", port):
        await asyncio.Future()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    args = parser.parse_args()
    asyncio.run(main(args.port))
