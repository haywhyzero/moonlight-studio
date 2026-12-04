"""Benchmark the real Beatrice 2 worker over its WebSocket protocol.

This runs the actual worker (`python/workers/beatrice_worker/main.py`) against a
real official VST3 bundle and model pack. Nothing is mocked: a missing VST,
pack, or `pedalboard` install fails loudly.

It reports:

* cold load (`init` -> `ready`), including the VST scan and verification probe,
* the latency the plugin reports,
* time to the first converted audio after feeding starts,
* how much source audio was processed, and
* dropped input blocks under the same one-second credit rule the Dart engine
  uses.

Usage (the worker interpreter must have `pedalboard` installed):

    .venv\\Scripts\\python.exe scripts/bench/bench_beatrice.py ^
        --vst C:\\VST3\\Beatrice.vst3 ^
        --model C:\\VST3\\models\\beatrice_paraphernalia_jvs\\beatrice_paraphernalia_jvs.toml ^
        --voice 0 --input C:\\media\\speech.wav ^
        --seconds 15 ^
        --json docs/perf/2026-11-27-beatrice-voice0.json

Pass `--speed 0` to feed as fast as the worker accepts audio (throughput mode)
instead of pacing at real time.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import platform
import socket
import sys
import time
import wave
from pathlib import Path

import numpy as np

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPOSITORY_ROOT / "python" / "common"))

from protocol import frames  # noqa: E402

WORKER_PATH = REPOSITORY_ROOT / "python" / "workers" / "beatrice_worker" / "main.py"
CAPTURE_RATE = 48000
CREDIT_SAMPLES = CAPTURE_RATE  # one second, same as BeatriceVoiceEngine
MAX_SOCKET_BYTES = 8 * 1024 * 1024


def read_audio(path: Path) -> tuple[np.ndarray, int]:
    """Return mono float32 samples and their sample rate."""
    try:
        import soundfile as sf

        data, rate = sf.read(str(path), dtype="float32", always_2d=True)
        return data.mean(axis=1).astype(np.float32), int(rate)
    except ImportError:
        pass

    if path.suffix.lower() != ".wav":
        raise SystemExit(
            "soundfile is not installed and the input is not a .wav file; "
            "install soundfile or pass a PCM16 wav."
        )
    with wave.open(str(path), "rb") as handle:
        if handle.getsampwidth() != 2:
            raise SystemExit("Only 16-bit PCM wav is readable without soundfile.")
        rate = handle.getframerate()
        channels = handle.getnchannels()
        raw = handle.readframes(handle.getnframes())
    samples = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    if channels > 1:
        samples = samples.reshape(-1, channels).mean(axis=1)
    return samples.astype(np.float32), int(rate)


def resample(samples: np.ndarray, source: int, target: int) -> np.ndarray:
    if source == target:
        return samples
    import soxr

    return soxr.resample(samples, source, target).astype(np.float32)


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


async def wait_for_ready(
    proc: asyncio.subprocess.Process, timeout: float
) -> float:
    """Wait for the worker's READY line; return the seconds it took."""
    started = time.perf_counter()
    deadline = started + timeout
    while True:
        remaining = deadline - time.perf_counter()
        if remaining <= 0:
            raise TimeoutError(
                f"The worker did not print READY within {timeout:.0f}s."
            )
        line = await asyncio.wait_for(proc.stdout.readline(), timeout=remaining)
        if not line:
            raise RuntimeError(
                "The worker exited before READY. Check that the selected "
                "interpreter can import the worker's dependencies."
            )
        if line.decode(errors="replace").strip() == "READY":
            return time.perf_counter() - started


async def run(args: argparse.Namespace) -> dict:
    audio, rate = read_audio(Path(args.input))
    audio = resample(audio, rate, CAPTURE_RATE)
    wanted = int(args.seconds * CAPTURE_RATE)
    audio = audio[:wanted]

    block = int(CAPTURE_RATE * args.block_ms / 1000)
    if block <= 0:
        raise SystemExit("--block-ms must be positive.")
    audio = audio[: len(audio) // block * block]

    port = args.port or free_port()
    proc = await asyncio.create_subprocess_exec(
        args.python,
        str(WORKER_PATH),
        "--port",
        str(port),
        cwd=str(REPOSITORY_ROOT),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )

    result: dict = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S"),
        "platform": platform.platform(),
        "machine": platform.machine(),
        "processor": platform.processor(),
        "python": sys.version.split()[0],
        "worker_python": args.python,
        "vst": str(Path(args.vst).resolve()),
        "model": str(Path(args.model).resolve()),
        "voice": args.voice,
        "sourcePitch": args.source_pitch,
        "formantShift": args.formant,
        "pitchOffset": args.pitch_offset,
        "outputGainDb": args.gain,
        "captureRate": CAPTURE_RATE,
        "blockMs": args.block_ms,
        "sourceSeconds": round(len(audio) / CAPTURE_RATE, 3),
        "speed": args.speed,
    }

    try:
        result["workerStartupSeconds"] = round(await wait_for_ready(proc, 120), 3)
        import websockets

        async with websockets.connect(
            f"ws://127.0.0.1:{port}", max_size=MAX_SOCKET_BYTES
        ) as websocket:
            load_started = time.perf_counter()
            await websocket.send(
                json.dumps(
                    {
                        "type": "init",
                        "config": {
                            "backend": "beatrice",
                            "vstPath": args.vst,
                            "modelPath": args.model,
                            "sampleRate": CAPTURE_RATE,
                            "blockSize": block,
                            "voiceIndex": args.voice,
                            "averageSourcePitch": args.source_pitch,
                            "formantShift": args.formant,
                            "pitchOffset": args.pitch_offset,
                            "outputGainDb": args.gain,
                            "verifyOutput": True,
                        },
                    }
                )
            )
            while True:
                message = frames.receive(await websocket.recv())
                kind = message.get("type")
                if kind == "ready":
                    result["latencySamples"] = message.get("latencySamples")
                    result["pitchShift"] = message.get("pitchShift")
                    result["voices"] = message.get("voices")
                    break
                if kind in ("degraded", "error"):
                    raise RuntimeError(message.get("message", "init failed"))
            result["loadSeconds"] = round(time.perf_counter() - load_started, 3)

            state = {
                "credit": 0,
                "firstAudioSeconds": None,
                "outputSamples": 0,
                "degraded": None,
                "closed": False,
            }
            feed_started = time.perf_counter()

            async def reader() -> None:
                try:
                    async for raw in websocket:
                        message = frames.receive(raw)
                        kind = message.get("type")
                        if kind == "audio_result":
                            state["credit"] += int(
                                message.get("inputSamples") or 0
                            )
                            payload = frames.payload_bytes(message)
                            if payload:
                                state["outputSamples"] += len(payload) // 4
                                if state["firstAudioSeconds"] is None:
                                    state["firstAudioSeconds"] = (
                                        time.perf_counter() - feed_started
                                    )
                        elif kind in ("degraded", "error"):
                            state["degraded"] = message.get("message")
                finally:
                    state["closed"] = True

            reader_task = asyncio.create_task(reader())

            sent = 0
            dropped = 0
            block_seconds = block / CAPTURE_RATE
            next_send = time.perf_counter()
            while sent < len(audio):
                if state["degraded"]:
                    raise RuntimeError(state["degraded"])

                chunk = audio[sent : sent + block]
                outstanding = sent - state["credit"]
                if outstanding < CREDIT_SAMPLES:
                    await websocket.send(
                        frames.encode(
                            {
                                "type": "audio",
                                "seq": sent // block,
                                "sampleRate": CAPTURE_RATE,
                                "channels": 1,
                                "format": "f32le",
                            },
                            np.ascontiguousarray(chunk, dtype="<f4").tobytes(),
                        )
                    )
                else:
                    dropped += chunk.size
                sent += chunk.size

                if args.speed > 0:
                    next_send += block_seconds / args.speed
                    delay = next_send - time.perf_counter()
                    if delay > 0:
                        await asyncio.sleep(delay)
                else:
                    await asyncio.sleep(0)

            # Let the worker drain its queue before stopping the clock.
            drain_deadline = time.perf_counter() + max(10.0, args.seconds)
            while (
                state["credit"] < sent - dropped
                and not state["degraded"]
                and time.perf_counter() < drain_deadline
            ):
                await asyncio.sleep(0.02)
            wall = time.perf_counter() - feed_started

            await websocket.send(json.dumps({"type": "shutdown"}))
            reader_task.cancel()

            fed = sent - dropped
            result.update(
                {
                    "dropped": {
                        "samples": dropped,
                        "percent": round(100 * dropped / max(1, sent), 2),
                    },
                    "fedSeconds": round(fed / CAPTURE_RATE, 3),
                    "wallSeconds": round(wall, 3),
                    # Real-time factor for the audio the worker actually saw.
                    "rtf": round(wall / max(1e-9, fed / CAPTURE_RATE), 3),
                    "outputSeconds": round(
                        state["outputSamples"] / CAPTURE_RATE, 3
                    ),
                    "firstAudioSeconds": (
                        None
                        if state["firstAudioSeconds"] is None
                        else round(state["firstAudioSeconds"], 3)
                    ),
                    "degraded": state["degraded"],
                }
            )
    finally:
        proc.terminate()
        try:
            await asyncio.wait_for(proc.wait(), timeout=10)
        except asyncio.TimeoutError:
            proc.kill()

    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--vst", required=True, help="Official Beatrice VST3 bundle or binary"
    )
    parser.add_argument(
        "--model", required=True, help="beatrice_paraphernalia_*.toml"
    )
    parser.add_argument("--input", required=True, help="Speech wav to feed")
    parser.add_argument("--voice", type=int, default=0)
    parser.add_argument("--source-pitch", type=float, default=52.0)
    parser.add_argument("--formant", type=float, default=0.0)
    parser.add_argument("--pitch-offset", type=float, default=0.0)
    parser.add_argument("--gain", type=float, default=0.0)
    parser.add_argument(
        "--python",
        default=sys.executable,
        help="Interpreter with pedalboard installed",
    )
    parser.add_argument("--seconds", type=float, default=15.0)
    parser.add_argument("--block-ms", type=int, default=10)
    parser.add_argument(
        "--speed",
        type=float,
        default=1.0,
        help="Feed rate multiplier; 0 sends as fast as credit allows",
    )
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--json", help="Write the result record here")
    args = parser.parse_args()

    result = asyncio.run(run(args))
    text = json.dumps(result, indent=2)
    print(text)
    if args.json:
        path = Path(args.json)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text + "\n", encoding="utf-8")
        print(f"\nWrote {path}")


if __name__ == "__main__":
    main()
