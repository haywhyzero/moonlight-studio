"""Local ONNX face-swap worker. Model files are user-provided; none are fetched."""

import argparse
import asyncio
import base64
import sys
from pathlib import Path

WORKER_DIR = Path(__file__).resolve().parent
PYTHON_ROOT = WORKER_DIR.parents[1]
LIVEPORTRAIT_DIR = (
    PYTHON_ROOT / "workers" / "liveportrait_worker" / "liveportrait"
)
WEIGHTS_DIR = (
    LIVEPORTRAIT_DIR / "pretrained_weights" / "insightface"
)
sys.path.insert(0, str(PYTHON_ROOT / "common"))
sys.path.insert(0, str(LIVEPORTRAIT_DIR))

from protocol import auth, frames, messages
from runtime import health


def largest_face(faces):
    if not faces:
        return None
    return max(
        faces,
        key=lambda face: max(0, face.bbox[2] - face.bbox[0])
        * max(0, face.bbox[3] - face.bbox[1]),
    )


def validate_model_files(swapper_path, recognition_path):
    required = {
        "face-swap model": swapper_path,
        "face-recognition model": recognition_path,
        "bundled face detector": WEIGHTS_DIR / "models" / "buffalo_l" / "det_10g.onnx",
        "bundled 106-point landmark model": (
            WEIGHTS_DIR / "models" / "buffalo_l" / "2d106det.onnx"
        ),
    }
    missing = [f"{label}: {path}" for label, path in required.items()
               if not Path(path).is_file()]
    if missing:
        raise FileNotFoundError(
            "Required local face-swap model files are missing: "
            + "; ".join(missing)
        )


def create_runtime(swapper_path, recognition_path):
    import cv2
    from src.utils.face_analysis_diy import FaceAnalysisDIY
    from src.utils.dependencies.insightface.model_zoo.arcface_onnx import (
        ArcFaceONNX,
    )
    from src.utils.dependencies.insightface.model_zoo.inswapper import (
        INSwapper,
    )
    from src.utils.dependencies.insightface.model_zoo.model_zoo import (
        PickableInferenceSession,
    )
    from onnx_session import execution_providers

    face_analyzer = FaceAnalysisDIY(
        name="buffalo_l",
        root=str(WEIGHTS_DIR),
        allowed_modules=["detection", "landmark_2d_106"],
        providers=execution_providers(),
    )
    face_analyzer.prepare(ctx_id=0, det_size=(320, 320), det_thresh=0.15)
    recognizer = ArcFaceONNX(
        model_file=str(recognition_path),
        session=PickableInferenceSession(str(recognition_path)),
    )
    swapper = INSwapper(
        model_file=str(swapper_path),
        session=PickableInferenceSession(str(swapper_path)),
    )
    return cv2, face_analyzer, recognizer, swapper


def prepare_identity(cv2, face_analyzer, recognizer, image_path):
    image = cv2.imread(image_path, cv2.IMREAD_COLOR)
    if image is None:
        raise ValueError(f"Could not decode identity image: {image_path}")
    face = largest_face(face_analyzer.get(image))
    if face is None:
        raise ValueError("No face was found in the selected identity image.")
    recognizer.get(image, face)
    if face.normed_embedding is None:
        raise ValueError("Could not extract an identity embedding from the image.")
    return face


def decode_frame(cv2, frame):
    """Decode a v1 PNG payload or a v2 raw BGRA payload into a BGR image."""
    import numpy as np

    if frame.binary:
        return frames.bgra_to_bgr(
            frame.payload, int(frame["width"]), int(frame["height"])
        )
    payload = frames.payload_bytes(frame)
    image = cv2.imdecode(np.frombuffer(payload, dtype=np.uint8), cv2.IMREAD_COLOR)
    if image is None:
        raise ValueError("Frame payload is not a decodable image.")
    return image


def swap_frame(cv2, face_analyzer, swapper, source_face, image):
    if image is None:
        raise ValueError("Frame payload is not a decodable image.")
    target_face = largest_face(face_analyzer.get(image))
    if target_face is None:
        # No face: the caller returns the original frame unchanged.
        return image
    return swapper.get(image, target_face, source_face, paste_back=True)


def encode_result(cv2, swapped, binary):
    """Return (payload, width, height, format) for the reply."""
    width, height = swapped.shape[1], swapped.shape[0]
    if binary:
        return frames.bgr_to_bgra_bytes(swapped), width, height, frames.FRAME_FORMAT_BGRA
    success, encoded = cv2.imencode(".png", swapped)
    if not success:
        raise RuntimeError("Could not encode the face-swapped frame.")
    return encoded.tobytes(), width, height, "png"


async def handle(websocket, runtime):
    cv2, face_analyzer, recognizer, swapper = runtime
    source_face = None
    async for raw in websocket:
        frame = frames.receive(raw)
        message_type = frame.get("type")
        if message_type == "prepare":
            try:
                source_face = await asyncio.to_thread(
                    prepare_identity,
                    cv2,
                    face_analyzer,
                    recognizer,
                    frame["imagePath"],
                )
                await websocket.send(messages.encode({
                    "type": "prepare_result",
                    "success": True,
                    "cacheData": {},
                    "error": None,
                }))
            except Exception as error:
                source_face = None
                await websocket.send(messages.encode({
                    "type": "prepare_result",
                    "success": False,
                    "cacheData": {},
                    "error": str(error),
                }))
        elif message_type == "frame":
            sequence = frame.get("seq")
            try:
                if source_face is None:
                    raise RuntimeError("Prepare an identity image before sending frames.")
                image = await asyncio.to_thread(decode_frame, cv2, frame)
                health.processing()
                swapped = await asyncio.to_thread(
                    swap_frame,
                    cv2,
                    face_analyzer,
                    swapper,
                    source_face,
                    image,
                )
                payload, width, height, image_format = encode_result(
                    cv2, swapped, frame.binary
                )
                if frame.binary:
                    await websocket.send(frames.encode(
                        {
                            "type": "result",
                            "seq": sequence,
                            "width": width,
                            "height": height,
                            "format": image_format,
                        },
                        payload,
                    ))
                else:
                    await websocket.send(messages.result(
                        sequence,
                        base64.b64encode(payload).decode("ascii"),
                        width,
                        height,
                    ))
            except Exception as error:
                await websocket.send(messages.encode({
                    "type": "error",
                    "seq": sequence,
                    "message": f"Face swap failed: {error}",
                }))
        elif message_type == "shutdown":
            return


async def serve(port, runtime):
    import websockets

    async with websockets.serve(
        auth.guard(lambda websocket: handle(websocket, runtime)),
        "127.0.0.1",
        port,
        max_size=32 * 1024 * 1024,
    ):
        await asyncio.Future()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--swapper-model", required=True)
    parser.add_argument("--recognition-model", required=True)
    args = parser.parse_args()
    health.loading_model()
    try:
        validate_model_files(args.swapper_model, args.recognition_model)
        runtime = create_runtime(args.swapper_model, args.recognition_model)
    except Exception as error:
        health.fatal(f"Face-swap worker could not load its models: {error}")
        raise
    health.ready()
    asyncio.run(serve(args.port, runtime))


if __name__ == "__main__":
    main()
