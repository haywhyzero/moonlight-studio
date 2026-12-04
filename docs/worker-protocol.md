# Worker IPC protocol

Every Python worker is a localhost WebSocket server. Flutter is the only
client. This document is the contract; the code lives in
`python/common/protocol/` and `app/lib/infrastructure/ipc/`.

Two versions share the same port. Workers accept both on every message, so
the transport can be switched per engine without restarting anything else.

## v2 (default) — binary frames

One WebSocket **binary** message:

```
offset  size        field
0       4           header length N, unsigned 32-bit, little-endian
4       N           UTF-8 JSON header
4+N     remaining   payload bytes
```

* The header is a normal protocol object: `type`, `seq`, plus engine fields.
  For video it also carries `width`, `height`, and `format`.
* `format` is `bgra8888` for video in v2. The payload is a raw buffer with
  **no row padding**: `width * height * 4` bytes, first byte blue, then
  green, red, alpha. Alpha is always 255 from our workers.
* A message with no payload (for example `shutdown`) is the same framing with
  `N` bytes of header and zero payload bytes.

Limits: header ≤ 64 KiB, payload ≤ 64 MiB. Both sides reject anything larger
with a format error instead of allocating unbounded memory.

Versions tolerate unknown header fields, so adding a field does not break an
older peer. Removing or reinterpreting a field is a protocol change.

## v1 (fallback) — text JSON

One WebSocket **text** message containing a single JSON object. Video bytes
are PNG-compressed and base64-encoded in `payload_b64`. Command messages
(`init`, `prepare`, `shutdown`) are identical in v1 and v2 except that v2
still sends them as text JSON — binary framing is only used when there is a
pixel payload.

Why keep it: it is the compatibility path for older workers and the control
group for A/B measurements. Set the engine setting `transport: json` to use
it.

## Choosing the version

* Dart: `EngineConfig` key `transport`, values `binary` (default) or `json`
  (`app/lib/infrastructure/ipc/frame_transport.dart`).
* Python: automatic per message. `protocol.frames.receive(raw)` returns the
  header plus `binary=True` for bytes and `binary=False` for text.

Engines that receive a frame that is not raw BGRA (for example an encoded PNG
produced by another engine) fall back to the v1 PNG+base64 send even in
binary mode. Relabelling compressed bytes as raw pixels would corrupt them.

## Message types

Inbound (Flutter → worker):

| type | fields | response |
|---|---|---|
| `init` | `config` (optional) | none; worker prints `READY` |
| `prepare` | `imagePath` (identity or portrait image) | `prepare_result` |
| `frame` | `seq`, `width`, `height`, `format`, payload | `result` or `error` |
| `shutdown` | — | connection closes |

Outbound (worker → Flutter):

| type | fields |
|---|---|
| `prepare_result` | `success`, `cacheData`, `error` |
| `result` | `seq`, `width`, `height`, `format`, payload |
| `motion_result` | `seq`, `landmarks` (212 floats), `confidence` |
| `error` | `seq` (if known), `message` |

`prepare_result` and `error` are always text JSON, even in v2, so a client
only needs one error path. `motion_result` is also text JSON because it
carries no pixels.

## `seq`

The client increments `seq` per frame per connection and the worker echoes it
on the result. Clients ignore results for other sequences. The server
processes one frame at a time per connection today; `seq` still protects
against a timed-out request completing later.

## Error semantics

* A frame-level failure is sent as `error` with the same `seq`; the client
  fails that frame and continues.
* A startup failure is printed as `FATAL ...` on stderr (WorkerManager marks
  the worker failed) and the process exits.
* Malformed binary input (short header, oversized header, undecodable JSON)
  raises `ValueError` in the worker. Video workers report it as an `error`
  message; a protocol violation that prevents reading the next message closes
  the connection.
* The client never retries a failed frame automatically. The pipeline drops
  it and reports the stage failure in `PipelineHealth`.

## Which workers speak v2

| Worker | v2 request | v2 reply |
|---|---|---|
| `motion_worker` | raw BGRA | text JSON (`motion_result`) |
| `faceswap_worker` | raw BGRA | raw BGRA |
| `liveportrait_worker` | raw BGRA | raw BGRA |
| `wav2lip_worker` | v1 only (two payloads: video + audio) | v1 |
| `musetalk_worker` | v1 only (not implemented) | v1 |
| `voice_worker` | audio-only; not part of frame transport | v1 |

Wav2Lip's two-payload frame does not fit the single-payload v2 message yet;
it remains on v1 until that stage is implemented.

## Size math

A 640×360 BGRA frame is 921,600 bytes. The same frame as PNG in the current
pipeline is ~220 KB, but producing it costs a pure-Dart PNG encode on the UI
isolate plus base64 expansion (~293 KB of text). v2 moves 921 KB over
loopback (≈1 ms) with a single copy on each side and no compression work.
