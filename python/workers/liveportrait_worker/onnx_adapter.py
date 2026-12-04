"""Persistent frame-by-frame LivePortrait inference using exported ONNX models."""

import logging
import os
from pathlib import Path
import sys

import cv2
import numpy as np


WORKER_DIR = Path(__file__).resolve().parent
LIVEPORTRAIT_DIR = WORKER_DIR / "liveportrait"
WEIGHTS_ENV = "MOONLIGHT_LIVEPORTRAIT_WEIGHTS"
DEFAULT_WEIGHTS_ROOT = LIVEPORTRAIT_DIR / "pretrained_weights"
sys.path.insert(0, str(WORKER_DIR.parent.parent / "common"))
sys.path.insert(0, str(LIVEPORTRAIT_DIR))

from onnx_session import create_session, execution_providers
from src.config.crop_config import CropConfig
from src.utils.crop import paste_back, prepare_paste_back
from src.utils.cropper import Cropper


MODEL_NAMES = (
    "appearance_feature_extractor",
    "motion_extractor",
    "warping_module",
    "spade_generator",
    "stitching_retargeting_module",
)

logger = logging.getLogger(__name__)

# Where the generated face is composited:
#   camera - onto the live camera frame, so the animated portrait keeps the
#            real room behind it (what a live avatar needs).
#   avatar - onto the uploaded portrait, keeping that image's background
#            (upstream LivePortrait's default for image-driven animation).
PASTE_TARGET_ENV = "MOONLIGHT_LIVEPORTRAIT_PASTE_TARGET"
PASTE_TARGETS = ("camera", "avatar")


def _decode_avatar_rgba(path):
    """Read an avatar image as RGB plus an optional alpha mask.

    Avatar files are often transparent PNG cut-outs. ``IMREAD_COLOR`` drops
    the alpha channel and leaves every transparent pixel black, which then
    becomes the background of the animated output. The RGB image is composited
    over white so the appearance feature has no black halo, and the alpha is
    returned so the cut-out shape can be used as the paste-back mask.
    """
    encoded = np.fromfile(path, dtype=np.uint8)
    decoded = cv2.imdecode(encoded, cv2.IMREAD_UNCHANGED)
    if decoded is None:
        raise ValueError(f"Unable to read avatar image: {path}")
    if decoded.ndim == 2:
        return cv2.cvtColor(decoded, cv2.COLOR_GRAY2RGB), None
    if decoded.shape[2] != 4:
        return cv2.cvtColor(decoded[..., :3], cv2.COLOR_BGR2RGB), None

    alpha = decoded[..., 3].astype(np.float32) / 255.0
    bgr = decoded[..., :3].astype(np.float32) * alpha[..., None]
    bgr += 255.0 * (1.0 - alpha[..., None])
    rgb = cv2.cvtColor(np.clip(bgr, 0, 255).astype(np.uint8), cv2.COLOR_BGR2RGB)
    return rgb, alpha


def _decode_avatar_rgb(path):
    return _decode_avatar_rgba(path)[0]


def _headpose_degrees(prediction):
    logits = prediction.astype(np.float32)
    logits -= np.max(logits, axis=1, keepdims=True)
    probabilities = np.exp(logits)
    probabilities /= np.sum(probabilities, axis=1, keepdims=True)
    bins = np.arange(66, dtype=np.float32)
    return (np.sum(probabilities * bins, axis=1) * 3.0 - 97.5)[:, None]


def _rotation_matrix(pitch, yaw, roll):
    pitch, yaw, roll = np.deg2rad([pitch, yaw, roll])
    cos_p, sin_p = np.cos(pitch), np.sin(pitch)
    cos_y, sin_y = np.cos(yaw), np.sin(yaw)
    cos_r, sin_r = np.cos(roll), np.sin(roll)

    rot_x = np.array(
        [[1, 0, 0], [0, cos_p, -sin_p], [0, sin_p, cos_p]],
        dtype=np.float32,
    )
    rot_y = np.array(
        [[cos_y, 0, sin_y], [0, 1, 0], [-sin_y, 0, cos_y]],
        dtype=np.float32,
    )
    rot_z = np.array(
        [[cos_r, -sin_r, 0], [sin_r, cos_r, 0], [0, 0, 1]],
        dtype=np.float32,
    )
    return (rot_z @ rot_y @ rot_x).T[None, ...]


def _node_shape(node):
    shape = getattr(node, "shape", None)
    return list(shape) if shape is not None else []


def _dim_value(dim):
    if isinstance(dim, int):
        return dim
    try:
        return int(dim)
    except (TypeError, ValueError):
        return None


def _find_exact(names, candidates, used):
    lowered = [name.lower() for name in names]
    for candidate in candidates:
        target = candidate.lower()
        for index, name in enumerate(lowered):
            if index in used:
                continue
            if name == target:
                return index
    return None


def _single_input_name(session):
    inputs = session.get_inputs()
    if len(inputs) != 1:
        raise RuntimeError(
            "Expected exactly one ONNX input for this LivePortrait graph, "
            f"found {[item.name for item in inputs]}"
        )
    return inputs[0].name


def _single_output_index(session):
    outputs = session.get_outputs()
    if len(outputs) != 1:
        raise RuntimeError(
            "Expected exactly one ONNX output for this LivePortrait graph, "
            f"found {[item.name for item in outputs]}"
        )
    return 0


# The local exports and the public ONNX mirror name the motion outputs
# differently. Both use the same order, so names are preferred and the
# declared order is the fallback.
MOTION_OUTPUT_ALIASES = (
    ("pitch", ("pitch",)),
    ("yaw", ("yaw",)),
    ("roll", ("roll",)),
    ("translation", ("translation", "t")),
    ("expression", ("expression", "exp")),
    ("scale", ("scale",)),
    ("keypoints", ("keypoints", "kp")),
)


def _resolve_motion_outputs(session):
    """Map each semantic motion value to its output index."""
    outputs = session.get_outputs()
    names = [item.name for item in outputs]
    mapping = {}
    used = set()
    for semantic, aliases in MOTION_OUTPUT_ALIASES:
        index = _find_exact(names, aliases, used)
        if index is None:
            continue
        mapping[semantic] = index
        used.add(index)
    for semantic, _ in MOTION_OUTPUT_ALIASES:
        if semantic in mapping:
            continue
        for index in range(len(outputs)):
            if index in used:
                continue
            mapping[semantic] = index
            used.add(index)
            break
    missing = [
        semantic
        for semantic, _ in MOTION_OUTPUT_ALIASES
        if semantic not in mapping
    ]
    if missing:
        raise RuntimeError(
            "Motion extractor is missing outputs: " + ", ".join(missing)
        )
    return mapping


WARPING_INPUT_ALIASES = (
    ("feature", ("feature", "feature_3d")),
    ("source_keypoints", ("source_keypoints", "kp_source")),
    ("driving_keypoints", ("driving_keypoints", "kp_driving")),
)


def _resolve_warping_inputs(session):
    """Map semantic warping inputs to the graph's input names."""
    inputs = session.get_inputs()
    names = [item.name for item in inputs]
    mapping = {}
    used = set()
    for semantic, aliases in WARPING_INPUT_ALIASES:
        index = _find_exact(names, aliases, used)
        if index is None:
            continue
        mapping[semantic] = inputs[index].name
        used.add(index)
    missing = [
        semantic
        for semantic, _ in WARPING_INPUT_ALIASES
        if semantic not in mapping
    ]
    if missing:
        raise RuntimeError(
            "Warping module is missing inputs: " + ", ".join(missing)
        )
    return mapping


def _resolve_warping_output_index(session):
    """Select the 256-channel warped feature among the warping outputs.

    The local export names it ``warped_feature``; the public graph returns
    ``output``, ``deformation``, and an autogenerated ``879`` tensor. The
    ``879`` tensor is the 4D, 256-channel feature the SPADE generator expects,
    so shape is the reliable selector when the name is not recognised.
    """
    outputs = session.get_outputs()
    names = [item.name for item in outputs]
    index = _find_exact(names, ("warped_feature",), set())
    if index is not None:
        return index
    for index, output in enumerate(outputs):
        shape = _node_shape(output)
        if len(shape) == 4 and _dim_value(shape[1]) == 256:
            return index
    raise RuntimeError(
        "Warping module has no 256-channel warped feature output; "
        f"outputs were {names}"
    )


class LivePortraitOnnxAdapter:
    def __init__(self, paste_target=None):
        target = paste_target or os.environ.get(PASTE_TARGET_ENV, "camera")
        target = str(target).strip().lower()
        if target not in PASTE_TARGETS:
            raise ValueError(
                f"{PASTE_TARGET_ENV} must be one of {PASTE_TARGETS}; "
                f"got {target!r}"
            )
        self.paste_target = target
        logger.info("LivePortrait paste-back target: %s", target)

        configured = os.environ.get(WEIGHTS_ENV, "").strip()
        weights_root = Path(configured) if configured else DEFAULT_WEIGHTS_ROOT
        self.weights_dir = weights_root / "liveportrait"
        missing = [
            f"{name}.onnx"
            for name in MODEL_NAMES
            if not (self.weights_dir / f"{name}.onnx").is_file()
        ]
        if missing:
            raise FileNotFoundError(
                "Missing LivePortrait ONNX exports: " + ", ".join(missing)
            )

        providers = execution_providers()
        self.sessions = {
            name: create_session(str(self.weights_dir / f"{name}.onnx"), providers)
            for name in MODEL_NAMES
        }
        self._resolve_model_io()

        self.crop_config = CropConfig()
        # The upstream defaults point into the vendored checkout. A model-manager
        # install keeps the same relative layout, so only the root changes.
        self.crop_config.insightface_root = str(weights_root / "insightface")
        self.crop_config.landmark_ckpt_path = str(
            weights_root / "liveportrait" / "landmark.onnx"
        )
        self.cropper = Cropper(crop_cfg=self.crop_config, device_id=0)
        mask_path = LIVEPORTRAIT_DIR / "src" / "utils" / "resources" / "mask_template.png"
        self.mask_crop = cv2.imread(str(mask_path), cv2.IMREAD_COLOR)
        if self.mask_crop is None:
            raise FileNotFoundError(f"Unable to load LivePortrait paste-back mask: {mask_path}")

        self.source_rgb = None
        self.source_crop_to_original = None
        self.source_mask = None
        self.source_crop_alpha = None
        self.source_keypoints = None
        self.source_transformed_keypoints = None
        self.source_motion = None
        self.source_feature = None
        self.first_driving_motion = None
        self.first_driving_rotation = None
        # Set after each process_frame so the worker can report the real
        # output dimensions (and, for protocol v2, the raw RGB output).
        self.last_output_size = None
        self.last_output_rgb = None

    def _resolve_model_io(self):
        """Discover each graph's tensor names instead of hardcoding them.

        The bundled exports and the public ONNX mirror use different names for
        the same tensors. Resolving once at load time keeps both layouts
        working and gives a clear error if a graph is not a LivePortrait
        export.
        """
        appearance = self.sessions["appearance_feature_extractor"]
        motion = self.sessions["motion_extractor"]
        warping = self.sessions["warping_module"]
        spade = self.sessions["spade_generator"]
        stitching = self.sessions["stitching_retargeting_module"]
        self.io = {
            "appearance_feature_extractor": {
                "input": _single_input_name(appearance),
                "output": _single_output_index(appearance),
            },
            "motion_extractor": {
                "input": _single_input_name(motion),
                "outputs": _resolve_motion_outputs(motion),
            },
            "warping_module": {
                "inputs": _resolve_warping_inputs(warping),
                "output": _resolve_warping_output_index(warping),
            },
            "spade_generator": {
                "input": _single_input_name(spade),
                "output": _single_output_index(spade),
            },
            "stitching_retargeting_module": {
                "input": _single_input_name(stitching),
                "output": _single_output_index(stitching),
            },
        }
        logger.info("LivePortrait graph interfaces: %s", self.io)

    @staticmethod
    def _model_image(image_rgb):
        image_256 = cv2.resize(
            image_rgb, (256, 256), interpolation=cv2.INTER_AREA
        )
        return np.ascontiguousarray(
            image_256.transpose(2, 0, 1)[None].astype(np.float32) / 255.0
        )

    def _extract_motion(self, image_rgb):
        interface = self.io["motion_extractor"]
        outputs = self.sessions["motion_extractor"].run(
            None,
            {interface["input"]: self._model_image(image_rgb)},
        )
        indexes = interface["outputs"]
        motion = {
            "pitch": _headpose_degrees(outputs[indexes["pitch"]]),
            "yaw": _headpose_degrees(outputs[indexes["yaw"]]),
            "roll": _headpose_degrees(outputs[indexes["roll"]]),
            "translation": outputs[indexes["translation"]]
            .reshape(1, 1, 3)
            .astype(np.float32),
            "expression": outputs[indexes["expression"]]
            .reshape(1, 21, 3)
            .astype(np.float32),
            "scale": outputs[indexes["scale"]]
            .reshape(1, 1, 1)
            .astype(np.float32),
            "keypoints": outputs[indexes["keypoints"]]
            .reshape(1, 21, 3)
            .astype(np.float32),
        }
        motion["rotation"] = _rotation_matrix(
            motion["pitch"][0, 0],
            motion["yaw"][0, 0],
            motion["roll"][0, 0],
        )
        return motion

    @staticmethod
    def _transform_keypoints(motion):
        translation = motion["translation"].copy()
        translation[..., 2] = 0
        return motion["scale"] * (
            motion["keypoints"] @ motion["rotation"] + motion["expression"]
        ) + translation

    def prepare(self, source_image_path):
        source_rgb, source_alpha = _decode_avatar_rgba(source_image_path)
        crop = self.cropper.crop_source_image(source_rgb, self.crop_config)
        if crop is None:
            raise RuntimeError("LivePortrait could not find a face in the avatar image")

        self.source_rgb = source_rgb
        self.source_crop_to_original = crop["M_c2o"]
        self.source_mask = prepare_paste_back(
            self.mask_crop,
            self.source_crop_to_original,
            (source_rgb.shape[1], source_rgb.shape[0]),
        )
        # A cut-out avatar's alpha, warped into the aligned crop space, tells
        # process_bgr which pixels belong to the person. Multiplying it into
        # the paste-back mask lets the camera background show around the
        # silhouette instead of pasting the portrait's rectangular image area.
        self.source_crop_alpha = None
        if source_alpha is not None:
            dsize = self.crop_config.dsize
            warped_alpha = cv2.warpAffine(
                source_alpha,
                crop["M_o2c"][:2],
                dsize=(dsize, dsize),
                flags=cv2.INTER_LINEAR,
                borderMode=cv2.BORDER_CONSTANT,
                borderValue=0,
            )
            self.source_crop_alpha = np.clip(warped_alpha, 0.0, 1.0)[..., None]
        source_crop = crop["img_crop_256x256"]
        self.source_motion = self._extract_motion(source_crop)
        self.source_keypoints = self.source_motion["keypoints"]
        self.source_transformed_keypoints = self._transform_keypoints(
            self.source_motion
        )
        appearance = self.io["appearance_feature_extractor"]
        self.source_feature = self.sessions[
            "appearance_feature_extractor"
        ].run(
            None,
            {appearance["input"]: self._model_image(source_crop)},
        )[appearance["output"]]
        self.first_driving_motion = None
        self.first_driving_rotation = None

    def _drive_keypoints(self, driving_motion):
        if self.first_driving_motion is None:
            self.first_driving_motion = driving_motion
            self.first_driving_rotation = driving_motion["rotation"]

        source = self.source_motion
        initial = self.first_driving_motion
        rotation = (
            driving_motion["rotation"]
            @ self.first_driving_rotation.transpose(0, 2, 1)
            @ source["rotation"]
        )
        expression = source["expression"] + (
            driving_motion["expression"] - initial["expression"]
        )
        scale = source["scale"] * np.divide(
            driving_motion["scale"],
            initial["scale"],
            out=np.ones_like(driving_motion["scale"]),
            where=np.abs(initial["scale"]) > 1e-8,
        )
        translation = source["translation"] + (
            driving_motion["translation"] - initial["translation"]
        )
        translation[..., 2] = 0
        keypoints = scale * (
            self.source_keypoints @ rotation + expression
        ) + translation

        stitch_input = np.concatenate(
            [
                self.source_transformed_keypoints.reshape(1, -1),
                keypoints.reshape(1, -1),
            ],
            axis=1,
        ).astype(np.float32)
        delta = self.sessions["stitching_retargeting_module"].run(
            None,
            {
                self.io["stitching_retargeting_module"]["input"]: stitch_input
            },
        )[self.io["stitching_retargeting_module"]["output"]]
        keypoints = keypoints + delta[:, :63].reshape(1, 21, 3)
        keypoints[..., :2] += delta[:, 63:65].reshape(1, 1, 2)
        return keypoints.astype(np.float32)

    def process_frame(self, frame_bytes, encode_png=True):
        encoded = np.frombuffer(frame_bytes, dtype=np.uint8)
        frame_bgr = cv2.imdecode(encoded, cv2.IMREAD_COLOR)
        if frame_bgr is None:
            raise ValueError("Unable to decode the incoming driving frame")
        return self.process_bgr(frame_bgr, encode_png=encode_png)

    def _store_output(self, output_rgb, encode_png):
        self.last_output_rgb = output_rgb
        self.last_output_size = (output_rgb.shape[1], output_rgb.shape[0])
        if not encode_png:
            return None
        success, encoded_output = cv2.imencode(
            ".png", cv2.cvtColor(output_rgb, cv2.COLOR_RGB2BGR)
        )
        if not success:
            raise RuntimeError("Failed to encode the generated LivePortrait frame")
        return encoded_output.tobytes()

    def _paste_mask_crop(self):
        """Paste mask in aligned crop space, restricted to cut-out pixels."""
        if self.source_crop_alpha is None:
            return self.mask_crop
        return np.clip(
            self.mask_crop.astype(np.float32) * self.source_crop_alpha,
            0,
            255,
        ).astype(np.uint8)

    def _paste_back(self, generated_rgb, driving_rgb, crop):
        """Composite the generated face into the full-size output frame.

        With the default ``camera`` target the face is pasted onto the live
        camera frame using that frame's own crop transform, so the animated
        portrait keeps the real background instead of the uploaded image's.
        A transparent avatar is additionally limited to its cut-out silhouette,
        so the camera background also shows around the head and shoulders.
        """
        if self.paste_target == "avatar":
            matrix = self.source_crop_to_original
            background = self.source_rgb
            mask = self.source_mask
        else:
            matrix = crop["M_c2o"]
            background = driving_rgb
            mask = prepare_paste_back(
                self._paste_mask_crop(),
                matrix,
                (driving_rgb.shape[1], driving_rgb.shape[0]),
            )
        return paste_back(generated_rgb, matrix, background, mask)

    def process_bgr(self, frame_bgr, encode_png=True):
        if self.source_rgb is None:
            raise RuntimeError("Call prepare with an avatar image before sending frames")
        frame_rgb = cv2.cvtColor(frame_bgr, cv2.COLOR_BGR2RGB)
        crop = self.cropper.crop_source_image(frame_rgb, self.crop_config)
        if crop is None:
            # A live camera loses the face for a frame or two (looking away,
            # hand over the lens). Passing the frame through keeps the stream
            # and the virtual camera alive instead of failing the pipeline.
            logger.warning("No face in the driving frame; passing it through")
            return self._store_output(frame_rgb, encode_png)

        driving_motion = self._extract_motion(crop["img_crop_256x256"])
        driving_keypoints = self._drive_keypoints(driving_motion)
        warping = self.io["warping_module"]
        warped_feature = self.sessions["warping_module"].run(
            None,
            {
                warping["inputs"]["feature"]: self.source_feature,
                warping["inputs"]["driving_keypoints"]: driving_keypoints,
                warping["inputs"]["source_keypoints"]: self.source_keypoints,
            },
        )[warping["output"]]
        spade = self.io["spade_generator"]
        generated = self.sessions["spade_generator"].run(
            None, {spade["input"]: warped_feature}
        )[spade["output"]]
        generated_rgb = np.clip(
            generated[0].transpose(1, 2, 0) * 255.0, 0, 255
        ).astype(np.uint8)
        output_rgb = self._paste_back(generated_rgb, frame_rgb, crop)
        return self._store_output(output_rgb, encode_png)
