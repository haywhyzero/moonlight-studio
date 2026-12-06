"""ONNX face-landmark worker using DirectML with CPU fallback."""

import argparse
import asyncio
import os
import sys

WORKER_DIR = os.path.dirname(__file__)
PYTHON_ROOT = os.path.abspath(os.path.join(WORKER_DIR, "..", ".."))
LIVEPORTRAIT_DIR = os.path.join(
    PYTHON_ROOT, "workers", "liveportrait_worker", "liveportrait"
)
WEIGHTS_ENV = "MOONLIGHT_FACE_TRACKER_WEIGHTS"
DEFAULT_WEIGHTS_DIR = os.path.join(
    LIVEPORTRAIT_DIR, "pretrained_weights", "insightface"
)
# The setup ships no weights. When the model manager installed a face-tracker
# or LivePortrait pack, the app points this at its InsightFace root.
WEIGHTS_DIR = os.environ.get(WEIGHTS_ENV, "").strip() or DEFAULT_WEIGHTS_DIR
sys.path.insert(0, os.path.join(PYTHON_ROOT, "common"))
sys.path.insert(0, LIVEPORTRAIT_DIR)

import cv2
import numpy as np
import websockets
from protocol import auth, frames, messages
from runtime import health
from onnx_session import execution_providers


def create_face_analyzer():
    from src.utils.dependencies.insightface.app import FaceAnalysis

    analyzer = FaceAnalysis(
        name="buffalo_l",
        root=WEIGHTS_DIR,
        allowed_modules=["detection", "landmark_2d_106"],
        providers=execution_providers(),
    )
    analyzer.prepare(ctx_id=0, det_size=(320, 320), det_thresh=0.15)
    return analyzer


def decode_frame(frame, width, height):
    """Decode a v1 PNG payload or a v2 raw BGRA payload into BGR."""
    if frame.binary:
        return frames.bgra_to_bgr(frame.payload, width, height)
    encoded = np.frombuffer(frames.payload_bytes(frame), dtype=np.uint8)
    image = cv2.imdecode(encoded, cv2.IMREAD_COLOR)
    if image is None:
        raise ValueError("Frame payload is not a decodable image.")
    return image


def track_face(analyzer, image_bytes, width, height):
    """v1 entry point: decode PNG bytes, then track."""
    image = np.frombuffer(image_bytes, dtype=np.uint8)
    decoded = cv2.imdecode(image, cv2.IMREAD_COLOR)
    if decoded is None:
        raise ValueError("Frame payload is not a decodable image.")
    return track_image(analyzer, decoded, width, height)


def track_image(analyzer, image, width, height):
    if image.shape[1] != width or image.shape[0] != height:
        raise ValueError(
            f"Frame dimensions do not match payload: expected {width}x{height}, "
            f"got {image.shape[1]}x{image.shape[0]}."
        )

    faces = analyzer.get(image)
    if not faces:
        return [], 0.0
    face = max(
        faces,
        key=lambda detected: float(
            (detected.bbox[2] - detected.bbox[0])
            * (detected.bbox[3] - detected.bbox[1])
        ),
    )
    landmarks = getattr(face, "landmark_2d_106", None)
    if landmarks is None or landmarks.shape != (106, 2):
        raise RuntimeError("InsightFace did not return 106 face landmarks.")

    normalized = np.empty_like(landmarks, dtype=np.float32)
    normalized[:, 0] = np.clip(landmarks[:, 0] / width, 0.0, 1.0)
    normalized[:, 1] = np.clip(landmarks[:, 1] / height, 0.0, 1.0)
    return normalized.reshape(-1).tolist(), float(face.det_score)


async def handle(websocket, analyzer):
    async for raw in websocket:
        frame = frames.receive(raw)
        msg_type = frame.get("type")

        if msg_type == "init":
            continue

        if msg_type == "frame":
            seq = frame.get("seq")
            try:
                width = int(frame["width"])
                height = int(frame["height"])
                image = decode_frame(frame, width, height)
                landmarks, confidence = await asyncio.to_thread(
                    track_image,
                    analyzer,
                    image,
                    width,
                    height,
                )
                await websocket.send(messages.encode({
                    "type": "motion_result",
                    "seq": seq,
                    "landmarks": landmarks,
                    "confidence": confidence,
                }))
            except (KeyError, TypeError, ValueError) as exc:
                await websocket.send(messages.encode({
                    "type": "error",
                    "seq": seq,
                    "message": str(exc),
                }))
            except Exception as exc:
                await websocket.send(messages.encode({
                    "type": "error",
                    "seq": seq,
                    "message": f"Face tracking failed: {exc}",
                }))
            continue

        if msg_type == "shutdown":
            break


async def main(port: int):
    health.loading_model()
    required = (
        os.path.join(WEIGHTS_DIR, "models", "buffalo_l", "det_10g.onnx"),
        os.path.join(WEIGHTS_DIR, "models", "buffalo_l", "2d106det.onnx"),
    )
    missing = [path for path in required if not os.path.isfile(path)]
    if missing:
        health.fatal("Missing ONNX face tracker models: " + ", ".join(missing))
        raise FileNotFoundError("Required ONNX face tracker models are missing.")
    analyzer = create_face_analyzer()
    health.ready()
    async with websockets.serve(
        auth.guard(lambda websocket: handle(websocket, analyzer)),
        "127.0.0.1",
        port,
    ):
        await asyncio.Future()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    args = parser.parse_args()
    asyncio.run(main(args.port))
