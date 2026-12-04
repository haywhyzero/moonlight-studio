"""
Shared message protocol for Flutter <-> Python worker IPC over a localhost
WebSocket. Every worker (motion, liveportrait, musetalk, wav2lip, voice)
speaks this same envelope so WorkerIpcClient on the Dart side needs no
per-engine special-casing.

Two wire versions share the port; workers accept both:

* v1 (text): one JSON object per WebSocket text message, image bytes in
  ``payload_b64`` (PNG + base64).
* v2 (binary, preferred): ``[u32 headerLen][JSON header][raw payload]`` —
  see ``protocol/frames.py`` and ``docs/worker-protocol.md``.

Inbound (Flutter -> worker):
    {"type": "init", "config": {...}}
    {"type": "prepare", "imagePath": "..."}
    {"type": "frame", "seq": <int>, "payload_b64": "...", "motion": {...}}   v1
    {"type": "frame", "seq": <int>, "width": w, "height": h,
     "format": "bgra8888"} + raw payload                                     v2
    {"type": "shutdown"}

Outbound (worker -> Flutter):
    {"type": "ready"}
    {"type": "prepare_result", "success": bool, "cacheData": {...}, "error": str|None}
    {"type": "result", "seq": <int>, "payload_b64": "..."}                   v1
    {"type": "result", "seq": <int>, "width": w, "height": h,
     "format": "bgra8888"} + raw payload                                     v2
    {"type": "error", "message": "..."}

In v1 all video ``payload_b64`` fields (both directions) are PNG-encoded
image bytes. In v2 they are raw BGRA buffers. Error messages stay JSON text
in both versions so a client only needs one error path.

Workers also print plain-text status lines to stdout for WorkerManager's
lightweight state parser: LOADING_MODEL / READY / PROCESSING / DEGRADED.
"""

import json


def parse(raw: str) -> dict:
    return json.loads(raw)


def encode(message: dict) -> str:
    return json.dumps(message)


def error(message: str) -> str:
    return encode({"type": "error", "message": message})


def result(seq: int, payload_b64: str, width: int | None = None, height: int | None = None) -> str:
    message = {"type": "result", "seq": seq, "payload_b64": payload_b64}
    if width is not None:
        message["width"] = int(width)
    if height is not None:
        message["height"] = int(height)
    return encode(message)
