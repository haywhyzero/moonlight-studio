"""Export the bundled LivePortrait PyTorch checkpoints to fixed-shape ONNX."""

import argparse
import gc
import os
from pathlib import Path
import sys

import onnx
import onnxruntime as ort
import numpy as np
import torch
from torch.onnx.symbolic_helper import _get_const
import yaml


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
LIVEPORTRAIT_ROOT = (
    REPOSITORY_ROOT / "python" / "workers" / "liveportrait_worker" / "liveportrait"
)
WEIGHTS_ROOT = LIVEPORTRAIT_ROOT / "pretrained_weights"
SOURCE_ROOT = LIVEPORTRAIT_ROOT / "src"
sys.path.insert(0, str(LIVEPORTRAIT_ROOT))

from src.modules.appearance_feature_extractor import AppearanceFeatureExtractor
from src.modules.motion_extractor import MotionExtractor
from src.modules.spade_generator import SPADEDecoder
from src.modules.stitching_retargeting_network import StitchingRetargetingNetwork
from src.modules.warping_network import WarpingNetwork


def _load_state_dict(path):
    if not path.is_file():
        raise FileNotFoundError(f"Missing LivePortrait checkpoint: {path}")
    state = torch.load(path, map_location="cpu", weights_only=True)
    if not isinstance(state, dict):
        raise RuntimeError(f"Checkpoint does not contain a state dictionary: {path}")
    return state


class MotionOutputs(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model

    def forward(self, image):
        values = self.model(image)
        return (
            values["pitch"],
            values["yaw"],
            values["roll"],
            values["t"],
            values["exp"],
            values["scale"],
            values["kp"],
        )


class WarpingOutput(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model

    def forward(self, feature, kp_driving, kp_source):
        return self.model(feature, kp_driving, kp_source)["out"]


def _export(module, inputs, output_path, input_names, output_names):
    module.eval()
    temporary_path = output_path.with_name(output_path.stem + ".tmp.onnx")
    try:
        with torch.inference_mode():
            torch.onnx.register_custom_op_symbolic(
                "aten::grid_sampler", _grid_sampler_symbolic, 20
            )
            expected = module(*inputs)
            torch.onnx.export(
                module,
                inputs,
                str(temporary_path),
                export_params=True,
                opset_version=20,
                do_constant_folding=True,
                input_names=input_names,
                output_names=output_names,
                dynamo=False,
            )
        graph = onnx.load(str(temporary_path))
        onnx.checker.check_model(graph)
        session = ort.InferenceSession(
            str(temporary_path), providers=["CPUExecutionProvider"]
        )
        actual = session.run(
            output_names,
            {
                input_name: value.detach().cpu().numpy()
                for input_name, value in zip(input_names, inputs)
            },
        )
        expected_outputs = expected if isinstance(expected, tuple) else (expected,)
        for output_name, expected_value, actual_value in zip(
            output_names, expected_outputs, actual
        ):
            expected_array = expected_value.detach().cpu().numpy()
            if not np.all(np.isfinite(actual_value)):
                raise RuntimeError(f"{output_name} contains non-finite ONNX output")
            if not np.allclose(expected_array, actual_value, rtol=1e-3, atol=1e-4):
                max_error = float(np.max(np.abs(expected_array - actual_value)))
                raise RuntimeError(
                    f"{output_name} differs between PyTorch and ONNX "
                    f"(max absolute error {max_error:.6g})"
                )
        del session
        os.replace(temporary_path, output_path)
        print(
            f"Exported and CPU-validated {output_path} "
            f"({output_path.stat().st_size:,} bytes)"
        )
    finally:
        if temporary_path.exists():
            temporary_path.unlink()


def _grid_sampler_symbolic(
    graph, image, grid, interpolation_mode, padding_mode, align_corners
):
    interpolation = _get_const(
        interpolation_mode, "i", "interpolation_mode"
    )
    padding = _get_const(padding_mode, "i", "padding_mode")
    align_corners = _get_const(align_corners, "b", "align_corners")
    interpolation_names = ("linear", "nearest", "cubic")
    padding_names = ("zeros", "border", "reflection")
    return graph.op(
        "GridSample",
        image,
        grid,
        mode_s=interpolation_names[interpolation],
        padding_mode_s=padding_names[padding],
        align_corners_i=int(align_corners),
    )


def _build_model(name, model_config):
    weights = WEIGHTS_ROOT / "liveportrait"
    if name == "appearance_feature_extractor":
        model = AppearanceFeatureExtractor(
            **model_config["appearance_feature_extractor_params"]
        )
    elif name == "motion_extractor":
        model = MotionOutputs(
            MotionExtractor(**model_config["motion_extractor_params"])
        )
    elif name == "warping_module":
        model = WarpingOutput(
            WarpingNetwork(**model_config["warping_module_params"])
        )
    elif name == "spade_generator":
        model = SPADEDecoder(**model_config["spade_generator_params"])
    elif name == "stitching_retargeting_module":
        config = model_config["stitching_retargeting_module_params"]["stitching"]
        model = StitchingRetargetingNetwork(**config)
        checkpoint = _load_state_dict(
            weights / "retargeting_models" / "stitching_retargeting_module.pth"
        )
        state = checkpoint["retarget_shoulder"]
        state = {key.removeprefix("module."): value for key, value in state.items()}
        model.load_state_dict(state, strict=True)
        return model
    else:
        raise ValueError(f"Unknown LivePortrait model: {name}")

    checkpoint = _load_state_dict(weights / "base_models" / f"{name}.pth")
    target = model.model if isinstance(model, (MotionOutputs, WarpingOutput)) else model
    target.load_state_dict(checkpoint, strict=True)
    return model


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=WEIGHTS_ROOT / "liveportrait",
        help="Directory for generated ONNX graphs.",
    )
    args = parser.parse_args()
    args.output_dir.mkdir(parents=True, exist_ok=True)

    torch.set_num_threads(max(1, min(4, os.cpu_count() or 1)))
    torch.manual_seed(2026)
    config_path = SOURCE_ROOT / "config" / "models.yaml"
    with config_path.open("r", encoding="utf-8") as file:
        model_config = yaml.safe_load(file)["model_params"]
    examples = {
        "appearance_feature_extractor": (
            torch.rand(1, 3, 256, 256),
            ["image"],
            ["feature"],
        ),
        "motion_extractor": (
            torch.rand(1, 3, 256, 256),
            ["image"],
            ["pitch", "yaw", "roll", "translation", "expression", "scale", "keypoints"],
        ),
        "warping_module": (
            (
                torch.randn(1, 32, 16, 64, 64),
                torch.randn(1, 21, 3) * 0.1,
                torch.randn(1, 21, 3) * 0.1,
            ),
            ["feature", "driving_keypoints", "source_keypoints"],
            ["warped_feature"],
        ),
        "spade_generator": (
            (torch.randn(1, 256, 64, 64),),
            ["warped_feature"],
            ["image"],
        ),
        "stitching_retargeting_module": (
            (torch.randn(1, 126),),
            ["source_and_driving_keypoints"],
            ["keypoint_delta"],
        ),
    }

    for name in examples:
        model = _build_model(name, model_config)
        example_inputs, input_names, output_names = examples[name]
        if not isinstance(example_inputs, tuple):
            example_inputs = (example_inputs,)
        _export(
            model,
            example_inputs,
            args.output_dir / f"{name}.onnx",
            input_names,
            output_names,
        )
        del model
        gc.collect()


if __name__ == "__main__":
    main()
