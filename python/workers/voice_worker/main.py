"""Seed-VC realtime voice-conversion worker.

This is the Python side of the ``seed_vc`` voice engine. It hosts the real
Seed-VC realtime checkpoint (the same code path as upstream
``real-time-gui.py``) and streams converted audio back to Flutter over the
shared localhost WebSocket IPC (see ``docs/worker-protocol.md``).

It does **not** bundle Seed-VC. Point the worker at a checkout (Settings ->
Seed-VC runtime, or ``MOONLIGHT_SEEDVC_REPO``) that has Seed-VC installed in
the selected Python environment. Without that checkout, or without a CUDA/MPS
device, the worker reports ``degraded`` over the socket and the app keeps the
microphone on its raw passthrough path.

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

The worker accumulates input into Seed-VC's fixed blocks, so one result is
emitted per block (roughly ``blockTimeMs`` of audio). The Dart engine slices
that into capture-sized frames for the virtual microphone.

Run standalone:
    python main.py --port 8804
"""

from __future__ import annotations

import argparse
import asyncio
import importlib.util
import json
import math
import os
import sys
import traceback

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "common"))

import numpy as np
import websockets

from protocol import auth, frames
from runtime import health

MAX_SOCKET_BYTES = 8 * 1024 * 1024
SUPPORTED_BACKENDS = {"seed_vc"}


def _log(message: str) -> None:
    print(f"[voice_worker] {message}", flush=True)


def _float(config: dict, key: str, fallback: float) -> float:
    try:
        return float(config.get(key, fallback))
    except (TypeError, ValueError):
        return fallback


def _int(config: dict, key: str, fallback: int) -> int:
    try:
        return int(config.get(key, fallback))
    except (TypeError, ValueError):
        return fallback


def _bool(config: dict, key: str, fallback: bool) -> bool:
    value = config.get(key, fallback)
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        return value.strip().lower() in {"1", "true", "yes", "on"}
    return bool(value)


def block_frame_samples(sample_rate: int, block_time: float) -> int:
    """Seed-VC's frame alignment: blocks are whole 20 ms units at 50 fps."""
    zc = max(1, int(sample_rate) // 50)
    return max(zc, int(round(block_time * sample_rate / zc)) * zc)


def _load_seedvc_module(repo_path: str):
    """Import upstream ``real-time-gui.py`` without running its GUI."""
    script = os.path.join(repo_path, "real-time-gui.py")
    if not os.path.isfile(script):
        raise RuntimeError(
            f"Seed-VC checkout at \"{repo_path}\" does not contain "
            "real-time-gui.py."
        )
    if repo_path not in sys.path:
        sys.path.insert(0, repo_path)
    try:
        from dotenv import load_dotenv

        load_dotenv(os.path.join(repo_path, ".env"))
    except Exception:
        # .env is optional; missing python-dotenv is reported by the probe.
        pass

    spec = importlib.util.spec_from_file_location("seedvc_realtime", script)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load Seed-VC entry point at {script}.")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _resolve_device(torch, requested: str):
    wanted = (requested or "auto").strip().lower()
    if wanted in {"cuda", "gpu"}:
        wanted = "cuda:0"
    if wanted.startswith("cuda"):
        if not torch.cuda.is_available():
            raise RuntimeError(
                "Seed-VC was set to CUDA but this machine has no usable CUDA "
                "device."
            )
        return torch.device(wanted)
    if wanted == "mps":
        if not torch.backends.mps.is_available():
            raise RuntimeError("Seed-VC was set to MPS but it is unavailable.")
        return torch.device("mps")
    if wanted == "auto":
        if torch.cuda.is_available():
            return torch.device("cuda:0")
        if torch.backends.mps.is_available():
            return torch.device("mps")
        raise RuntimeError(
            "Seed-VC realtime needs a CUDA or Apple MPS device. CPU-only "
            "execution is not supported by the realtime path; the app will "
            "keep the microphone on passthrough."
        )
    raise RuntimeError(
        f"Unsupported Seed-VC device \"{requested}\". Use auto, cuda, cuda:N, "
        "or mps."
    )


class RealtimeConverter:
    """Block-framed adapter around Seed-VC's own realtime inference code.

    The buffer/SOLA math mirrors upstream ``real-time-gui.py``'s
    ``start_vc``/``audio_callback`` so the conversion is the real Seed-VC
    realtime algorithm, driven by our IPC audio blocks instead of sounddevice.
    Additions made here, both documented in docs/seed-vc-integration.md:

    * Silence gating: blocks quieter than ``silenceThresholdDb`` skip
      inference and return silence. The model is never fed synthetic audio.
    * No VAD model: upstream's optional fsmn-vad pass is not loaded, so this
      worker does not download an extra model just to run.
    """

    def __init__(
        self,
        module,
        model_set,
        device,
        reference_path: str,
        sample_rate: int,
        block_time: float,
        crossfade_time: float = 0.05,
        extra_time_ce: float = 2.5,
        extra_time: float = 0.5,
        extra_time_right: float = 0.02,
        diffusion_steps: int = 10,
        inference_cfg_rate: float = 0.7,
        max_prompt_length: float = 3.0,
        silence_threshold_db: float = -50.0,
    ) -> None:
        import librosa
        import torch
        import torch.nn.functional as F
        import torchaudio.transforms as tat

        self.module = module
        self.model_set = model_set
        self.device = device
        self.torch = torch
        self.functional = F
        self.librosa = librosa

        self.sample_rate = int(sample_rate)
        self.diffusion_steps = max(1, int(diffusion_steps))
        self.inference_cfg_rate = float(inference_cfg_rate)
        self.max_prompt_length = float(max_prompt_length)
        self.silence_threshold = 10 ** (silence_threshold_db / 20.0)

        model_sr = int(model_set[-1]["sampling_rate"])
        self.model_sample_rate = model_sr
        self.reference_wav, _ = librosa.load(reference_path, sr=model_sr)
        self.reference_name = reference_path

        zc = max(1, self.sample_rate // 50)
        self.zc = zc
        self.block_frame = block_frame_samples(self.sample_rate, block_time)
        self.block_frame_16k = 320 * self.block_frame // zc
        self.crossfade_frame = (
            int(round(crossfade_time * self.sample_rate / zc)) * zc
        )
        self.sola_buffer_frame = min(self.crossfade_frame, 4 * zc)
        self.sola_search_frame = zc
        self.extra_frame = int(round(extra_time_ce * self.sample_rate / zc)) * zc
        self.extra_frame_right = (
            int(round(extra_time_right * self.sample_rate / zc)) * zc
        )
        self.skip_head = self.extra_frame // zc
        self.skip_tail = self.extra_frame_right // zc
        self.return_length = (
            self.block_frame + self.sola_buffer_frame + self.sola_search_frame
        ) // zc
        self.ce_difference = extra_time_ce - extra_time
        if self.ce_difference < 0:
            raise RuntimeError(
                "Seed-VC content-encoder context must be larger than the DiT "
                "context."
            )

        total_frames = (
            self.extra_frame
            + self.crossfade_frame
            + self.sola_search_frame
            + self.block_frame
            + self.extra_frame_right
        )
        self.input_wav = torch.zeros(
            total_frames, device=device, dtype=torch.float32
        )
        self.input_wav_res = torch.zeros(
            320 * total_frames // zc, device=device, dtype=torch.float32
        )
        self.sola_buffer = torch.zeros(
            self.sola_buffer_frame, device=device, dtype=torch.float32
        )
        self.fade_in_window = (
            torch.sin(
                0.5
                * math.pi
                * torch.linspace(
                    0.0,
                    1.0,
                    steps=self.sola_buffer_frame,
                    device=device,
                    dtype=torch.float32,
                )
            )
            ** 2
        )
        self.fade_out_window = 1 - self.fade_in_window
        self.resampler2 = (
            tat.Resample(orig_freq=model_sr, new_freq=self.sample_rate).to(device)
            if model_sr != self.sample_rate
            else None
        )

        self._pending = np.zeros(0, dtype=np.float32)
        self._buffered_messages = 0
        self._messages_per_block = 1
        self._last_message_samples = 0

    def push(self, samples: np.ndarray) -> tuple[np.ndarray, int, int] | None:
        """Add captured samples; return (output, seq_messages, input_samples)."""
        samples = np.asarray(samples, dtype=np.float32).reshape(-1)
        if samples.size == 0:
            return None
        self._pending = np.concatenate([self._pending, samples])
        if self._pending.size >= self.block_frame:
            block = self._pending[: self.block_frame]
            consumed = self._pending[: self.block_frame]
            # Keep the sub-block remainder for the next block.
            self._pending = self._pending[self.block_frame :].copy()
            inputs_used = self._pending_messages_for_block(samples.size)
            output = self._process_block(block)
            return output, inputs_used, int(consumed.size)
        return None

    def _pending_messages_for_block(self, last_message_samples: int) -> int:
        # Credit accounting only; a partial message can span two blocks, so
        # this is an estimate bounded to at least one input message.
        if last_message_samples <= 0:
            return 1
        whole = max(1, self.block_frame // last_message_samples)
        return whole

    def _process_block(self, block: np.ndarray) -> np.ndarray:
        torch = self.torch
        wave = torch.from_numpy(block).to(self.device)

        self.input_wav[: -self.block_frame] = self.input_wav[
            self.block_frame :
        ].clone()
        self.input_wav[-self.block_frame :] = wave

        context = (
            self.input_wav[-self.block_frame - 2 * self.zc :]
            .detach()
            .cpu()
            .numpy()
        )
        resampled = self.librosa.resample(
            context, orig_sr=self.sample_rate, target_sr=16000
        )[320:]
        expected = 320 * (self.block_frame // self.zc + 1)
        if resampled.size < expected:
            resampled = np.pad(resampled, (0, expected - resampled.size))
        self.input_wav_res[: -self.block_frame_16k] = self.input_wav_res[
            self.block_frame_16k :
        ].clone()
        self.input_wav_res[-expected:] = torch.from_numpy(
            resampled[-expected:].astype(np.float32, copy=False)
        ).to(self.device)

        rms = float(np.sqrt(np.mean(np.square(block), dtype=np.float64)))
        if rms < self.silence_threshold:
            self.sola_buffer.zero_()
            return np.zeros(self.block_frame, dtype=np.float32)

        infer_wav = self.module.custom_infer(
            self.model_set,
            self.reference_wav,
            self.reference_name,
            self.input_wav_res,
            self.block_frame_16k,
            self.skip_head,
            self.skip_tail,
            self.return_length,
            self.diffusion_steps,
            self.inference_cfg_rate,
            self.max_prompt_length,
            self.ce_difference,
        )
        if self.resampler2 is not None:
            infer_wav = self.resampler2(infer_wav)

        F = self.functional
        conv_input = infer_wav[
            None, None, : self.sola_buffer_frame + self.sola_search_frame
        ]
        cor_nom = F.conv1d(conv_input, self.sola_buffer[None, None, :])
        cor_den = torch.sqrt(
            F.conv1d(
                conv_input**2,
                torch.ones(
                    1, 1, self.sola_buffer_frame, device=self.device
                ),
            )
            + 1e-8
        )
        similarity = (cor_nom[0, 0] / cor_den[0, 0]).reshape(-1)
        sola_offset = (
            int(torch.argmax(similarity).item())
            if similarity.numel() > 1
            else int(similarity.item())
        )

        infer_wav = infer_wav[sola_offset:]
        infer_wav[: self.sola_buffer_frame] *= self.fade_in_window
        infer_wav[: self.sola_buffer_frame] += (
            self.sola_buffer * self.fade_out_window
        )
        self.sola_buffer[:] = infer_wav[
            self.block_frame : self.block_frame + self.sola_buffer_frame
        ]
        output = infer_wav[: self.block_frame]
        return output.detach().cpu().numpy().astype(np.float32, copy=False)


def build_converter(config: dict) -> RealtimeConverter:
    """Load Seed-VC and return a converter. Raises with a human reason."""
    backend = str(config.get("backend", "seed_vc")).strip().lower()
    if backend not in SUPPORTED_BACKENDS:
        raise RuntimeError(
            f"Unsupported voice backend \"{backend}\"; this worker hosts "
            "Seed-VC only."
        )

    repo_path = str(
        config.get("seedvcRepoPath")
        or os.environ.get("MOONLIGHT_SEEDVC_REPO", "")
    ).strip()
    if not repo_path:
        raise RuntimeError(
            "Set the Seed-VC checkout path in Settings -> Voice Studio "
            "(or MOONLIGHT_SEEDVC_REPO)."
        )
    if not os.path.isdir(repo_path):
        raise RuntimeError(f"Seed-VC checkout not found at \"{repo_path}\".")

    reference_path = str(config.get("referenceAudioPath") or "").strip()
    if not reference_path:
        raise RuntimeError(
            "Seed-VC needs a reference recording. Choose one in Voice Studio."
        )
    if not os.path.isfile(reference_path):
        raise RuntimeError(
            f"The Seed-VC reference recording is missing: \"{reference_path}\"."
        )

    module = _load_seedvc_module(repo_path)
    import torch

    device = _resolve_device(torch, str(config.get("device", "auto")))
    module.device = device

    try:
        os.environ["OMP_NUM_THREADS"] = os.environ.get("OMP_NUM_THREADS", "4")
        model_set = module.load_models(
            argparse.Namespace(
                fp16=_bool(config, "fp16", True),
                checkpoint_path=config.get("checkpointPath") or None,
                config_path=config.get("configPath") or None,
                gpu=0,
            )
        )
    except Exception as error:  # noqa: BLE001 - reported to the app
        raise RuntimeError(f"Seed-VC could not load its models: {error}") from error

    sample_rate = _int(config, "sampleRate", 48000)
    if sample_rate <= 0:
        sample_rate = 48000

    return RealtimeConverter(
        module=module,
        model_set=model_set,
        device=device,
        reference_path=reference_path,
        sample_rate=sample_rate,
        block_time=max(0.05, _float(config, "blockTimeMs", 500.0) / 1000.0),
        crossfade_time=max(0.01, _float(config, "crossfadeMs", 50.0) / 1000.0),
        extra_time_ce=_float(config, "extraTimeCeSeconds", 2.5),
        extra_time=_float(config, "extraTimeSeconds", 0.5),
        extra_time_right=_float(config, "extraTimeRightSeconds", 0.02),
        diffusion_steps=_int(config, "diffusionSteps", 10),
        inference_cfg_rate=_float(config, "inferenceCfgRate", 0.7),
        max_prompt_length=_float(config, "maxPromptLengthSeconds", 3.0),
        silence_threshold_db=_float(config, "silenceThresholdDb", -50.0),
    )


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
    converter: RealtimeConverter | None = None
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
                                "backend": "seed_vc",
                                "sampleRate": converter.sample_rate,
                                "modelSampleRate": converter.model_sample_rate,
                                "blockFrame": converter.block_frame,
                            }
                        )
                    )
                    _log(
                        "ready: "
                        f"{converter.sample_rate} Hz, "
                        f"{converter.block_frame} sample blocks, "
                        f"device={converter.device}"
                    )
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
                            or "Seed-VC is not initialized.",
                        }
                    )
                )
                continue
            try:
                samples = _decode_audio(frame)
                result = await asyncio.to_thread(converter.push, samples)
            except Exception as error:  # noqa: BLE001 - keep socket alive
                converter = None
                degrade_reason = f"Seed-VC conversion failed: {error}"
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

            if result is None:
                continue
            output, inputs_used, input_samples = result
            await websocket.send(
                frames.encode(
                    {
                        "type": "audio_result",
                        "seq": frame.get("seq"),
                        "sampleRate": converter.sample_rate,
                        "channels": 1,
                        "format": "f32le",
                        "inputSamples": int(input_samples),
                        "inputs": int(inputs_used),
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
        health.fatal("voice worker crashed")
        raise


if __name__ == "__main__":
    _run()
