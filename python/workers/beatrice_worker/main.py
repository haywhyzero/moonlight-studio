"""Beatrice 2 voice-conversion worker.

This is the Python side of the ``beatrice`` voice engine. It hosts the official
Beatrice 2 VST3 through `pedalboard` and feeds it live microphone audio over
the shared localhost WebSocket IPC.

Beatrice is **not** bundled: the user installs the official VST3 bundle and a
model pack (the ``beatrice_paraphernalia_*.toml`` file plus its ``*.bin``
siblings), then points Settings -> Voice Studio at them. The official VST is
the only runtime; this worker supplies the state wiring and the streaming
buffer, not the network graph.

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

The VST is stateful and processes fixed blocks. Incoming capture-sized frames
are buffered into whole blocks; a result is emitted whenever at least one full
block was consumed. ``inputSamples`` releases the app's input credit even when
the VST is still priming (its output may be silent for the first block).

Run standalone:
    python main.py --port 8806
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import re
import struct
import sys
import traceback
from dataclasses import dataclass

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "common"))

import numpy as np
import websockets

from protocol import auth, frames
from runtime import health

MAX_SOCKET_BYTES = 8 * 1024 * 1024
SUPPORTED_BACKENDS = {"beatrice"}

CAPTURE_RATE = 48000
DEFAULT_BLOCK_SIZE = 480  # 10 ms at 48 kHz
MAX_BUFFERED_SAMPLES = CAPTURE_RATE * 4  # four seconds of safety

# The official 2.0.0-rc.0 pack ships exactly these files next to the TOML.
REQUIRED_PACK_FILES = (
    "phone_extractor.bin",
    "pitch_estimator.bin",
    "speaker_embeddings.bin",
    "waveform_generator.bin",
    "embedding_setter.bin",
)

# JUCE's state encoding. See the comment on build_raw_state_with_model().
JUCE_BASE64_ALPHABET = ".ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+"
MODEL_PARAMETER_ID = 1
PITCH_SHIFT_LIMIT = 24.0
FORMANT_SHIFT_LIMIT = 2.0

# Measured on the official 2.0.0-rc.3 VST at 48 kHz (2026-11-17, four voices).
MEASURED_LATENCY_48K = 1728


class BeatriceLoadError(RuntimeError):
    """The VST or model pack cannot be loaded, or loaded silently."""


@dataclass(frozen=True)
class BeatriceVoice:
    index: int
    name: str
    average_pitch: float


def _log(message: str) -> None:
    print(f"[beatrice_worker] {message}", flush=True)


def _int(config: dict, key: str, fallback: int) -> int:
    try:
        return int(config.get(key, fallback))
    except (TypeError, ValueError):
        return fallback


def _float(config: dict, key: str, fallback: float) -> float:
    try:
        return float(config.get(key, fallback))
    except (TypeError, ValueError):
        return fallback


# --------------------------------------------------------------- pack discovery


def _find_vst3_binaries(root: str) -> list[str]:
    """Collect ``Contents/x86_64-win/*.vst3`` binaries up to 3 levels deep.

    The installed pack may point at the outer engines folder that wraps the
    ``*.vst3`` bundle, so a direct ``Contents`` check is not enough.
    """
    found: list[str] = []
    root_len = len(root)
    for dirpath, dirnames, filenames in os.walk(root):
        if dirpath[root_len:].count(os.sep) >= 3:
            dirnames[:] = []
            continue
        contents = os.path.join(dirpath, "Contents", "x86_64-win")
        if os.path.isdir(contents):
            found.extend(
                os.path.join(contents, name)
                for name in os.listdir(contents)
                if name.lower().endswith(".vst3")
            )
    return sorted(found)


def resolve_vst_binary(vst_path: str) -> str:
    """Return the loadable VST binary inside a bundle, or the given file.

    ``pedalboard`` cannot scan a ``*.vst3`` *folder* on Windows; the DLL body
    lives at ``Contents/x86_64-win/*.vst3`` and must be passed directly.
    Accepts the raw binary, the ``*.vst3`` bundle folder, or the outer
    install folder that contains the bundle.
    """
    path = os.path.abspath(os.path.normpath(vst_path))
    if not os.path.exists(path):
        raise BeatriceLoadError(f"Beatrice VST3 was not found: {path}")
    if os.path.isdir(path):
        candidates = _find_vst3_binaries(path)
        if not candidates:
            raise BeatriceLoadError(
                f"No loadable Contents/x86_64-win/*.vst3 binary was found "
                f"under: {path}"
            )
        return candidates[0]
    if not os.path.isfile(path):
        raise BeatriceLoadError(f"Beatrice VST3 is not a file: {path}")
    return path


def resolve_model_path(model_path: str) -> str:
    path = os.path.abspath(os.path.normpath(model_path))
    if os.path.isdir(path):
        # Accept the pack folder as well as the TOML inside it.
        candidates = sorted(
            os.path.join(path, name)
            for name in os.listdir(path)
            if name.lower().endswith(".toml")
        )
        if candidates:
            return candidates[0]
        raise BeatriceLoadError(
            f'The model pack folder has no TOML file: "{path}".'
        )
    if not os.path.isfile(path):
        raise BeatriceLoadError(
            f"Beatrice model TOML was not found: {path}. Point at the "
            "beatrice_paraphernalia_*.toml file inside the model pack."
        )
    return path


def missing_pack_files(model_path: str) -> list[str]:
    """Return the official pack files that are absent next to the TOML."""
    folder = os.path.dirname(os.path.abspath(model_path))
    return [
        name
        for name in REQUIRED_PACK_FILES
        if not os.path.isfile(os.path.join(folder, name))
    ]


def _parse_voice_sections(text: str) -> dict[str, dict]:
    """Minimal TOML fallback for Python < 3.11 without ``tomli``.

    Only ``[voice.N]`` with ``name`` and ``average_pitch`` is needed to build
    the UI list and the default pitch. The official VST reads the full TOML
    itself, so this never has to understand the rest of the document.
    """
    sections: dict[str, dict] = {}
    current: str | None = None
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        header = re.match(r"^\[voice\.(\d+)\]\s*(?:#.*)?$", line)
        if header:
            current = header.group(1)
            sections[current] = {}
            continue
        if line.startswith("["):
            current = None
            continue
        if current is None:
            continue
        assignment = re.match(r"^([A-Za-z0-9_]+)\s*=\s*(.+?)\s*(?:#.*)?$", line)
        if assignment is None:
            continue
        key, raw = assignment.group(1), assignment.group(2).strip()
        if key == "name" and len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in "\"'":
            quote = raw[0]
            value = raw[1:-1]
            if quote == '"':
                value = value.replace('\\"', '"')
            sections[current][key] = value
        elif key == "average_pitch":
            try:
                sections[current][key] = float(raw)
            except ValueError:
                continue
    return sections


def _parse_toml(module, raw: bytes, model_path: str) -> dict:
    try:
        return module.loads(raw.decode("utf-8"))
    except Exception as error:  # noqa: BLE001 - TOMLDecodeError subclasses vary
        raise BeatriceLoadError(
            f'Could not parse the Beatrice model TOML "{model_path}": {error}'
        ) from error


def read_model_voices(model_path: str) -> list[BeatriceVoice]:
    """Read ``[voice.N]`` entries from the model pack TOML."""
    try:
        with open(model_path, "rb") as handle:
            raw = handle.read()
    except OSError as error:
        raise BeatriceLoadError(
            f"Could not read the Beatrice model TOML: {error}"
        ) from error

    try:
        import tomllib  # type: ignore[import-not-found]
    except ImportError:
        try:
            import tomli as tomllib  # type: ignore[no-redef]
        except ImportError:
            document = {"voice": _parse_voice_sections(raw.decode("utf-8"))}
        else:
            document = _parse_toml(tomllib, raw, model_path)
    else:
        document = _parse_toml(tomllib, raw, model_path)

    voices: list[BeatriceVoice] = []
    for key, section in document.get("voice", {}).items():
        if not str(key).isdigit() or not isinstance(section, dict):
            continue
        if "average_pitch" not in section:
            continue
        voices.append(
            BeatriceVoice(
                int(key),
                str(section.get("name", f"ID {key}")),
                float(section["average_pitch"]),
            )
        )
    voices.sort(key=lambda voice: voice.index)
    if not voices:
        raise BeatriceLoadError(
            f'The model pack has no [voice.N] sections: "{model_path}".'
        )
    return voices


# --------------------------------------------------------------- VST state wiring


def juce_base64_decode(text: str) -> bytes:
    size_text, separator, payload = text.strip().partition(".")
    if separator != "." or not size_text.isdigit():
        raise ValueError("Not a JUCE base64 string.")
    size = int(size_text)
    value = 0
    for index, character in enumerate(payload):
        value |= JUCE_BASE64_ALPHABET.index(character) << (6 * index)
    return value.to_bytes(size + 1, "little")[:size]


def juce_base64_encode(data: bytes) -> str:
    value = int.from_bytes(data, "little")
    char_count = (len(data) * 8 + 5) // 6
    return f"{len(data)}." + "".join(
        JUCE_BASE64_ALPHABET[(value >> (6 * index)) & 63]
        for index in range(char_count)
    )


def parse_beatrice_state(component: bytes) -> list[tuple[int, int, object]]:
    """Turn a Beatrice state component into ``(ID, type, value)`` entries."""
    (declared_size,) = struct.unpack_from("<i", component, 0)
    if declared_size != len(component) - 4:
        raise ValueError(
            f"State size mismatch (declared {declared_size}, actual "
            f"{len(component) - 4})."
        )
    entries: list[tuple[int, int, object]] = []
    offset = 4
    while offset < len(component):
        parameter_id, value_type = struct.unpack_from("<hi", component, offset)
        offset += 6
        if value_type == 0:
            (value,) = struct.unpack_from("<i", component, offset)
            offset += 4
        elif value_type == 1:
            (value,) = struct.unpack_from("<d", component, offset)
            offset += 8
        elif value_type == 2:
            (length,) = struct.unpack_from("<i", component, offset)
            offset += 4
            value = component[offset : offset + length].decode("utf-8")
            offset += length
        else:
            raise ValueError(
                f"Unknown state value type {value_type} at offset {offset - 6}."
            )
        entries.append((parameter_id, value_type, value))
    return entries


def serialize_beatrice_state(entries: list[tuple[int, int, object]]) -> bytes:
    body = bytearray()
    for parameter_id, value_type, value in entries:
        body += struct.pack("<hi", parameter_id, value_type)
        if value_type == 0:
            body += struct.pack("<i", int(value))
        elif value_type == 1:
            body += struct.pack("<d", float(value))
        elif value_type == 2:
            encoded = str(value).encode("utf-8")
            body += struct.pack("<i", len(encoded)) + encoded
        else:
            raise ValueError(f"Unknown state value type {value_type}.")
    return struct.pack("<i", len(body)) + bytes(body)


def _extract_component(raw_state: bytes) -> tuple[bytes, str, re.Match[str]]:
    magic, length = struct.unpack_from("<4sI", raw_state, 0)
    if magic != b"VC2!":
        raise ValueError(f"Not a JUCE state (starts with {magic!r}).")
    xml_text = raw_state[8 : 8 + length].decode("utf-8")
    match = re.search(r"<IComponent>(.*?)</IComponent>", xml_text, re.S)
    if match is None:
        raise ValueError("The VST state has no <IComponent> entry.")
    return juce_base64_decode(match.group(1)), xml_text, match


def read_model_path_from_raw_state(raw_state: bytes) -> str:
    component = _extract_component(raw_state)[0]
    for parameter_id, value_type, value in parse_beatrice_state(component):
        if parameter_id == MODEL_PARAMETER_ID and value_type == 2:
            return str(value)
    return ""


def build_raw_state_with_model(raw_state: bytes, model_toml: str) -> bytes:
    """Return ``raw_state`` with Beatrice's Model (ID 1) string replaced.

    The official VST has no "model" parameter; the absolute TOML path lives in
    IComponent state ID 1. pedalboard exposes raw_state as JUCE's wrapper:
    ``b"VC2!" + uint32 XML length + XML + NUL``, where ``<IComponent>`` is
    ``"<byteCount>.<6-bit chars, least significant first>"``.
    """
    component, xml_text, match = _extract_component(raw_state)
    entries = parse_beatrice_state(component)
    replaced = False
    for position, (parameter_id, value_type, _value) in enumerate(entries):
        if parameter_id == MODEL_PARAMETER_ID and value_type == 2:
            entries[position] = (parameter_id, value_type, model_toml)
            replaced = True
    if not replaced:
        raise ValueError(
            "The VST state has no Model (ID 1, string) entry. This is not a "
            "compatible Beatrice VST build."
        )
    encoded = juce_base64_encode(serialize_beatrice_state(entries))
    new_xml = xml_text[: match.start(1)] + encoded + xml_text[match.end(1) :]
    xml_bytes = new_xml.encode("utf-8")
    return raw_state[:4] + struct.pack("<I", len(xml_bytes)) + xml_bytes + b"\x00"


def compute_pitch_shift(
    target_average_pitch: float,
    formant_shift: float,
    average_source_pitch: float,
    pitch_offset: float = 0.0,
) -> float:
    """The official GUI's formula, rounded to the VST's 1/8-semitone step."""
    raw = target_average_pitch + formant_shift - average_source_pitch + pitch_offset
    clamped = float(np.clip(raw, -PITCH_SHIFT_LIMIT, PITCH_SHIFT_LIMIT))
    return round(clamped * 8.0) / 8.0


# --------------------------------------------------------------- VST host


class BeatriceProcessor:
    """Hosts one model pack and processes fixed-size 48 kHz blocks."""

    def __init__(
        self,
        vst_path: str,
        model_toml: str,
        sample_rate: int = CAPTURE_RATE,
        block_size: int = DEFAULT_BLOCK_SIZE,
        voice_index: int = 0,
        average_source_pitch: float = 52.0,
        formant_shift: float = 0.0,
        pitch_offset: float = 0.0,
        output_gain_db: float = 0.0,
        verify: bool = True,
    ) -> None:
        try:
            import pedalboard
        except ImportError as error:
            raise BeatriceLoadError(
                "The Beatrice worker needs the Python `pedalboard` package. "
                "Install it into the selected interpreter with "
                "`python -m pip install pedalboard`."
            ) from error

        self.sample_rate = int(sample_rate)
        self.block_size = int(block_size)
        if self.sample_rate <= 0 or self.block_size <= 0:
            raise BeatriceLoadError("Sample rate and block size must be positive.")

        self.model_toml = os.path.abspath(model_toml)
        self.voices = read_model_voices(self.model_toml)
        binary = resolve_vst_binary(vst_path)
        try:
            self._plugin = pedalboard.load_plugin(binary)
        except Exception as error:  # noqa: BLE001 - reported to the app
            raise BeatriceLoadError(
                f"pedalboard could not load the Beatrice VST3 at \"{binary}\": "
                f"{error}"
            ) from error

        try:
            state = build_raw_state_with_model(
                self._plugin.raw_state, self.model_toml
            )
            self._plugin.raw_state = state
        except Exception as error:  # noqa: BLE001 - version mismatch
            raise BeatriceLoadError(
                "Could not set the Beatrice model in the VST state. Make sure "
                "the VST and model pack are the same official version. "
                f"({error})"
            ) from error
        if read_model_path_from_raw_state(self._plugin.raw_state) != self.model_toml:
            raise BeatriceLoadError(
                "The VST did not retain the model path in its state."
            )

        try:
            self._plugin.latency_reporting = "Off — Responsive"
        except Exception:  # noqa: BLE001 - older builds may not expose it
            pass

        self.voice_index = 0
        self.average_source_pitch = 52.0
        self.formant_shift = 0.0
        self.pitch_offset = 0.0
        self.output_gain_db = 0.0
        self.pitch_shift = 0.0
        self.set_output_gain(output_gain_db)
        self.set_voice(
            voice_index,
            average_source_pitch,
            formant_shift,
            pitch_offset,
        )
        if verify:
            self.verify_output()

    @property
    def latency_samples(self) -> int:
        return int(round(MEASURED_LATENCY_48K * self.sample_rate / 48000))

    def set_voice(
        self,
        voice_index: int,
        average_source_pitch: float | None = None,
        formant_shift: float | None = None,
        pitch_offset: float | None = None,
    ) -> None:
        valid = [voice.index for voice in self.voices]
        if voice_index not in valid:
            raise ValueError(
                f"Voice id must be one of {valid}; received {voice_index}."
            )
        if average_source_pitch is not None:
            self.average_source_pitch = float(
                np.clip(average_source_pitch, 0.0, 128.0)
            )
        if formant_shift is not None:
            self.formant_shift = round(
                float(np.clip(formant_shift, -FORMANT_SHIFT_LIMIT, FORMANT_SHIFT_LIMIT))
                * 2
            ) / 2
        if pitch_offset is not None:
            self.pitch_offset = float(np.clip(pitch_offset, -12.0, 12.0))

        target = next(voice for voice in self.voices if voice.index == voice_index)
        self.voice_index = voice_index
        self.pitch_shift = compute_pitch_shift(
            target.average_pitch,
            self.formant_shift,
            self.average_source_pitch,
            self.pitch_offset,
        )
        plugin = self._plugin
        try:
            plugin.voice = f"ID {voice_index}"
            plugin.lock = "Average Source Pitch"
            plugin.average_source_pitch = self.average_source_pitch
            plugin.formant_shift_st = self.formant_shift
            plugin.pitch_shift_st = self.pitch_shift
        except Exception as error:  # noqa: BLE001 - version mismatch
            raise BeatriceLoadError(
                "The VST does not expose the expected Beatrice parameters "
                f"(voice, average_source_pitch, formant_shift_st, "
                f"pitch_shift_st): {error}"
            ) from error

    def set_output_gain(self, output_gain_db: float) -> None:
        self.output_gain_db = float(np.clip(output_gain_db, -60.0, 20.0))
        try:
            self._plugin.output_gain_db = self.output_gain_db
        except Exception as error:  # noqa: BLE001 - version mismatch
            raise BeatriceLoadError(
                f"The VST has no output_gain_db parameter: {error}"
            ) from error

    def describe(self) -> dict:
        return {
            "model": self.model_toml,
            "voices": [
                {
                    "index": voice.index,
                    "name": voice.name,
                    "averagePitch": voice.average_pitch,
                }
                for voice in self.voices
            ],
            "voiceIndex": self.voice_index,
            "averageSourcePitch": self.average_source_pitch,
            "formantShift": self.formant_shift,
            "pitchOffset": self.pitch_offset,
            "pitchShift": self.pitch_shift,
            "outputGainDb": self.output_gain_db,
        }

    def reset(self) -> None:
        self._plugin.reset()

    def process(self, block: np.ndarray) -> np.ndarray:
        if len(block) != self.block_size:
            raise ValueError(
                f"Block length must be {self.block_size}; received {len(block)}."
            )
        processed = self._plugin.process(
            np.ascontiguousarray(block, dtype=np.float32).reshape(1, -1),
            self.sample_rate,
            buffer_size=self.block_size,
            reset=False,
        )
        output = processed[0] if processed.ndim == 2 else processed
        output = np.asarray(output, dtype=np.float32).reshape(-1)
        if len(output) != self.block_size:
            fixed = np.zeros(self.block_size, dtype=np.float32)
            fixed[: min(len(output), self.block_size)] = output[: self.block_size]
            return fixed
        return output

    def verify_output(self) -> None:
        """Pass one second of a synthetic vowel and reject silence.

        A wrong/missing model path makes the official VST emit silence. Catching
        that here means the app can fall back to passthrough instead of
        streaming silence for a whole session.
        """
        probe = _harmonic_vowel(1.0, 150.0, self.sample_rate)
        peak = 0.0
        for start in range(0, len(probe) - self.block_size + 1, self.block_size):
            peak = max(
                peak,
                float(np.max(np.abs(self.process(probe[start : start + self.block_size])))),
            )
        self.reset()
        if peak < 1e-3:
            raise BeatriceLoadError(
                "The VST loaded but produced silence (peak "
                f"{peak:.2e}). Check that the model pack belongs to this VST "
                "version and that its .bin files are next to the TOML."
            )


def _harmonic_vowel(duration: float, fundamental: float, sample_rate: int) -> np.ndarray:
    t = np.arange(int(round(duration * sample_rate)), dtype=np.float64) / sample_rate
    wave = np.zeros_like(t)
    for harmonic in range(1, 9):
        wave += np.sin(2.0 * np.pi * fundamental * harmonic * t) / harmonic
    peak = float(np.max(np.abs(wave))) if wave.size else 0.0
    if peak > 0:
        wave *= 0.2 / peak
    return wave.astype(np.float32)


# --------------------------------------------------------------- streaming


class StreamingConverter:
    """Buffer arbitrary capture frames into whole VST blocks.

    The VST is 1:1 at its sample rate, so one consumed block produces exactly
    one output block. ``inputSamples`` is the number of capture samples the
    caller may send as new credit.
    """

    def __init__(self, processor: BeatriceProcessor):
        self.processor = processor
        self.sample_rate = processor.sample_rate
        self.block_size = processor.block_size
        self.latency_samples = processor.latency_samples
        self._pending = np.zeros(0, dtype=np.float32)

    def push(self, samples: np.ndarray) -> tuple[np.ndarray, int]:
        samples = np.asarray(samples, dtype=np.float32).reshape(-1)
        if samples.size:
            self._pending = np.concatenate([self._pending, samples])
            if self._pending.size > MAX_BUFFERED_SAMPLES:
                # Drop the oldest audio rather than grow without bound. Live
                # continuity matters more than an old tail after a stall.
                self._pending = self._pending[-MAX_BUFFERED_SAMPLES:]

        if self._pending.size < self.block_size:
            return np.zeros(0, dtype=np.float32), 0

        parts: list[np.ndarray] = []
        consumed = 0
        while self._pending.size >= self.block_size:
            block = self._pending[: self.block_size]
            self._pending = self._pending[self.block_size :].copy()
            parts.append(self.processor.process(block))
            consumed += self.block_size

        if not parts:
            return np.zeros(0, dtype=np.float32), 0
        return np.concatenate(parts).astype(np.float32, copy=False), consumed

    def describe(self) -> dict:
        info = self.processor.describe()
        info.update(
            {
                "sampleRate": self.sample_rate,
                "blockSamples": self.block_size,
                "latencySamples": self.latency_samples,
            }
        )
        return info


def build_processor(config: dict) -> BeatriceProcessor:
    backend = str(config.get("backend", "beatrice")).strip().lower()
    if backend not in SUPPORTED_BACKENDS:
        raise BeatriceLoadError(
            f'Unsupported voice backend "{backend}"; this worker hosts '
            "Beatrice only."
        )

    vst_path = str(
        config.get("vstPath")
        or os.environ.get("MOONLIGHT_BEATRICE_VST", "")
    ).strip()
    if not vst_path:
        raise BeatriceLoadError(
            "Set the Beatrice VST3 bundle in Settings -> Voice Studio "
            "(or MOONLIGHT_BEATRICE_VST)."
        )
    model_path = str(
        config.get("modelPath")
        or config.get("modelTomlPath")
        or os.environ.get("MOONLIGHT_BEATRICE_MODEL", "")
    ).strip()
    if not model_path:
        raise BeatriceLoadError(
            "Set the Beatrice model pack TOML in Settings -> Voice Studio "
            "(or MOONLIGHT_BEATRICE_MODEL)."
        )

    resolved_model = resolve_model_path(model_path)
    missing = missing_pack_files(resolved_model)
    if missing:
        raise BeatriceLoadError(
            "The Beatrice model pack is incomplete; these files must sit next "
            f'to "{os.path.basename(resolved_model)}": ' + ", ".join(missing)
        )

    sample_rate = _int(config, "sampleRate", CAPTURE_RATE)
    block_size = _int(config, "blockSize", DEFAULT_BLOCK_SIZE)
    if sample_rate <= 0:
        sample_rate = CAPTURE_RATE
    if block_size <= 0:
        block_size = DEFAULT_BLOCK_SIZE

    verify = config.get("verifyOutput", True)
    if isinstance(verify, str):
        verify = verify.strip().lower() not in {"0", "false", "no", "off"}
    else:
        verify = bool(verify)

    try:
        return BeatriceProcessor(
            vst_path=vst_path,
            model_toml=resolved_model,
            sample_rate=sample_rate,
            block_size=block_size,
            voice_index=_int(config, "voiceIndex", 0),
            average_source_pitch=_float(config, "averageSourcePitch", 52.0),
            formant_shift=_float(config, "formantShift", 0.0),
            pitch_offset=_float(config, "pitchOffset", 0.0),
            output_gain_db=_float(config, "outputGainDb", 0.0),
            verify=verify,
        )
    except BeatriceLoadError:
        raise
    except Exception as error:  # noqa: BLE001 - reported to the app
        raise BeatriceLoadError(f"Could not start Beatrice: {error}") from error


def build_converter(config: dict) -> StreamingConverter:
    processor = build_processor(config)
    converter = StreamingConverter(processor)
    _log(
        f"loaded model={os.path.basename(processor.model_toml)} "
        f"voice=ID {processor.voice_index} capture={converter.sample_rate}Hz "
        f"block={converter.block_size} latency={converter.latency_samples}"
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
                    ready = {
                        "type": "ready",
                        "backend": "beatrice",
                        "sampleRate": converter.sample_rate,
                        "channels": 1,
                        "blockSamples": converter.block_size,
                        "latencySamples": converter.latency_samples,
                    }
                    ready.update(converter.describe())
                    await websocket.send(json.dumps(ready))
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
                            or "Beatrice is not initialized.",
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
                degrade_reason = f"Beatrice conversion failed: {error}"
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
                        "sampleRate": converter.sample_rate,
                        "channels": 1,
                        "format": "f32le",
                        "inputSamples": int(input_samples),
                    },
                    output.tobytes(),
                )
            )
            continue

        if message_type == "parameters":
            if converter is None:
                await websocket.send(
                    json.dumps(
                        {
                            "type": "error",
                            "message": degrade_reason
                            or "Beatrice is not initialized.",
                        }
                    )
                )
                continue
            try:
                values = frame.get("values")
                values = values if isinstance(values, dict) else {}

                def _opt(key: str) -> float | None:
                    value = values.get(key)
                    if value is None:
                        return None
                    return float(value)

                await asyncio.to_thread(
                    converter.processor.set_voice,
                    int(values.get("voiceIndex", converter.processor.voice_index)),
                    _opt("averageSourcePitch"),
                    _opt("formantShift"),
                    _opt("pitchOffset"),
                )
            except Exception as error:  # noqa: BLE001 - keep socket alive
                await websocket.send(
                    json.dumps(
                        {
                            "type": "error",
                            "message": f"Parameter update failed: {error}",
                        }
                    )
                )
                continue
            ack = {"type": "parameters_ack"}
            ack.update(converter.processor.describe())
            await websocket.send(json.dumps(ack))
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
        # READY means "the socket accepts connections". The VST/model load
        # happens on init so a slow scan does not look like a hung process.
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
        health.fatal("beatrice worker crashed")
        raise


if __name__ == "__main__":
    _run()
