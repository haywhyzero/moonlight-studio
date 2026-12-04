import json
import sys
import unittest
from pathlib import Path

import numpy as np

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPOSITORY_ROOT / "python" / "common"))

from protocol import frames  # noqa: E402


class FrameProtocolTests(unittest.TestCase):
    def test_binary_round_trip_preserves_header_and_payload(self):
        payload = bytes(range(16))
        raw = frames.encode({"type": "frame", "seq": 3}, payload)

        message = frames.decode(raw)

        self.assertTrue(message.binary)
        self.assertEqual(message["type"], "frame")
        self.assertEqual(message["seq"], 3)
        self.assertEqual(message.payload, payload)

    def test_text_message_is_accepted_as_v1(self):
        message = frames.receive(json.dumps({"type": "init"}))

        self.assertFalse(message.binary)
        self.assertEqual(message["type"], "init")
        self.assertEqual(message.payload, b"")

    def test_receive_prefers_binary_for_bytes(self):
        message = frames.receive(frames.encode({"type": "result"}))

        self.assertTrue(message.binary)
        self.assertEqual(message.header, {"type": "result"})

    def test_rejects_short_binary_message(self):
        with self.assertRaises(ValueError):
            frames.decode(b"\x01\x00")

    def test_rejects_header_longer_than_message(self):
        raw = (100).to_bytes(4, "little") + b"{}"

        with self.assertRaises(ValueError):
            frames.decode(raw)

    def test_rejects_empty_header(self):
        with self.assertRaises(ValueError):
            frames.decode((0).to_bytes(4, "little"))

    def test_bgra_to_bgr_drops_alpha_and_keeps_contiguity(self):
        bgra = np.zeros((2, 3, 4), dtype=np.uint8)
        bgra[:, :, 0] = 10
        bgra[:, :, 1] = 20
        bgra[:, :, 2] = 30
        bgra[:, :, 3] = 255

        bgr = frames.bgra_to_bgr(bgra.tobytes(), 3, 2)

        self.assertEqual(bgr.shape, (2, 3, 3))
        self.assertTrue(bgr.flags["C_CONTIGUOUS"])
        self.assertEqual(int(bgr[0, 0, 0]), 10)
        self.assertEqual(int(bgr[0, 0, 2]), 30)

    def test_bgra_to_bgr_rejects_wrong_payload_size(self):
        with self.assertRaises(ValueError):
            frames.bgra_to_bgr(b"\x00" * 16, 3, 2)

    def test_bgr_and_rgb_convert_to_bgra_with_opaque_alpha(self):
        bgr = np.zeros((1, 1, 3), dtype=np.uint8)
        bgr[0, 0] = (1, 2, 3)

        bgra = np.frombuffer(frames.bgr_to_bgra_bytes(bgr), dtype=np.uint8)
        self.assertEqual(bgra.tolist(), [1, 2, 3, 255])

        rgb = np.zeros((1, 1, 3), dtype=np.uint8)
        rgb[0, 0] = (1, 2, 3)
        bgra = np.frombuffer(frames.rgb_to_bgra_bytes(rgb), dtype=np.uint8)
        self.assertEqual(bgra.tolist(), [3, 2, 1, 255])


if __name__ == "__main__":
    unittest.main()
