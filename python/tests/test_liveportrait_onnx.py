import sys
import tempfile
import unittest
from pathlib import Path

import cv2
import numpy as np

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
WORKER_DIR = REPOSITORY_ROOT / "python" / "workers" / "liveportrait_worker"
sys.path.insert(0, str(WORKER_DIR))

from onnx_adapter import (
    _decode_avatar_rgba,
    _headpose_degrees,
    _resolve_motion_outputs,
    _resolve_warping_inputs,
    _resolve_warping_output_index,
    _rotation_matrix,
)


class _FakeNode:
    def __init__(self, name, shape=None):
        self.name = name
        self.shape = shape


class _FakeSession:
    def __init__(self, inputs, outputs):
        self._inputs = [_FakeNode(*item) for item in inputs]
        self._outputs = [_FakeNode(*item) for item in outputs]

    def get_inputs(self):
        return self._inputs

    def get_outputs(self):
        return self._outputs


class LivePortraitPoseTests(unittest.TestCase):
    def test_uniform_headpose_logits_map_to_zero_degrees(self):
        prediction = _headpose_degrees(np.zeros((1, 66), dtype=np.float32))

        self.assertEqual(prediction.shape, (1, 1))
        self.assertAlmostEqual(float(prediction[0, 0]), 0.0, places=5)

    def test_maximum_headpose_bin_maps_to_97_point_5_degrees(self):
        logits = np.zeros((1, 66), dtype=np.float32)
        logits[0, 65] = 100

        prediction = _headpose_degrees(logits)

        self.assertAlmostEqual(float(prediction[0, 0]), 97.5, places=5)

    def test_zero_pose_has_identity_rotation(self):
        rotation = _rotation_matrix(0, 0, 0)

        np.testing.assert_allclose(rotation, np.eye(3, dtype=np.float32)[None])


class AvatarDecodeTests(unittest.TestCase):
    def test_transparent_avatar_background_does_not_decode_black(self):
        # A cut-out avatar with a fully transparent border.
        bgra = np.zeros((32, 32, 4), dtype=np.uint8)
        bgra[8:24, 8:24, :3] = (30, 60, 200)  # BGR face area
        bgra[8:24, 8:24, 3] = 255

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "avatar.png"
            self.assertTrue(cv2.imwrite(str(path), bgra))
            rgb, alpha = _decode_avatar_rgba(str(path))

        self.assertEqual(rgb.shape, (32, 32, 3))
        # Transparent pixels composite over white, not black, and the opaque
        # area keeps its own colour (BGR 30,60,200 -> RGB 200,60,30).
        np.testing.assert_array_equal(rgb[0, 0], (255, 255, 255))
        np.testing.assert_array_equal(rgb[16, 16], (200, 60, 30))
        # The alpha survives as the cut-out mask used for paste-back.
        self.assertIsNotNone(alpha)
        self.assertEqual(alpha.shape, (32, 32))
        self.assertEqual(float(alpha[0, 0]), 0.0)
        self.assertEqual(float(alpha[16, 16]), 1.0)


class LivePortraitInterfaceTests(unittest.TestCase):
    LOCAL_MOTION_OUTPUTS = [
        ("pitch", [1, 66]),
        ("yaw", [1, 66]),
        ("roll", [1, 66]),
        ("translation", [1, 3]),
        ("expression", [1, 63]),
        ("scale", [1, 1]),
        ("keypoints", [1, 63]),
    ]
    PUBLIC_MOTION_OUTPUTS = [
        ("pitch", [1, 66]),
        ("yaw", [1, 66]),
        ("roll", [1, 66]),
        ("t", [1, 3]),
        ("exp", [1, 63]),
        ("scale", [1, 1]),
        ("kp", [1, 63]),
    ]

    def test_local_motion_names_resolve_by_name(self):
        session = _FakeSession([], self.LOCAL_MOTION_OUTPUTS)

        mapping = _resolve_motion_outputs(session)

        self.assertEqual(
            mapping,
            {
                "pitch": 0,
                "yaw": 1,
                "roll": 2,
                "translation": 3,
                "expression": 4,
                "scale": 5,
                "keypoints": 6,
            },
        )

    def test_public_motion_names_resolve_by_alias(self):
        session = _FakeSession([], self.PUBLIC_MOTION_OUTPUTS)

        mapping = _resolve_motion_outputs(session)

        self.assertEqual(mapping["translation"], 3)
        self.assertEqual(mapping["expression"], 4)
        self.assertEqual(mapping["keypoints"], 6)

    def test_local_warping_inputs_resolve_by_name(self):
        session = _FakeSession(
            [
                ("feature", [1, 32, 16, 64, 64]),
                ("driving_keypoints", [1, 21, 3]),
                ("source_keypoints", [1, 21, 3]),
            ],
            [("warped_feature", [1, 256, 64, 64])],
        )

        mapping = _resolve_warping_inputs(session)

        self.assertEqual(
            mapping,
            {
                "feature": "feature",
                "source_keypoints": "source_keypoints",
                "driving_keypoints": "driving_keypoints",
            },
        )

    def test_public_warping_inputs_resolve_by_alias(self):
        session = _FakeSession(
            [
                ("feature_3d", ["batch_size", 32, 16, 64, 64]),
                ("kp_source", ["batch_size", 21, 3]),
                ("kp_driving", ["batch_size", 21, 3]),
            ],
            [
                ("output", ["batch_size", 1, "h", "w"]),
                ("deformation", ["a", "b", "c", "d", 3]),
                ("879", ["batch_size", 256, "h", "w"]),
            ],
        )

        mapping = _resolve_warping_inputs(session)

        self.assertEqual(
            mapping,
            {
                "feature": "feature_3d",
                "source_keypoints": "kp_source",
                "driving_keypoints": "kp_driving",
            },
        )

    def test_public_warping_output_selects_256_channel_feature(self):
        session = _FakeSession(
            [],
            [
                ("output", ["batch_size", 1, "h", "w"]),
                ("deformation", ["a", "b", "c", "d", 3]),
                ("879", ["batch_size", 256, "h", "w"]),
            ],
        )

        self.assertEqual(_resolve_warping_output_index(session), 2)

    def test_local_warping_output_resolves_by_name(self):
        session = _FakeSession(
            [],
            [("warped_feature", [1, 256, 64, 64])],
        )

        self.assertEqual(_resolve_warping_output_index(session), 0)

    def test_warping_without_feature_output_raises(self):
        session = _FakeSession(
            [],
            [
                ("output", ["batch_size", 1, "h", "w"]),
                ("deformation", ["a", "b", "c", "d", 3]),
            ],
        )

        with self.assertRaises(RuntimeError):
            _resolve_warping_output_index(session)


if __name__ == "__main__":
    unittest.main()
