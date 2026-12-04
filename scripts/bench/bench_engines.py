#!/usr/bin/env python3
"""Per-stage benchmark harness for the real ONNX engines.

Measures the production adapter/worker code, not mocks:

* InSwapper: face detection, 106-point landmarks, swap inference, alignment +
  paste-back, PNG/BGRA encode. The model session is wrapped so inference time
  is separated from OpenCV post-processing.
* LivePortrait: each of the five ONNX models, crop, paste-back, and the BGRA
  conversion the v2 protocol sends. Stage totals are collected from the actual
  `LivePortraitOnnxAdapter.process_bgr` call.

Provider policy comes from the same environment variables the app uses
(`MOONLIGHT_ORT_PROVIDER`, `MOONLIGHT_ORT_MODEL_PROVIDERS`), so a run here is
also a check of what production will do. A provider change needs a fresh
process - pass one `--provider` per invocation.

Examples (run with the repo .venv):

    .venv/Scripts/python scripts/bench/bench_engines.py inswapper \
        --frames 20 --json docs/perf/2026-11-17-inswapper.json

    .venv/Scripts/python scripts/bench/bench_engines.py liveportrait \
        --frames 5 --resolution 512x512 --json docs/perf/2026-11-17-liveportrait.json

    .venv/Scripts/python scripts/bench/bench_engines.py inswapper \
        --provider cpu --frames 10 --label inswapper-cpu

Follows scripts/bench/README.md: p50/p95 over >= 20 frames after warm-up
unless `--frames` says otherwise (LivePortrait is minutes per frame on the dev
floor), first call reported separately, machine/runtime/provider/input recorded.
"""

import argparse
import importlib.util
import json
import os
import platform
import statistics
import subprocess
import sys
import time
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path

import cv2
import numpy as np

ROOT = Path(__file__).resolve().parents[2]
PYTHON_ROOT = ROOT / "python"
COMMON_DIR = PYTHON_ROOT / "common"
LIVEPORTRAIT_DIR = PYTHON_ROOT / "workers" / "liveportrait_worker" / "liveportrait"
WORKERS_DIR = PYTHON_ROOT / "workers"

sys.path.insert(0, str(COMMON_DIR))
sys.path.insert(0, str(LIVEPORTRAIT_DIR))
sys.path.insert(0, str(WORKERS_DIR / "liveportrait_worker"))

from protocol import frames  # noqa: E402


class _TimedSession:
    """Proxy that records the duration of every `.run` call."""

    def __init__(self, name, session, bank):
        self._name = name
        self._session = session
        self._bank = bank

    def __getattr__(self, attribute):
        return getattr(self._session, attribute)

    def run(self, *args, **kwargs):
        start = time.perf_counter()
        try:
            return self._session.run(*args, **kwargs)
        finally:
            self._bank.add(self._name, time.perf_counter() - start)


class Timers:
    def __init__(self):
        self.samples = defaultdict(list)

    def add(self, name, seconds):
        self.samples[name].append(seconds)

    def mark(self):
        return {name: len(values) for name, values in self.samples.items()}

    def since(self, mark):
        result = {}
        for name, values in self.samples.items():
            start = mark.get(name, 0)
            if start < len(values):
                result[name] = sum(values[start:])
        return result


def pct(values, fraction):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, round((len(ordered) - 1) * fraction))]


def summarise(seconds):
    if not seconds:
        return None
    return {
        "count": len(seconds),
        "p50_ms": round(pct(seconds, 0.5) * 1000.0, 2),
        "p95_ms": round(pct(seconds, 0.95) * 1000.0, 2),
        "min_ms": round(min(seconds) * 1000.0, 2),
        "max_ms": round(max(seconds) * 1000.0, 2),
        "mean_ms": round(statistics.fmean(seconds) * 1000.0, 2),
    }


def add(seconds, value):
    if value is not None:
        seconds.append(value)


def rss_mb():
    import psutil

    return psutil.Process().memory_info().rss / (1024 * 1024)


def sha256(path):
    import hashlib

    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def input_record(path):
    image = cv2.imread(str(path), cv2.IMREAD_COLOR)
    if image is None:
        raise SystemExit(f"Could not read input image: {path}")
    return {
        "path": str(Path(path).as_posix()),
        "width": int(image.shape[1]),
        "height": int(image.shape[0]),
        "sha256": sha256(path),
    }


def machine_record():
    record = {
        "cpu": platform.processor() or platform.machine(),
        "cores": os.cpu_count(),
        "ram_gb": round(
            __import__("psutil").virtual_memory().total / (1024**3), 2
        ),
        "os": platform.platform(),
    }
    try:
        imported = subprocess.run(
            [
                "powershell",
                "-NoProfile",
                "-Command",
                "(Get-CimInstance Win32_VideoController).Name -join ', '",
            ],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        gpu = imported.stdout.strip()
        if gpu:
            record["gpu"] = gpu
    except Exception:  # noqa: BLE001 - GPU name is best-effort context
        pass
    if sys.platform == "win32":
        try:
            import winreg

            with winreg.OpenKey(
                winreg.HKEY_LOCAL_MACHINE,
                r"HARDWARE\DESCRIPTION\System\CentralProcessor\0",
            ) as key:
                record["cpu"] = winreg.QueryValueEx(key, "ProcessorNameString")[0].strip()
        except Exception:  # noqa: BLE001
            pass
    return record


def runtime_record(model_providers):
    import onnxruntime as ort
    import psutil

    return {
        "python": platform.python_version(),
        "onnxruntime": ort.__version__,
        "onnxruntime_available": sort_providers(ort.get_available_providers()),
        "opencv": cv2.__version__,
        "numpy": np.__version__,
        "psutil": psutil.__version__,
        "provider_env": os.environ.get("MOONLIGHT_ORT_PROVIDER", "auto"),
        "model_provider_env": model_providers or {},
    }


def sort_providers(providers):
    preferred = {"DmlExecutionProvider": 0, "CPUExecutionProvider": 1}
    return sorted(providers, key=lambda name: preferred.get(name, 99))


def session_providers(session):
    try:
        return session.get_providers()
    except Exception:  # noqa: BLE001 - a dead session has no providers
        return []


def load_worker_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise SystemExit(f"Could not load worker module: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def parse_resolution(value):
    if not value or value == "native":
        return None
    try:
        width, height = value.lower().split("x")
        return int(width), int(height)
    except ValueError as error:
        raise SystemExit(f"Invalid --resolution {value!r}; use WIDTHxHEIGHT.") from error


def prepare_driving(path, resolution):
    image = cv2.imread(str(path), cv2.IMREAD_COLOR)
    if image is None:
        raise SystemExit(f"Could not read driving frame: {path}")
    if resolution is not None:
        image = cv2.resize(image, resolution, interpolation=cv2.INTER_AREA)
    return image


def summarise_frames(per_frame, names):
    result = {}
    for name in names:
        values = [
            frame[name]
            for frame in per_frame
            if frame.get(name) is not None
        ]
        if values:
            result[name] = summarise(values)
    return result


def bench_inswapper(args, resolution):
    worker = load_worker_module(
        "bench_faceswap_worker",
        WORKERS_DIR / "faceswap_worker" / "main.py",
    )
    swapper_path = args.swapper_model
    recognition_path = args.recognition_model
    worker.validate_model_files(swapper_path, recognition_path)

    driver = prepare_driving(args.driving, resolution)
    encoded_input = cv2.imencode(".png", driver)[1].tobytes()

    timers = Timers()
    record = {
        "engine": "inswapper",
        "input": {
            "identity": input_record(args.identity),
            "driving": input_record(args.driving),
            "driving_used_width": int(driver.shape[1]),
            "driving_used_height": int(driver.shape[0]),
        },
        "cold": {},
    }

    started = time.perf_counter()
    runtime = worker.create_runtime(swapper_path, recognition_path)
    record["cold"]["create_runtime_s"] = round(time.perf_counter() - started, 2)
    cv2_module, face_analyzer, recognizer, swapper = runtime

    for name, model in face_analyzer.models.items():
        if getattr(model, "session", None) is not None:
            model.session = _TimedSession(
                f"analysis.{name}", model.session, timers
            )
    swapper.session = _TimedSession("swap.inference", swapper.session, timers)
    record["sessions"] = {
        f"analysis.{name}": sort_providers(session_providers(model.session))
        for name, model in face_analyzer.models.items()
        if getattr(model, "session", None) is not None
    }
    record["sessions"]["swap.inference"] = sort_providers(
        session_providers(swapper.session)
    )

    started = time.perf_counter()
    source_face = worker.prepare_identity(
        cv2_module, face_analyzer, recognizer, args.identity
    )
    record["cold"]["prepare_identity_s"] = round(time.perf_counter() - started, 2)

    def run_once():
        marks = timers.mark()
        start = time.perf_counter()
        faces = face_analyzer.get(driver)
        detect = time.perf_counter() - start

        target_face = worker.largest_face(faces)
        if target_face is None:
            raise SystemExit(
                "InSwapper benchmark found no face in the driving frame; "
                "choose a different --driving image."
            )

        start = time.perf_counter()
        swapped = swapper.get(driver, target_face, source_face, paste_back=True)
        swap = time.perf_counter() - start

        start = time.perf_counter()
        success, png = cv2.imencode(".png", swapped)
        if not success:
            raise SystemExit("PNG encode failed during benchmark.")
        encode_png = time.perf_counter() - start

        start = time.perf_counter()
        bgra = frames.bgr_to_bgra_bytes(swapped)
        encode_bgra = time.perf_counter() - start

        start = time.perf_counter()
        cv2.imdecode(np.frombuffer(encoded_input, dtype=np.uint8), cv2.IMREAD_COLOR)
        decode_png = time.perf_counter() - start

        stages = timers.since(marks)
        total = detect + swap + encode_bgra
        return {
            "detect": detect,
            "swap": swap,
            "encode_png": encode_png,
            "encode_bgra": encode_bgra,
            "decode_png": decode_png,
            "total": total,
            "analysis.detection": stages.get("analysis.detection"),
            "analysis.landmark_2d_106": stages.get("analysis.landmark_2d_106"),
            "swap.inference": stages.get("swap.inference"),
            "png_bytes": len(png),
            "bgra_bytes": len(bgra),
        }

    started = time.perf_counter()
    first = run_once()
    record["cold"]["first_frame_s"] = round(time.perf_counter() - started, 3)
    record["cold"]["first_frame_stages"] = first

    for _ in range(args.warmup):
        run_once()

    per_frame = []
    peak_rss = rss_mb()
    for _ in range(args.frames):
        per_frame.append(run_once())
        peak_rss = max(peak_rss, rss_mb())

    record["frames"] = len(per_frame)
    record["warmup_frames"] = args.warmup
    record["peak_rss_mb"] = round(peak_rss, 1)
    record["measurements"] = summarise_frames(
        per_frame,
        [
            "detect",
            "swap",
            "swap.inference",
            "analysis.detection",
            "analysis.landmark_2d_106",
            "encode_png",
            "encode_bgra",
            "decode_png",
            "total",
        ],
    )
    record["payload_bytes"] = {
        "png": per_frame[-1]["png_bytes"],
        "bgra": per_frame[-1]["bgra_bytes"],
    }
    return record


def bench_liveportrait(args, resolution):
    import onnx_adapter as adapter_module
    from onnx_adapter import MODEL_NAMES, LivePortraitOnnxAdapter

    driver = prepare_driving(args.driving, resolution)
    timers = Timers()
    record = {
        "engine": "liveportrait",
        "input": {
            "identity": input_record(args.identity),
            "driving": input_record(args.driving),
            "driving_used_width": int(driver.shape[1]),
            "driving_used_height": int(driver.shape[0]),
        },
        "cold": {},
    }

    started = time.perf_counter()
    adapter = LivePortraitOnnxAdapter()
    record["cold"]["adapter_create_s"] = round(time.perf_counter() - started, 2)
    record["sessions"] = {
        name: sort_providers(session_providers(adapter.sessions[name]))
        for name in MODEL_NAMES
    }
    for name in MODEL_NAMES:
        adapter.sessions[name] = _TimedSession(
            f"model.{name}", adapter.sessions[name], timers
        )

    original_crop = adapter.cropper.crop_source_image
    original_paste = adapter_module.paste_back

    def timed_crop(*args_, **kwargs_):
        start = time.perf_counter()
        try:
            return original_crop(*args_, **kwargs_)
        finally:
            timers.add("crop", time.perf_counter() - start)

    def timed_paste(*args_, **kwargs_):
        start = time.perf_counter()
        try:
            return original_paste(*args_, **kwargs_)
        finally:
            timers.add("paste", time.perf_counter() - start)

    adapter.cropper.crop_source_image = timed_crop
    adapter_module.paste_back = timed_paste

    started = time.perf_counter()
    adapter.prepare(args.identity)
    record["cold"]["prepare_s"] = round(time.perf_counter() - started, 2)

    def run_once():
        marks = timers.mark()
        start = time.perf_counter()
        adapter.process_bgr(driver, encode_png=False)
        total = time.perf_counter() - start

        start = time.perf_counter()
        payload = frames.rgb_to_bgra_bytes(adapter.last_output_rgb)
        encode_bgra = time.perf_counter() - start

        stages = timers.since(marks)
        output_width, output_height = adapter.last_output_size
        return {
            "frame": total,
            "crop": stages.get("crop"),
            "model.appearance_feature_extractor": stages.get(
                "model.appearance_feature_extractor"
            ),
            "model.motion_extractor": stages.get("model.motion_extractor"),
            "model.warping_module": stages.get("model.warping_module"),
            "model.spade_generator": stages.get("model.spade_generator"),
            "model.stitching_retargeting_module": stages.get(
                "model.stitching_retargeting_module"
            ),
            "paste": stages.get("paste"),
            "encode_bgra": encode_bgra,
            "bgra_bytes": len(payload),
            "output_width": int(output_width),
            "output_height": int(output_height),
        }

    started = time.perf_counter()
    first = run_once()
    record["cold"]["first_frame_s"] = round(time.perf_counter() - started, 3)
    record["cold"]["first_frame_stages"] = first
    record["output_size"] = [first["output_width"], first["output_height"]]

    for _ in range(args.warmup):
        run_once()

    per_frame = []
    peak_rss = rss_mb()
    for _ in range(args.frames):
        per_frame.append(run_once())
        peak_rss = max(peak_rss, rss_mb())

    record["frames"] = len(per_frame)
    record["warmup_frames"] = args.warmup
    record["peak_rss_mb"] = round(peak_rss, 1)
    stage_names = [
        "crop",
        "model.appearance_feature_extractor",
        "model.motion_extractor",
        "model.warping_module",
        "model.spade_generator",
        "model.stitching_retargeting_module",
        "paste",
        "encode_bgra",
        "frame",
    ]
    record["measurements"] = summarise_frames(per_frame, stage_names)
    # "other" is frame time not attributed to a wrapped session/crop/paste:
    # colour conversion, numpy keypoint math, and Python glue.
    for sample in per_frame:
        sample["other"] = max(
            0.0,
            sample["frame"]
            - sum(
                sample.get(name) or 0.0
                for name in stage_names
                if name not in ("frame", "encode_bgra")
            ),
        )
    record["measurements"]["other"] = summarise(
        [sample["other"] for sample in per_frame]
    )
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", choices=["inswapper", "liveportrait"])
    parser.add_argument("--frames", type=int, default=20)
    parser.add_argument("--warmup", type=int, default=2)
    parser.add_argument(
        "--provider",
        default=os.environ.get("MOONLIGHT_ORT_PROVIDER", "auto"),
        choices=["auto", "dml", "cpu"],
        help="Global ONNX provider policy for this process.",
    )
    parser.add_argument(
        "--model-provider",
        action="append",
        default=[],
        metavar="MODEL=POLICY",
        help="Per-model override, e.g. spade_generator=cpu (repeatable).",
    )
    parser.add_argument("--identity", default=str(ROOT / "testPic.png"))
    parser.add_argument("--driving", default=str(ROOT / "testPic2.png"))
    parser.add_argument(
        "--resolution",
        default="native",
        help="Resize the driving frame, e.g. 640x360; native keeps it.",
    )
    parser.add_argument(
        "--swapper-model",
        default=str(ROOT / "models" / "faceswap" / "inswapper_128.onnx"),
    )
    parser.add_argument(
        "--recognition-model",
        default=str(ROOT / "models" / "faceswap" / "recognition_model.onnx"),
    )
    parser.add_argument("--label", default=None)
    parser.add_argument("--json", default=None)
    args = parser.parse_args()

    model_providers = {}
    for item in args.model_provider:
        if "=" not in item:
            raise SystemExit(f"Invalid --model-provider {item!r}; use MODEL=POLICY.")
        model, policy = item.split("=", 1)
        if policy not in ("auto", "dml", "cpu"):
            raise SystemExit(f"Invalid policy {policy!r}; use auto, dml, or cpu.")
        model_providers[model] = policy

    os.environ["MOONLIGHT_ORT_PROVIDER"] = args.provider
    if model_providers:
        os.environ["MOONLIGHT_ORT_MODEL_PROVIDERS"] = json.dumps(model_providers)
    if args.frames < 1:
        raise SystemExit("--frames must be at least 1.")

    resolution = parse_resolution(args.resolution)
    result = {
        "date": datetime.now(timezone.utc).strftime("%Y-%m-%d"),
        "kind": "engine-bench",
        "label": args.label or f"{args.engine}-{args.provider}",
        "machine": machine_record(),
        "runtime": runtime_record(model_providers),
        "args": {
            "engine": args.engine,
            "frames": args.frames,
            "warmup": args.warmup,
            "provider": args.provider,
            "model_providers": model_providers,
            "resolution": args.resolution,
        },
    }

    if args.engine == "inswapper":
        result["measurements"] = bench_inswapper(args, resolution)
    else:
        result["measurements"] = bench_liveportrait(args, resolution)

    print(json.dumps(result, indent=2))

    if args.json:
        output = Path(args.json)
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
        print(f"\nWrote {output}", file=sys.stderr)


if __name__ == "__main__":
    main()
