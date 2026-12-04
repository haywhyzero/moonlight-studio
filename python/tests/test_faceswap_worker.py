import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

import cv2
import numpy as np

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPOSITORY_ROOT / "python" / "common"))
from protocol import frames  # noqa: E402

WORKER_PATH = (
    Path(__file__).resolve().parents[1]
    / "workers"
    / "faceswap_worker"
    / "main.py"
)
SPEC = importlib.util.spec_from_file_location("faceswap_worker", WORKER_PATH)
worker = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(worker)


class FaceSwapWorkerTests(unittest.TestCase):
    def test_largest_face_selects_only_primary_target(self):
        faces = [
            SimpleNamespace(bbox=[0, 0, 20, 20]),
            SimpleNamespace(bbox=[10, 10, 70, 70]),
        ]

        self.assertIs(worker.largest_face(faces), faces[1])
        self.assertIsNone(worker.largest_face([]))

    def test_model_validation_fails_explicitly_when_weights_are_missing(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            missing_swapper = Path(temporary_directory) / "swap.onnx"
            missing_recognizer = Path(temporary_directory) / "recognition.onnx"

            with self.assertRaisesRegex(FileNotFoundError, "face-swap model"):
                worker.validate_model_files(missing_swapper, missing_recognizer)

    def test_binary_frame_uses_raw_bgra_in_both_directions(self):
        bgr = np.zeros((4, 6, 3), dtype=np.uint8)
        bgr[0, 0] = (10, 20, 30)
        bgra = frames.bgr_to_bgra_bytes(bgr)
        message = frames.receive(
            frames.encode(
                {"type": "frame", "width": 6, "height": 4},
                bgra,
            )
        )

        decoded = worker.decode_frame(cv2, message)
        payload, width, height, image_format = worker.encode_result(
            cv2, decoded, True
        )

        self.assertEqual(decoded.shape, (4, 6, 3))
        self.assertEqual((width, height), (6, 4))
        self.assertEqual(image_format, frames.FRAME_FORMAT_BGRA)
        round_tripped = np.frombuffer(payload, dtype=np.uint8).reshape(4, 6, 4)
        self.assertEqual(round_tripped[0, 0].tolist(), [10, 20, 30, 255])


if __name__ == "__main__":
    unittest.main()
