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
    REPOSITORY_ROOT / "python" / "workers" / "beatrice_worker" / "main.py"
)
spec = importlib.util.spec_from_file_location("beatrice_worker_main", WORKER_PATH)
beatrice_worker = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = beatrice_worker
spec.loader.exec_module(beatrice_worker)


def _toml(pack: Path, voices: str = "") -> Path:
    model = pack / "beatrice_paraphernalia_test.toml"
    model.write_text(
        "[model]\n"
        'name = "test"\n'
        "\n"
        "[settings]\n"
        "sample_rate = 48000\n"
        "\n"
        f"{voices}"
        "\n"
        "[voice.0]\n"
        'name = "Alice"\n'
        "average_pitch = 50.0\n"
        "\n"
        "[voice.1]\n"
        'name = "Bob"\n'
        "average_pitch = 60.0\n",
        encoding="utf-8",
    )
    for name in beatrice_worker.REQUIRED_PACK_FILES:
        (pack / name).write_bytes(b"\0")
    return model


def _raw_state(entries):
    component = beatrice_worker.serialize_beatrice_state(entries)
    encoded = beatrice_worker.juce_base64_encode(component)
    xml = f"<VC2State><IComponent>{encoded}</IComponent><Other>kept</Other></VC2State>"
    body = xml.encode("utf-8")
    return b"VC2!" + struct.pack("<I", len(body)) + body + b"\x00"


class JuceStateTests(unittest.TestCase):
    def test_base64_round_trips_arbitrary_bytes(self):
        for data in (b"", b"\0", b"hello", bytes(range(64))):
            encoded = beatrice_worker.juce_base64_encode(data)
            self.assertEqual(beatrice_worker.juce_base64_decode(encoded), data)

    def test_state_entries_round_trip(self):
        entries = [
            (0, 0, 7),
            (1, 2, "C:\\models\\voice.toml"),
            (2, 1, 1.25),
        ]

        encoded = beatrice_worker.serialize_beatrice_state(entries)
        decoded = beatrice_worker.parse_beatrice_state(encoded)

        self.assertEqual(len(decoded), 3)
        self.assertEqual(decoded[0], (0, 0, 7))
        self.assertEqual(decoded[1], (1, 2, entries[1][2]))
        self.assertAlmostEqual(decoded[2][2], 1.25)

    def test_rejects_a_declared_size_that_does_not_match(self):
        component = beatrice_worker.serialize_beatrice_state([(0, 0, 1)])
        bad = struct.pack("<i", len(component)) + component[4:]

        with self.assertRaises(ValueError):
            beatrice_worker.parse_beatrice_state(bad)

    def test_build_raw_state_replaces_only_the_model_path(self):
        original = _raw_state([(0, 0, 3), (1, 2, "old.toml"), (2, 1, 0.5)])

        updated = beatrice_worker.build_raw_state_with_model(
            original, "C:\\packs\\new.toml"
        )

        self.assertEqual(
            beatrice_worker.read_model_path_from_raw_state(updated),
            "C:\\packs\\new.toml",
        )
        component = beatrice_worker._extract_component(updated)[0]
        entries = beatrice_worker.parse_beatrice_state(component)
        self.assertIn((0, 0, 3), entries)
        self.assertIn((2, 1, 0.5), entries)
        # The untouched XML around IComponent survives.
        self.assertIn(b"<Other>kept</Other>", updated)

    def test_build_raw_state_refuses_a_state_without_the_model_entry(self):
        original = _raw_state([(0, 0, 3), (2, 1, 0.5)])

        with self.assertRaises(ValueError):
            beatrice_worker.build_raw_state_with_model(original, "new.toml")

    def test_rejects_a_non_juce_state(self):
        with self.assertRaises(ValueError):
            beatrice_worker.read_model_path_from_raw_state(b"not a state")


class VoicePackTests(unittest.TestCase):
    def test_reads_and_sorts_voice_sections(self):
        with tempfile.TemporaryDirectory() as directory:
            model = _toml(Path(directory))

            voices = beatrice_worker.read_model_voices(str(model))

        self.assertEqual([voice.index for voice in voices], [0, 1])
        self.assertEqual(voices[0].name, "Alice")
        self.assertAlmostEqual(voices[1].average_pitch, 60.0)

    def test_reports_a_pack_with_no_voices(self):
        with tempfile.TemporaryDirectory() as directory:
            model = Path(directory) / "empty.toml"
            model.write_text("[model]\nname = 'x'\n", encoding="utf-8")

            with self.assertRaises(beatrice_worker.BeatriceLoadError):
                beatrice_worker.read_model_voices(str(model))

    def test_lists_the_missing_official_pack_files(self):
        with tempfile.TemporaryDirectory() as directory:
            pack = Path(directory)
            model = pack / "beatrice_paraphernalia_test.toml"
            model.write_text("[voice.0]\naverage_pitch = 50.0\n", encoding="utf-8")
            (pack / "phone_extractor.bin").write_bytes(b"\0")

            missing = beatrice_worker.missing_pack_files(str(model))

        self.assertIn("pitch_estimator.bin", missing)
        self.assertIn("speaker_embeddings.bin", missing)
        self.assertIn("waveform_generator.bin", missing)
        self.assertIn("embedding_setter.bin", missing)
        self.assertNotIn("phone_extractor.bin", missing)

    def test_resolves_a_pack_directory_to_its_toml(self):
        with tempfile.TemporaryDirectory() as directory:
            model = _toml(Path(directory))

            resolved = beatrice_worker.resolve_model_path(directory)

        self.assertEqual(Path(resolved).name, model.name)


class VstResolutionTests(unittest.TestCase):
    def test_resolves_a_bundle_folder_to_the_win64_binary(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "Beatrice.vst3"
            binary = bundle / "Contents" / "x86_64-win" / "Beatrice.vst3"
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b"dll")

            resolved = beatrice_worker.resolve_vst_binary(str(bundle))

        self.assertEqual(Path(resolved).name, "Beatrice.vst3")
        self.assertTrue(resolved.endswith("x86_64-win\\Beatrice.vst3") or
                        resolved.endswith("x86_64-win/Beatrice.vst3"))

    def test_resolves_a_bundle_nested_under_the_install_folder(self):
        with tempfile.TemporaryDirectory() as directory:
            outer = Path(directory) / "beatrice-vst3"
            bundle = outer / "beatrice_2.0.0-rc.3.vst3"
            binary = bundle / "Contents" / "x86_64-win" / "beatrice_2.0.0-rc.3.vst3"
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b"dll")

            resolved = beatrice_worker.resolve_vst_binary(str(outer))

            self.assertEqual(
                Path(resolved),
                binary,
            )

    def test_accepts_a_direct_binary_path(self):
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "Beatrice.vst3"
            binary.write_bytes(b"dll")

            self.assertEqual(
                beatrice_worker.resolve_vst_binary(str(binary)), str(binary)
            )

    def test_explains_a_missing_bundle(self):
        with self.assertRaises(beatrice_worker.BeatriceLoadError):
            beatrice_worker.resolve_vst_binary(r"C:\definitely\not\here.vst3")


class PitchTests(unittest.TestCase):
    def test_matches_the_gui_formula_and_rounds_to_eighths(self):
        self.assertAlmostEqual(
            beatrice_worker.compute_pitch_shift(60.0, 0.0, 52.0), 8.0
        )
        self.assertAlmostEqual(
            beatrice_worker.compute_pitch_shift(60.0, 0.5, 52.0), 8.5
        )
        # 52 + 0 - 52 + 0.1 = 0.1 -> 0.125
        self.assertAlmostEqual(
            beatrice_worker.compute_pitch_shift(52.0, 0.0, 52.0, 0.1), 0.125
        )

    def test_clamps_to_the_vst_range(self):
        self.assertEqual(
            beatrice_worker.compute_pitch_shift(120.0, 0.0, 0.0), 24.0
        )
        self.assertEqual(
            beatrice_worker.compute_pitch_shift(0.0, 0.0, 120.0), -24.0
        )


class FakeProcessor:
    def __init__(self, block_size=4):
        self.block_size = block_size
        self.sample_rate = 48000
        self.latency_samples = 0
        self.blocks = []

    def process(self, block):
        self.blocks.append(block.copy())
        return block + 1.0

    def describe(self):
        return {"model": "fake"}


class StreamingConverterTests(unittest.TestCase):
    def test_waits_for_a_whole_block(self):
        converter = beatrice_worker.StreamingConverter(FakeProcessor(block_size=4))

        output, consumed = converter.push(np.zeros(2, dtype=np.float32))

        self.assertEqual(output.size, 0)
        self.assertEqual(consumed, 0)

    def test_consumes_only_whole_blocks_and_keeps_the_remainder(self):
        processor = FakeProcessor(block_size=4)
        converter = beatrice_worker.StreamingConverter(processor)

        output, consumed = converter.push(np.arange(10, dtype=np.float32))

        self.assertEqual(consumed, 8)
        self.assertEqual(output.size, 8)
        self.assertEqual([len(block) for block in processor.blocks], [4, 4])
        self.assertEqual(converter._pending.size, 2)

    def test_output_matches_consumed_samples(self):
        converter = beatrice_worker.StreamingConverter(FakeProcessor(block_size=480))

        output, consumed = converter.push(np.ones(960, dtype=np.float32))

        self.assertEqual(consumed, 960)
        self.assertEqual(output.size, 960)


class ValidationTests(unittest.TestCase):
    def test_rejects_an_unknown_backend_before_touching_disk(self):
        with self.assertRaises(beatrice_worker.BeatriceLoadError) as caught:
            beatrice_worker.build_processor({"backend": "meanvc2"})
        self.assertIn("Beatrice only", str(caught.exception))

    def test_requires_the_vst_path(self):
        with self.assertRaises(beatrice_worker.BeatriceLoadError) as caught:
            beatrice_worker.build_processor({"backend": "beatrice"})
        self.assertIn("VST3", str(caught.exception))

    def test_requires_the_model_path(self):
        with self.assertRaises(beatrice_worker.BeatriceLoadError) as caught:
            beatrice_worker.build_processor(
                {"backend": "beatrice", "vstPath": r"C:\missing.vst3"}
            )
        self.assertIn("model pack", str(caught.exception))

    def test_reports_an_incomplete_pack_before_importing_pedalboard(self):
        with tempfile.TemporaryDirectory() as directory:
            pack = Path(directory)
            model = pack / "beatrice_paraphernalia_test.toml"
            model.write_text("[voice.0]\naverage_pitch = 50.0\n", encoding="utf-8")
            binary = pack / "Beatrice.vst3"
            binary.write_bytes(b"dll")

            with self.assertRaises(beatrice_worker.BeatriceLoadError) as caught:
                beatrice_worker.build_processor(
                    {
                        "backend": "beatrice",
                        "vstPath": str(binary),
                        "modelPath": str(model),
                    }
                )
        self.assertIn("incomplete", str(caught.exception))
        self.assertIn("phone_extractor.bin", str(caught.exception))


class AudioPayloadTests(unittest.TestCase):
    def test_f32le_payload_round_trips(self):
        samples = np.array([0.0, 0.5, -0.5, 1.0], dtype="<f4")
        raw = frames.encode({"type": "audio", "seq": 1}, samples.tobytes())

        decoded = beatrice_worker._decode_audio(frames.receive(raw))

        np.testing.assert_allclose(decoded, samples)

    def test_rejects_payload_that_is_not_whole_float32_samples(self):
        raw = frames.encode({"type": "audio"}, b"\x00\x01\x02")

        with self.assertRaises(ValueError):
            beatrice_worker._decode_audio(frames.receive(raw))

    def test_rejects_empty_payload(self):
        raw = frames.encode({"type": "audio"}, b"")

        with self.assertRaises(ValueError):
            beatrice_worker._decode_audio(frames.receive(raw))


if __name__ == "__main__":
    unittest.main()
