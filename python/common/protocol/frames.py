"""Binary frame transport for Flutter <-> Python worker IPC (protocol v2).

Wire format for one WebSocket binary message::

    [u32 header length, little-endian][UTF-8 JSON header][payload bytes]

The header is a normal protocol message (``type``, ``seq``, ``width``,
``height``, ``format`` ...) with the image bytes moved out of JSON. A text
WebSocket message is still a complete JSON object (protocol v1), so a worker
built with this module accepts both versions on the same port.

``payload`` is required to be a raw pixel buffer in protocol v2:
``bgra8888`` for camera frames (Dart -> worker) and for worker results, so no
PNG encode/decode or base64 expansion happens on the hot path. See
``docs/worker-protocol.md`` for the full contract and size limits.
"""

from __future__ import annotations

import base64
import json
import struct

_HEADER_LENGTH = struct.Struct("<I")
MAX_HEADER_BYTES = 64 * 1024
MAX_PAYLOAD_BYTES = 64 * 1024 * 1024

FRAME_FORMAT_BGRA = "bgra8888"


class FrameMessage:
    """A decoded protocol message plus its optional binary payload."""

    __slots__ = ("header", "payload", "binary")

    def __init__(self, header: dict, payload: bytes, binary: bool):
        self.header = header
        self.payload = payload
        self.binary = binary

    def get(self, key, default=None):
        return self.header.get(key, default)

    def __getitem__(self, key):
        return self.header[key]


def encode(header: dict, payload: bytes = b"") -> bytes:
    """Build a v2 binary WebSocket message."""
    header_bytes = json.dumps(header, separators=(",", ":")).encode("utf-8")
    if len(header_bytes) > MAX_HEADER_BYTES:
        raise ValueError(
            f"Header is {len(header_bytes)} bytes; limit is {MAX_HEADER_BYTES}."
        )
    if len(payload) > MAX_PAYLOAD_BYTES:
        raise ValueError(
            f"Payload is {len(payload)} bytes; limit is {MAX_PAYLOAD_BYTES}."
        )
    return _HEADER_LENGTH.pack(len(header_bytes)) + header_bytes + payload


def decode(raw: bytes) -> FrameMessage:
    """Decode a v2 binary WebSocket message."""
    if len(raw) < 4:
        raise ValueError("Binary message is shorter than the 4-byte header length.")
    (header_length,) = _HEADER_LENGTH.unpack_from(raw, 0)
    if header_length == 0:
        raise ValueError("Binary message has an empty header.")
    if header_length > MAX_HEADER_BYTES:
        raise ValueError(
            f"Header length {header_length} exceeds the {MAX_HEADER_BYTES}-byte limit."
        )
    header_end = 4 + header_length
    if header_end > len(raw):
        raise ValueError("Binary message is shorter than its declared header.")
    payload = raw[header_end:]
    if len(payload) > MAX_PAYLOAD_BYTES:
        raise ValueError(
            f"Payload length {len(payload)} exceeds the "
            f"{MAX_PAYLOAD_BYTES}-byte limit."
        )
    header = json.loads(raw[4:header_end].decode("utf-8"))
    if not isinstance(header, dict):
        raise ValueError("Binary header must decode to a JSON object.")
    return FrameMessage(header, payload, True)


def receive(raw) -> FrameMessage:
    """Decode either a text JSON message (v1) or a binary message (v2)."""
    if isinstance(raw, (bytes, bytearray, memoryview)):
        return decode(bytes(raw))
    header = json.loads(raw)
    if not isinstance(header, dict):
        raise ValueError("Text message must decode to a JSON object.")
    return FrameMessage(header, b"", False)


def payload_bytes(message: FrameMessage, key: str = "payload_b64") -> bytes:
    """Return the binary payload, or the base64 field from a v1 message."""
    if message.binary:
        return message.payload
    return base64.b64decode(message.header[key], validate=True)


def bgra_to_bgr(payload: bytes, width: int, height: int):
    """View a raw BGRA payload as a contiguous BGR image for OpenCV."""
    import numpy as np

    expected = int(width) * int(height) * 4
    if len(payload) != expected:
        raise ValueError(
            f"BGRA payload is {len(payload)} bytes; expected "
            f"{expected} for {width}x{height}."
        )
    bgra = np.frombuffer(payload, dtype=np.uint8).reshape(height, width, 4)
    return np.ascontiguousarray(bgra[:, :, :3])


def bgr_to_bgra_bytes(image) -> bytes:
    """Convert an OpenCV BGR image into raw BGRA bytes."""
    import numpy as np

    bgra = np.empty((image.shape[0], image.shape[1], 4), dtype=np.uint8)
    bgra[:, :, :3] = image
    bgra[:, :, 3] = 255
    return np.ascontiguousarray(bgra).tobytes()


def rgb_to_bgra_bytes(image) -> bytes:
    """Convert an RGB image (numpy HxWx3) into raw BGRA bytes."""
    import numpy as np

    bgra = np.empty((image.shape[0], image.shape[1], 4), dtype=np.uint8)
    bgra[:, :, 0] = image[:, :, 2]
    bgra[:, :, 1] = image[:, :, 1]
    bgra[:, :, 2] = image[:, :, 0]
    bgra[:, :, 3] = 255
    return np.ascontiguousarray(bgra).tobytes()
