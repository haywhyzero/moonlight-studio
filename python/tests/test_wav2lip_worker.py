import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPOSITORY_ROOT / "python" / "common"))

WORKER_PATH = (
    REPOSITORY_ROOT / "python" / "workers" / "wav2lip_worker" / "main.py"
)
spec = importlib.util.spec_from_file_location("wav2lip_worker_main", WORKER_PATH)
wav2lip_worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wav2lip_worker)


class CheckpointResolutionTests(unittest.TestCase):
    def test_prefers_the_managed_checkpoint_when_it_exists(self):
        with tempfile.TemporaryDirectory() as temp:
            managed = Path(temp, "wav2lip_gan.pth")
            managed.write_bytes(b"managed")
            with mock.patch.dict(
                os.environ, {"MOONLIGHT_WAV2LIP_CHECKPOINT": str(managed)}
            ), mock.patch.object(
                wav2lip_worker,
                "BUNDLED_CHECKPOINT",
                str(Path(temp, "absent.pth")),
            ):
                self.assertEqual(
                    wav2lip_worker.checkpoint_path(), str(managed)
                )
                self.assertTrue(wav2lip_worker._weights_installed())

    def test_falls_back_to_the_bundled_checkpoint(self):
        with tempfile.TemporaryDirectory() as temp:
            bundled = Path(temp, "wav2lip_gan.pth")
            bundled.write_bytes(b"bundled")
            with mock.patch.dict(
                os.environ,
                {"MOONLIGHT_WAV2LIP_CHECKPOINT": str(Path(temp, "absent.pth"))},
            ), mock.patch.object(
                wav2lip_worker, "BUNDLED_CHECKPOINT", str(bundled)
            ):
                self.assertEqual(wav2lip_worker.checkpoint_path(), str(bundled))
                self.assertTrue(wav2lip_worker._weights_installed())

    def test_returns_the_configured_path_for_the_error_message(self):
        with tempfile.TemporaryDirectory() as temp:
            configured = Path(temp, "missing-managed.pth")
            with mock.patch.dict(
                os.environ, {"MOONLIGHT_WAV2LIP_CHECKPOINT": str(configured)}
            ), mock.patch.object(
                wav2lip_worker,
                "BUNDLED_CHECKPOINT",
                str(Path(temp, "missing-bundled.pth")),
            ):
                self.assertEqual(
                    wav2lip_worker.checkpoint_path(), str(configured)
                )
                self.assertFalse(wav2lip_worker._weights_installed())

    def test_defaults_to_the_bundled_path_without_an_override(self):
        with tempfile.TemporaryDirectory() as temp:
            bundled = Path(temp, "wav2lip_gan.pth")
            with mock.patch.dict(os.environ, {}, clear=False), mock.patch.object(
                wav2lip_worker, "BUNDLED_CHECKPOINT", str(bundled)
            ):
                os.environ.pop("MOONLIGHT_WAV2LIP_CHECKPOINT", None)
                self.assertEqual(wav2lip_worker.checkpoint_path(), str(bundled))
                self.assertFalse(wav2lip_worker._weights_installed())


if __name__ == "__main__":
    unittest.main()
