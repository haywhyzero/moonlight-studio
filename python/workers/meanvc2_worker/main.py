"""MeanVC2 CPU voice-conversion worker.

This is the Python side of the ``meanvc2`` voice engine. It imports the user's
own MeanVC2 checkout (``runtime/run_rt.py``) and drives its ``VCRunner`` class
with microphone audio received over the shared localhost WebSocket IPC.

It does **not** bundle MeanVC2, its checkpoints, or its Windows executable.
Point it at a checkout (Settings -> Voice Studio, or
``MOONLIGHT_MEANVC2_REPO``) whose ``initialization.py`` has downloaded the
model assets. The worker is CPU-only by design: MeanVC2's runtime supports
``--device cpu`` and the app never offers a GPU path for it.

Protocol
--------
Text JSON:
  {"type": "init", "config": {...}}      -> {"type": "ready", ...}
                                          or {"type": "degraded", "message": ...}
  {"type": "ping"}                       -> {"type": "pong"}
  {"type": "shutdown"}                   -> {"type": "shutdown_ack"}, closes

Binary (protocol v2, ``python/common/protocol/frames.py``):
  header {"type": "audio", "seq": n, "sampleRate": 48000, "channels": 1,
          "format": "f32le"} + float32 payload
    -> header {"type": "audio_result", "seq": n, "sampleRate": 48000,
               "channels": 1, "format": "f32le", "inputSamples": n}
       + float32 payload

One result is emitted per 2560-sample model block (160 ms at 16 kHz). The
result may be empty while the model is priming; ``inputSamples`` still releases
the app's input credit so backpressure does not stall before the first output.

Run standalone:
    python main.py --port 8805
"""

from __future__ import annotations

import argparse
import asyncio
import importlib.util
import json
import os
import sys
import traceback

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "common"))

import numpy as np
import websockets

from protocol import auth, frames
from runtime import health

MAX_SOCKET_BYTES = 8 * 1024 * 1024
SUPPORTED_BACKENDS = {"meanvc2"}

CAPTURE_RATE = 48000
MODEL_RATE = 16000
# Upstream's realtime path feeds VCRunner exactly this block size (160 ms at
# 16 kHz). Its ASR frame grid and sample carry-over are tuned for it.
MODEL_CHUNK = 2560

_MODEL_ASSETS = {
    "40ms": {
        "checkpoint": "ckpts/pretrained_models/meanvc2_40ms_40ms.safetensors",
        "config": "src/config/config_40ms_40ms.json",
        "asr": "preprocess/ckpts/fastu2pp_80ms.pt",
    },
    "120ms": {
        "checkpoint": "ckpts/pretrained_models/meanvc2_120ms_40ms.safetensors",
        "config": "src/config/config_120ms_40ms.json",
        "asr": "preprocess/ckpts/fastu2pp_160ms.pt",
    },
}

_COMMON_ASSETS = (
    "runtime/run_rt.py",
    "ckpts/vocos/vocos.pt",
    "preprocess/ckpts/wavlm_large_finetune.pth",
    "preprocess/ckpts/wavlm_large_cfg.pt",
)


def _log(message: str) -> None:
    print(f"[meanvc2_worker] {message}", flush=True)


def _torch_thread_count(config: dict) -> int:
    """Torch threads for CPU inference, capped so the app UI stays responsive.

    MeanVC2's upstream ``VCRunner.__init__`` runs ``torch.set_num_threads(1)``
    unconditionally, which pins both the (multi-minute) model load and every
    realtime block to one core. Default to a conservative 4 threads.
    ``MOONLIGHT_TORCH_THREADS`` (or the ``torchThreads`` init config)
    overrides it; 1 reproduces upstream.
    """
    raw = config.get("torchThreads") if isinstance(config, dict) else None
    if raw is None:
        raw = os.environ.get("MOONLIGHT_TORCH_THREADS", "")
    try:
        threads = int(raw)
    except (TypeError, ValueError):
        threads = 4
    return max(1, min(threads, os.cpu_count() or 1))


def _apply_torch_threads(config: dict) -> int:
    threads = _torch_thread_count(config)
    try:
        import torch

        torch.set_num_threads(threads)
        try:
            torch.set_num_interop_threads(max(1, min(threads, os.cpu_count() or 1)))
        except RuntimeError:
            pass  # inter-op pool already started; intra-op is what matters
    except Exception:  # noqa: BLE001 - torch import failure surfaces later
        pass
    _log(f"torch threads={threads}")
    return threads


def _int(config: dict, key: str, fallback: int) -> int:
    try:
        return int(config.get(key, fallback))
    except (TypeError, ValueError):
        return fallback


def _load_meanvc2_module(repo_path: str):
    """Import upstream ``runtime/run_rt.py`` without running its CLI."""
    runtime_dir = os.path.join(repo_path, "runtime")
    script = os.path.join(runtime_dir, "run_rt.py")
    if not os.path.isfile(script):
        raise RuntimeError(
            f"MeanVC2 checkout at \"{repo_path}\" does not contain "
            "runtime/run_rt.py."
        )
    # ``run_rt`` imports ``src.dit`` / ``src.speaker``. When executed as a
    # script Python puts ``<repo>/runtime`` on sys.path automatically; when we
    # load it by path we must add that directory ourselves.
    for path in (runtime_dir, repo_path):
        if path not in sys.path:
            sys.path.insert(0, path)

    spec = importlib.util.spec_from_file_location("meanvc2_runtime", script)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load MeanVC2 entry point at {script}.")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def required_assets(repo_path: str, model: str) -> tuple[str, ...]:
    assets = _MODEL_ASSETS[model]
    return _COMMON_ASSETS + (assets["checkpoint"], assets["config"], assets["asr"])


def _missing_assets(repo_path: str, model: str) -> list[str]:
    missing = []
    for relative in required_assets(repo_path, model):
        path = os.path.join(repo_path, *relative.split("/"))
        if not os.path.isfile(path):
            missing.append(relative)
    return missing


class StreamingConverter:
    """Resample capture audio, feed fixed 16 kHz blocks to ``VCRunner``.

    ``VCRunner.process_chunk`` is stateful and must receive contiguous audio in
    upstream's 2560-sample units. The resamplers are streaming (``soxr``), so
    block boundaries do not introduce clicks.
    """

    def __init__(self, vc, capture_rate: int = CAPTURE_RATE, chunk: int = MODEL_CHUNK):
        import soxr

        self.vc = vc
        self.capture_rate = int(capture_rate)
        self.model_rate = MODEL_RATE
        self.chunk = int(chunk) if chunk else MODEL_CHUNK
        self._to_model = soxr.ResampleStream(
            self.capture_rate, self.model_rate, 1, dtype="float32"
        )
        self._to_capture = soxr.ResampleStream(
            self.model_rate, self.capture_rate, 1, dtype="float32"
        )
        self._pending = np.zeros(0, dtype=np.float32)

    def push(self, samples: np.ndarray) -> tuple[np.ndarray, int]:
        """Return (output at capture rate, consumed input samples)."""
        samples = np.asarray(samples, dtype=np.float32).reshape(-1)
        if samples.size:
            resampled = self._to_model.resample_chunk(samples).reshape(-1)
            if resampled.size:
                self._pending = np.concatenate([self._pending, resampled])

        if self._pending.size < self.chunk:
            return np.zeros(0, dtype=np.float32), 0

        parts: list[np.ndarray] = []
        consumed = 0
        while self._pending.size >= self.chunk:
            block = self._pending[: self.chunk]
            self._pending = self._pending[self.chunk :].copy()
            consumed += self.chunk
            converted = self.vc.process_chunk(block)
            if converted is not None and converted.size:
                parts.append(np.asarray(converted, dtype=np.float32).reshape(-1))

        input_samples = int(round(consumed * self.capture_rate / self.model_rate))
        if not parts:
            return np.zeros(0, dtype=np.float32), input_samples

        output = np.concatenate(parts)
        output = self._to_capture.resample_chunk(output).reshape(-1)
        return output.astype(np.float32, copy=False), input_samples


def build_converter(config: dict) -> StreamingConverter:
    """Load the user's MeanVC2 checkout and return a streaming converter."""
    backend = str(config.get("backend", "meanvc2")).strip().lower()
    if backend not in SUPPORTED_BACKENDS:
        raise RuntimeError(
            f"Unsupported voice backend \"{backend}\"; this worker hosts "
            "MeanVC2 only."
        )

    repo_path = str(
        config.get("meanvc2RepoPath")
        or os.environ.get("MOONLIGHT_MEANVC2_REPO", "")
    ).strip()
    if not repo_path:
        raise RuntimeError(
            "Set the MeanVC2 checkout path in Settings -> Voice Studio "
            "(or MOONLIGHT_MEANVC2_REPO)."
        )
    if not os.path.isdir(repo_path):
        raise RuntimeError(f"MeanVC2 checkout not found at \"{repo_path}\".")

    reference_path = str(config.get("referenceAudioPath") or "").strip()
    if not reference_path:
        raise RuntimeError(
            "MeanVC2 needs a reference recording. Choose one in Voice Studio."
        )
    if not os.path.isfile(reference_path):
        raise RuntimeError(
            f"The MeanVC2 reference recording is missing: \"{reference_path}\"."
        )

    model = str(config.get("model", "40ms")).strip().lower()
    if model not in _MODEL_ASSETS:
        raise RuntimeError(
            f"Unsupported MeanVC2 model \"{model}\". Use 40ms or 120ms."
        )

    missing = _missing_assets(repo_path, model)
    if missing:
        raise RuntimeError(
            "The MeanVC2 checkout is missing required model files: "
            + ", ".join(missing)
            + ". Run `python initialization.py --task train_"
            + ("40ms" if model == "40ms" else "120ms")
            + "` in that checkout."
        )

    _apply_torch_threads(config)
    module = _load_meanvc2_module(repo_path)
    try:
        # CPU-only by policy. The upstream runtime supports this path.
        # VCRunner.__init__ forces torch.set_num_threads(1); emit our own
        # progress marker so the app log shows where a cold first load is.
        _log(f"loading model={model} (cold load may take minutes)")
        # Upstream __init__ calls torch.set_num_threads(1) before the
        # expensive speaker-embedding extraction, so re-applying after
        # construction is too late for the load itself. Pin its call to
        # our budget for the duration of construction, then restore.
        budget = _torch_thread_count(config)
        _restore_threads = None
        try:
            import torch as _torch

            _orig_set = _torch.set_num_threads
            _torch.set_num_threads = lambda _n: _orig_set(budget)  # noqa: ARG005
            _restore_threads = _orig_set
        except Exception:  # noqa: BLE001 - fall back to post-init re-apply
            _restore_threads = None
        try:
            vc = module.VCRunner(
            target_wav=reference_path,
            device="cpu",
            model=model,
        )
        # Re-apply: upstream pinned threads to 1 inside __init__.
            _apply_torch_threads(config)
        finally:
            if _restore_threads is not None:
                try:
                    import torch as _torch2

                    _torch2.set_num_threads = _restore_threads
                except Exception:  # noqa: BLE001
                    pass
    except Exception as error:  # noqa: BLE001 - reported to the app
        raise RuntimeError(f"MeanVC2 could not load its models: {error}") from error

    # Upstream's realtime mode warms up on silence and then resets its caches,
    # so the first real utterance does not inherit warm-up state.
    try:
        chunk = int(getattr(vc, "CHUNK", MODEL_CHUNK) or MODEL_CHUNK)
        silence = np.zeros(chunk, dtype=np.float32)
        for _ in range(3):
            vc.process_chunk(silence)
        reset = getattr(vc, "_init_cache", None)
        if callable(reset):
            reset()
    except Exception as error:  # noqa: BLE001 - reported to the app
        raise RuntimeError(f"MeanVC2 failed its warm-up: {error}") from error

    sample_rate = _int(config, "sampleRate", CAPTURE_RATE)
    if sample_rate <= 0:
        sample_rate = CAPTURE_RATE

    converter = StreamingConverter(vc, capture_rate=sample_rate, chunk=chunk)
    _log(
        f"loaded model={model} device=cpu "
        f"capture={converter.capture_rate}Hz model={converter.model_rate}Hz"
    )
    return converter


def _decode_audio(frame) -> np.ndarray:
    payload = frames.payload_bytes(frame)
    if not payload:
        raise ValueError("Empty audio payload.")
    if len(payload) % 4 != 0:
        raise ValueError(
            f"Audio payload is {len(payload)} bytes, not a whole number of "
            "float32 samples."
        )
    return np.frombuffer(payload, dtype="<f4").astype(np.float32, copy=False)


async def handle(websocket):
    converter: StreamingConverter | None = None
    degrade_reason: str | None = None
    init_lock = asyncio.Lock()

    async for raw in websocket:
        try:
            frame = frames.receive(raw)
        except Exception as error:  # noqa: BLE001 - malformed client input
            await websocket.send(
                json.dumps(
                    {"type": "error", "message": f"Malformed message: {error}"}
                )
            )
            continue

        message_type = frame.get("type")

        if message_type == "init":
            async with init_lock:
                config = frame.get("config")
                if not isinstance(config, dict):
                    config = {}
                health.loading_model()
                try:
                    converter = await asyncio.to_thread(build_converter, config)
                    degrade_reason = None
                    health.ready()
                    await websocket.send(
                        json.dumps(
                            {
                                "type": "ready",
                                "backend": "meanvc2",
                                "sampleRate": converter.capture_rate,
                                "modelSampleRate": converter.model_rate,
                                "chunk": converter.chunk,
                                "model": config.get("model", "40ms"),
                            }
                        )
                    )
                    _log("ready")
                except Exception as error:  # noqa: BLE001 - degrade honestly
                    degrade_reason = str(error)
                    health.degraded(degrade_reason)
                    _log(f"degraded: {degrade_reason}")
                    await websocket.send(
                        json.dumps(
                            {"type": "degraded", "message": degrade_reason}
                        )
                    )
            continue

        if message_type == "audio":
            if converter is None:
                await websocket.send(
                    json.dumps(
                        {
                            "type": "error",
                            "seq": frame.get("seq"),
                            "message": degrade_reason
                            or "MeanVC2 is not initialized.",
                        }
                    )
                )
                continue
            try:
                samples = _decode_audio(frame)
                output, input_samples = await asyncio.to_thread(
                    converter.push, samples
                )
            except Exception as error:  # noqa: BLE001 - keep socket alive
                converter = None
                degrade_reason = f"MeanVC2 conversion failed: {error}"
                health.degraded(degrade_reason)
                _log(degrade_reason)
                await websocket.send(
                    json.dumps(
                        {
                            "type": "degraded",
                            "seq": frame.get("seq"),
                            "message": degrade_reason,
                        }
                    )
                )
                continue

            if input_samples <= 0:
                continue
            await websocket.send(
                frames.encode(
                    {
                        "type": "audio_result",
                        "seq": frame.get("seq"),
                        "sampleRate": converter.capture_rate,
                        "channels": 1,
                        "format": "f32le",
                        "inputSamples": int(input_samples),
                    },
                    output.tobytes(),
                )
            )
            continue

        if message_type == "ping":
            await websocket.send(json.dumps({"type": "pong"}))
            continue

        if message_type == "shutdown":
            await websocket.send(json.dumps({"type": "shutdown_ack"}))
            break

        await websocket.send(
            json.dumps(
                {
                    "type": "error",
                    "message": f"Unsupported message type: {message_type}",
                }
            )
        )


async def main(port: int) -> None:
    async with websockets.serve(
        auth.guard(handle),
        "127.0.0.1",
        port,
        max_size=MAX_SOCKET_BYTES,
        # Cold model load runs CPU-bound in a worker thread and starves
        # the event loop's GIL share for minutes; a 20s keepalive ping
        # test then looks like a hung worker and the client drops the
        # session. The app's own "ping" message and process liveness
        # are the real health signals.
        ping_interval=None,
        ping_timeout=None,
    ):
        # READY means "the socket accepts connections". Model loading happens
        # on init so a multi-GB checkpoint does not look like a hung process.
        health.ready()
        _log(f"listening on 127.0.0.1:{port}")
        await asyncio.Future()


def _run() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    args = parser.parse_args()
    try:
        asyncio.run(main(args.port))
    except KeyboardInterrupt:
        pass
    except Exception:  # noqa: BLE001 - surface to WorkerManager logs
        traceback.print_exc()
        health.fatal("meanvc2 worker crashed")
        raise


if __name__ == "__main__":
    _run()
