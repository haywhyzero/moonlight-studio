import importlib.util
import pickle
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

import numpy as np

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPOSITORY_ROOT / "python" / "common"))

from protocol import frames  # noqa: E402

WORKER_PATH = (
    REPOSITORY_ROOT / "python" / "workers" / "meanvc2_worker" / "main.py"
)
spec = importlib.util.spec_from_file_location("meanvc2_worker_main", WORKER_PATH)
meanvc2_worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(meanvc2_worker)

try:
    import soxr  # noqa: F401

    HAS_SOXR = True
except ImportError:  # pragma: no cover - exercised only in minimal envs
    HAS_SOXR = False


class WavlmConfigAssetTests(unittest.TestCase):
    ASSET = (
        REPOSITORY_ROOT
        / "app"
        / "assets"
        / "models"
        / "meanvc2"
        / "wavlm_large_cfg.pt"
    )

    def test_bundled_config_is_a_loadable_torch_zip(self):
        with zipfile.ZipFile(self.ASSET) as archive:
            names = set(archive.namelist())
            self.assertIn("archive/data.pkl", names)
            self.assertIn("archive/byteorder", names)
            self.assertIn("archive/.data/version", names)
            # torch's PyTorchFileReader rejects a checkpoint without this.
            self.assertGreaterEqual(
                int(archive.read("archive/.data/version").strip()), 1
            )
            cfg = pickle.loads(archive.read("archive/data.pkl"))

        self.assertEqual(len(cfg), 35)
        self.assertEqual(cfg["encoder_layers"], 24)
        self.assertEqual(cfg["encoder_embed_dim"], 1024)
        self.assertIn("conv_feature_layers", cfg)


class AssetValidationTests(unittest.TestCase):
    def test_required_assets_match_the_selected_model(self):
        four = meanvc2_worker.required_assets("repo", "40ms")
        twelve = meanvc2_worker.required_assets("repo", "120ms")

        self.assertIn("preprocess/ckpts/fastu2pp_80ms.pt", four)
        self.assertIn("preprocess/ckpts/fastu2pp_160ms.pt", twelve)
        self.assertIn(
            "ckpts/pretrained_models/meanvc2_40ms_40ms.safetensors", four
        )
        self.assertIn(
            "ckpts/pretrained_models/meanvc2_120ms_40ms.safetensors", twelve
        )
        self.assertIn("runtime/run_rt.py", four)

    def test_missing_assets_are_reported_with_relative_paths(self):
        with tempfile.TemporaryDirectory() as repo:
            missing = meanvc2_worker._missing_assets(repo, "40ms")

        self.assertIn("runtime/run_rt.py", missing)
        self.assertIn(
            "ckpts/pretrained_models/meanvc2_40ms_40ms.safetensors", missing
        )


class ConverterValidationTests(unittest.TestCase):
    def test_rejects_an_unknown_backend_before_touching_disk(self):
        with self.assertRaises(RuntimeError) as caught:
            meanvc2_worker.build_converter({"backend": "seed_vc"})
        self.assertIn("MeanVC2 only", str(caught.exception))

    def test_explains_a_missing_checkout(self):
        with self.assertRaises(RuntimeError) as caught:
            meanvc2_worker.build_converter(
                {
                    "backend": "meanvc2",
                    "meanvc2RepoPath": r"C:\missing\meanvc2",
                }
            )
        self.assertIn("checkout", str(caught.exception).lower())

    def test_requires_a_reference_path(self):
        with tempfile.TemporaryDirectory() as repo:
            Path(repo, "runtime").mkdir()
            Path(repo, "runtime", "run_rt.py").write_text("", encoding="utf-8")
            with self.assertRaises(RuntimeError) as caught:
                meanvc2_worker.build_converter(
                    {"backend": "meanvc2", "meanvc2RepoPath": repo}
                )
            self.assertIn("reference recording", str(caught.exception))

    def test_explains_a_missing_reference_file(self):
        with tempfile.TemporaryDirectory() as repo:
            Path(repo, "runtime").mkdir()
            Path(repo, "runtime", "run_rt.py").write_text("", encoding="utf-8")
            with self.assertRaises(RuntimeError) as caught:
                meanvc2_worker.build_converter(
                    {
                        "backend": "meanvc2",
                        "meanvc2RepoPath": repo,
                        "referenceAudioPath": str(Path(repo, "absent.wav")),
                    }
                )
            self.assertIn("reference recording", str(caught.exception))

    def test_rejects_an_unknown_model(self):
        with tempfile.TemporaryDirectory() as repo:
            Path(repo, "runtime").mkdir()
            Path(repo, "runtime", "run_rt.py").write_text("", encoding="utf-8")
            reference = Path(repo, "reference.wav")
            reference.write_bytes(b"")
            with self.assertRaises(RuntimeError) as caught:
                meanvc2_worker.build_converter(
                    {
                        "backend": "meanvc2",
                        "meanvc2RepoPath": repo,
                        "referenceAudioPath": str(reference),
                        "model": "200ms",
                    }
                )
            self.assertIn("Unsupported MeanVC2 model", str(caught.exception))

    def test_lists_missing_model_files_before_importing_upstream(self):
        with tempfile.TemporaryDirectory() as repo:
            Path(repo, "runtime").mkdir()
            Path(repo, "runtime", "run_rt.py").write_text("", encoding="utf-8")
            reference = Path(repo, "reference.wav")
            reference.write_bytes(b"")
            with self.assertRaises(RuntimeError) as caught:
                meanvc2_worker.build_converter(
                    {
                        "backend": "meanvc2",
                        "meanvc2RepoPath": repo,
                        "referenceAudioPath": str(reference),
                        "model": "40ms",
                    }
                )
            message = str(caught.exception)
            self.assertIn("missing required model files", message)
            self.assertIn("vocos.pt", message)
            self.assertIn("initialization.py", message)


class FakeVc:
    def __init__(self, output_samples=640, priming_blocks=0):
        self.output_samples = output_samples
        self.priming_blocks = priming_blocks
        self.calls = 0
        self.blocks = []

    def process_chunk(self, block):
        self.calls += 1
        self.blocks.append(block.copy())
        if self.calls <= self.priming_blocks:
            return None
        return np.ones(self.output_samples, dtype=np.float32)


@unittest.skipUnless(HAS_SOXR, "soxr is not installed")
class StreamingConverterTests(unittest.TestCase):
    def _feed(self, converter, blocks, size=960):
        output = np.zeros(0, dtype=np.float32)
        consumed = 0
        for _ in range(blocks):
            part, used = converter.push(np.ones(size, dtype=np.float32))
            output = np.concatenate([output, part])
            consumed += used
        return output, consumed

    def test_buffers_capture_audio_into_2560_sample_model_blocks(self):
        vc = FakeVc(output_samples=640)
        converter = meanvc2_worker.StreamingConverter(vc, capture_rate=48000)

        output, consumed = self._feed(converter, blocks=12)

        self.assertTrue(output.size > 0)
        self.assertTrue(all(block.size == 2560 for block in vc.blocks))
        self.assertEqual(consumed, 7680 * len(vc.blocks))

    def test_priming_block_still_returns_input_credit(self):
        vc = FakeVc(priming_blocks=1)
        converter = meanvc2_worker.StreamingConverter(vc, capture_rate=48000)

        output, consumed = self._feed(converter, blocks=10)

        self.assertEqual(vc.calls, 1)
        self.assertEqual(output.size, 0)
        self.assertEqual(consumed, 7680)

    def test_output_is_resampled_back_to_capture_rate(self):
        vc = FakeVc(output_samples=640)
        converter = meanvc2_worker.StreamingConverter(vc, capture_rate=48000)

        output, _ = self._feed(converter, blocks=80)

        # 640 samples at 16 kHz is 40 ms; at 48 kHz that is about 1920
        # samples per chunk, allowing for the streaming resampler's delay.
        self.assertGreater(vc.calls, 5)
        expected = vc.calls * 640 * 3
        self.assertLess(abs(output.size - expected), 2000)


class AudioPayloadTests(unittest.TestCase):
    def test_f32le_payload_round_trips(self):
        samples = np.array([0.0, 0.5, -0.5, 1.0], dtype="<f4")
        raw = frames.encode({"type": "audio", "seq": 1}, samples.tobytes())

        decoded = meanvc2_worker._decode_audio(frames.receive(raw))

        np.testing.assert_allclose(decoded, samples)

    def test_rejects_payload_that_is_not_whole_float32_samples(self):
        raw = frames.encode({"type": "audio"}, b"\x00\x01\x02")

        with self.assertRaises(ValueError):
            meanvc2_worker._decode_audio(frames.receive(raw))

    def test_rejects_empty_payload(self):
        raw = frames.encode({"type": "audio"}, b"")

        with self.assertRaises(ValueError):
            meanvc2_worker._decode_audio(frames.receive(raw))


if __name__ == "__main__":
    unittest.main()
