import os
import sys
import unittest
from pathlib import Path
from unittest import mock

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPOSITORY_ROOT / "python" / "common"))

import onnx_session  # noqa: E402


class ProviderPolicyTests(unittest.TestCase):
    def setUp(self):
        self._saved = {
            key: os.environ.get(key)
            for key in (
                onnx_session.PROVIDER_ENV,
                onnx_session.MODEL_PROVIDER_ENV,
                onnx_session.INTRA_OP_THREADS_ENV,
            )
        }
        for key in self._saved:
            os.environ.pop(key, None)

    def tearDown(self):
        for key, value in self._saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    def _with_providers(self, available):
        return mock.patch(
            "onnxruntime.get_available_providers",
            return_value=available,
        )

    def test_default_policy_is_auto(self):
        self.assertEqual(onnx_session.provider_policy("inswapper_128"), "auto")

    def test_cpu_policy_returns_only_cpu(self):
        os.environ[onnx_session.PROVIDER_ENV] = "cpu"
        with self._with_providers(["DmlExecutionProvider", "CPUExecutionProvider"]):
            self.assertEqual(
                onnx_session.execution_providers("inswapper_128"),
                ["CPUExecutionProvider"],
            )

    def test_invalid_global_policy_falls_back_to_auto(self):
        os.environ[onnx_session.PROVIDER_ENV] = "gpu"
        self.assertEqual(onnx_session.provider_policy(), "auto")

    def test_per_model_policy_overrides_the_global_one(self):
        os.environ[onnx_session.PROVIDER_ENV] = "auto"
        os.environ[onnx_session.MODEL_PROVIDER_ENV] = (
            '{"spade_generator": "cpu"}'
        )
        with self._with_providers(["DmlExecutionProvider", "CPUExecutionProvider"]):
            self.assertEqual(
                onnx_session.execution_providers("spade_generator.onnx"),
                ["CPUExecutionProvider"],
            )
            self.assertEqual(
                onnx_session.execution_providers("warping_module.onnx"),
                ["DmlExecutionProvider", "CPUExecutionProvider"],
            )

    def test_per_model_policy_accepts_paths_and_stems(self):
        os.environ[onnx_session.MODEL_PROVIDER_ENV] = (
            '{"spade_generator.onnx": "cpu"}'
        )
        self.assertEqual(
            onnx_session.provider_policy("models/liveportrait/spade_generator.onnx"),
            "cpu",
        )
        self.assertEqual(
            onnx_session.provider_policy("models/liveportrait/spade_generator"),
            "cpu",
        )

    def test_invalid_model_json_is_ignored(self):
        os.environ[onnx_session.MODEL_PROVIDER_ENV] = "{not json"
        self.assertEqual(onnx_session.provider_policy("motion_extractor"), "auto")

    def test_invalid_per_model_value_is_ignored(self):
        os.environ[onnx_session.MODEL_PROVIDER_ENV] = (
            '{"motion_extractor": "metal"}'
        )
        self.assertEqual(
            onnx_session.provider_policy("motion_extractor"), "auto"
        )

    def test_explicit_dml_fails_loudly_when_unavailable(self):
        os.environ[onnx_session.PROVIDER_ENV] = "dml"
        with self._with_providers(["CPUExecutionProvider"]):
            with self.assertRaisesRegex(RuntimeError, "DirectML"):
                onnx_session.execution_providers("inswapper_128")

    def test_providers_for_model_applies_cpu_policy(self):
        os.environ[onnx_session.MODEL_PROVIDER_ENV] = (
            '{"det_10g": "cpu"}'
        )
        self.assertEqual(
            onnx_session.providers_for_model(
                "det_10g.onnx",
                ["DmlExecutionProvider", "CPUExecutionProvider"],
            ),
            ["CPUExecutionProvider"],
        )

    def test_session_options_respects_thread_setting(self):
        os.environ[onnx_session.INTRA_OP_THREADS_ENV] = "2"
        options = onnx_session.session_options(["CPUExecutionProvider"])
        self.assertEqual(options.intra_op_num_threads, 2)

    def test_session_options_disables_mem_pattern_for_directml(self):
        options = onnx_session.session_options(
            ["DmlExecutionProvider", "CPUExecutionProvider"]
        )
        self.assertFalse(options.enable_mem_pattern)


if __name__ == "__main__":
    unittest.main()
