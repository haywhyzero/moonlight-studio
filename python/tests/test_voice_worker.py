import importlib.util
import struct
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPOSITORY_ROOT / "python" / "common"))

from protocol import frames  # noqa: E402

WORKER_PATH = (
    REPOSITORY_ROOT / "python" / "workers" / "voice_worker" / "main.py"
)
spec = importlib.util.spec_from_file_location("voice_worker_main", WORKER_PATH)
voice_worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(voice_worker)


def _bare_converter(block_frame=24000):
    """A converter with only the fields the framing helpers touch."""
    converter = voice_worker.RealtimeConverter.__new__(
        voice_worker.RealtimeConverter
    )
    converter.block_frame = block_frame
    converter._pending = np.zeros(0, dtype=np.float32)
    return converter


class BlockFramingTests(unittest.TestCase):
    def test_block_frames_are_whole_20ms_units(self):
        for rate in (22050, 44100, 48000):
            block = voice_worker.block_frame_samples(rate, 0.5)
            zc = rate // 50
            self.assertEqual(block % zc, 0)
            self.assertGreaterEqual(block, zc)
            # 500 ms target, rounded to the nearest frame.
            self.assertLessEqual(abs(block / rate - 0.5), zc / rate)

    def test_partial_input_is_buffered_until_a_full_block(self):
        converter = _bare_converter(block_frame=2400)
        chunk = np.ones(960, dtype=np.float32)

        self.assertIsNone(converter.push(chunk))
        self.assertEqual(converter._pending.size, 960)
        self.assertIsNone(converter.push(chunk))
        self.assertEqual(converter._pending.size, 1920)

    def test_input_messages_per_block_is_at_least_one(self):
        converter = _bare_converter(block_frame=24000)
        self.assertEqual(converter._pending_messages_for_block(960), 25)
        self.assertEqual(converter._pending_messages_for_block(0), 1)
        self.assertEqual(converter._pending_messages_for_block(48000), 1)


class AudioPayloadTests(unittest.TestCase):
    def test_f32le_payload_round_trips(self):
        samples = np.array([0.0, 0.5, -0.5, 1.0], dtype="<f4")
        raw = frames.encode({"type": "audio", "seq": 1}, samples.tobytes())

        decoded = voice_worker._decode_audio(frames.receive(raw))

        np.testing.assert_allclose(decoded, samples)

    def test_rejects_payload_that_is_not_whole_float32_samples(self):
        raw = frames.encode({"type": "audio"}, b"\x00\x01\x02")

        with self.assertRaises(ValueError):
            voice_worker._decode_audio(frames.receive(raw))

    def test_rejects_empty_payload(self):
        raw = frames.encode({"type": "audio"}, b"")

        with self.assertRaises(ValueError):
            voice_worker._decode_audio(frames.receive(raw))


class ConverterValidationTests(unittest.TestCase):
    def test_rejects_an_unknown_backend_before_touching_disk(self):
        with self.assertRaises(RuntimeError) as caught:
            voice_worker.build_converter({"backend": "rvc"})
        self.assertIn("Seed-VC only", str(caught.exception))

    def test_explains_a_missing_checkout(self):
        with self.assertRaises(RuntimeError) as caught:
            voice_worker.build_converter(
                {"backend": "seed_vc", "seedvcRepoPath": r"C:\missing\repo"}
            )
        self.assertIn("checkout", str(caught.exception).lower())

    def test_explains_a_missing_reference_recording(self):
        with tempfile.TemporaryDirectory() as repo:
            Path(repo, "real-time-gui.py").write_text("", encoding="utf-8")
            with self.assertRaises(RuntimeError) as caught:
                voice_worker.build_converter(
                    {
                        "backend": "seed_vc",
                        "seedvcRepoPath": repo,
                        "referenceAudioPath": str(Path(repo, "absent.wav")),
                    }
                )
            self.assertIn("reference recording", str(caught.exception))

    def test_requires_a_reference_path(self):
        with tempfile.TemporaryDirectory() as repo:
            Path(repo, "real-time-gui.py").write_text("", encoding="utf-8")
            with self.assertRaises(RuntimeError) as caught:
                voice_worker.build_converter(
                    {"backend": "seed_vc", "seedvcRepoPath": repo}
                )
            self.assertIn("reference recording", str(caught.exception))


class _NoCuda:
    @staticmethod
    def is_available():
        return False


class _NoMps:
    @staticmethod
    def is_available():
        return False


class _Backends:
    mps = _NoMps()


class _CpuOnlyTorch:
    cuda = _NoCuda()
    backends = _Backends()

    @staticmethod
    def device(name):
        return name


class DeviceSelectionTests(unittest.TestCase):
    def test_cpu_only_hosts_are_rejected_with_a_clear_message(self):
        with self.assertRaises(RuntimeError) as caught:
            voice_worker._resolve_device(_CpuOnlyTorch(), "auto")
        self.assertIn("CUDA or Apple MPS", str(caught.exception))

    def test_an_explicit_missing_cuda_device_is_reported(self):
        with self.assertRaises(RuntimeError) as caught:
            voice_worker._resolve_device(_CpuOnlyTorch(), "cuda:0")
        self.assertIn("no usable CUDA device", str(caught.exception))

    def test_unknown_devices_are_rejected(self):
        with self.assertRaises(RuntimeError) as caught:
            voice_worker._resolve_device(_CpuOnlyTorch(), "tpu")
        self.assertIn("Unsupported Seed-VC device", str(caught.exception))


if __name__ == "__main__":
    unittest.main()
