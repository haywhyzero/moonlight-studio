import importlib.util
import os
from pathlib import Path
import sys
import unittest

import cv2
import numpy as np

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPOSITORY_ROOT / "python" / "common"))
from protocol import frames  # noqa: E402

WORKER_PATH = (
    REPOSITORY_ROOT / "python" / "workers" / "motion_worker" / "main.py"
)
spec = importlib.util.spec_from_file_location("motion_worker_main", WORKER_PATH)
motion_worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(motion_worker)


class FakeFace:
    def __init__(self, bbox, landmarks, confidence):
        self.bbox = np.asarray(bbox, dtype=np.float32)
        self.landmark_2d_106 = np.asarray(landmarks, dtype=np.float32)
        self.det_score = confidence


class FakeAnalyzer:
    def __init__(self, faces):
        self.faces = faces

    def get(self, image):
        return self.faces


def encoded_frame(width=100, height=80):
    success, encoded = cv2.imencode(
        ".png", np.zeros((height, width, 3), dtype=np.uint8)
    )
    if not success:
        raise RuntimeError("Could not encode test frame")
    return encoded.tobytes()


class MotionWorkerTests(unittest.TestCase):
    def test_normalizes_landmarks_from_largest_face(self):
        landmarks = np.tile(
            np.asarray([[25.0, 20.0]], dtype=np.float32),
            (106, 1),
        )
        analyzer = FakeAnalyzer([
            FakeFace([1, 1, 10, 10], landmarks + 10, 0.6),
            FakeFace([10, 10, 70, 70], landmarks, 0.95),
        ])

        result, confidence = motion_worker.track_face(
            analyzer, encoded_frame(), 100, 80
        )

        self.assertEqual(len(result), 212)
        self.assertAlmostEqual(result[0], 0.25)
        self.assertAlmostEqual(result[1], 0.25)
        self.assertEqual(confidence, 0.95)

    def test_reports_no_face_without_fabricated_landmarks(self):
        result, confidence = motion_worker.track_face(
            FakeAnalyzer([]), encoded_frame(), 100, 80
        )

        self.assertEqual(result, [])
        self.assertEqual(confidence, 0.0)

    def test_rejects_mismatched_frame_dimensions(self):
        with self.assertRaisesRegex(ValueError, "do not match payload"):
            motion_worker.track_face(
                FakeAnalyzer([]), encoded_frame(), 99, 80
            )

    def test_rejects_invalid_image_payload(self):
        with self.assertRaisesRegex(ValueError, "not a decodable image"):
            motion_worker.track_face(FakeAnalyzer([]), b"invalid", 100, 80)

    def test_rejects_invalid_landmark_shape(self):
        malformed_face = FakeFace([1, 1, 10, 10], [[1.0, 2.0]], 0.5)
        with self.assertRaisesRegex(RuntimeError, "106 face landmarks"):
            motion_worker.track_face(
                FakeAnalyzer([malformed_face]), encoded_frame(), 100, 80
            )

    def test_tracks_a_raw_bgra_payload_without_png_decode(self):
        landmarks = np.tile(
            np.asarray([[25.0, 20.0]], dtype=np.float32),
            (106, 1),
        )
        analyzer = FakeAnalyzer([FakeFace([10, 10, 70, 70], landmarks, 0.9)])
        bgra = np.zeros((80, 100, 4), dtype=np.uint8)
        message = frames.receive(
            frames.encode(
                {"type": "frame", "width": 100, "height": 80},
                bgra.tobytes(),
            )
        )

        image = motion_worker.decode_frame(message, 100, 80)
        result, confidence = motion_worker.track_image(analyzer, image, 100, 80)

        self.assertTrue(message.binary)
        self.assertEqual(image.shape, (80, 100, 3))
        self.assertEqual(len(result), 212)
        self.assertEqual(confidence, 0.9)


if __name__ == "__main__":
    unittest.main()
