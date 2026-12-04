# JoyAI-Video-Edit 1.1 integration

This document is the contract between Moonlight Studio and the official
JoyAI-Video-Edit 1.1 server. The app-side implementation is
`app/lib/engines/avatar/joyai/` plus `app/lib/infrastructure/joyai/`; the
protocol was extracted from the upstream `server.py` and is not invented.

The server is **not** hosted by this project. Until a Linux/CUDA host exists
(Lium is the intended provider), the app runs in a clearly labelled
unconfigured state, or in mock mode that never performs inference.

---

## 1. What the server is

* A FastAPI application (`server.py`) that serves:
  * `GET /` — a browser UI (not used by the app)
  * `GET /health` — readiness
  * `GET /debug` — diagnostics
  * `WS /ws` — the streaming session
* Defaults that matter to the app: `--host 127.0.0.1`, `--port 8080`,
  `--width 840`, `--height 480`, `--fps 24`, `--num-inference-steps 2`.
* Inference uses the DiT/VAE/text-encoder checkpoints configured on the
  server. Prompt enhancement (`--use-pe`) is a server feature with its own
  backend (`qwen`, `api`, `none`).
* Video in and out is **MJPEG by default**. H.264 is only negotiated when the
  server is started with auto uplink/downlink codecs; the app always requests
  `mjpeg` because Flutter has no H.264 decoder in this pipeline.
* Dimensions are snapped by the server to its VAE alignment (multiples of 8
  in practice). The app treats odd sizes as a warning, not an error.

The server process is Linux/CUDA-only in practice. Do not attempt to install
its PyTorch model stack in the Flutter app or use Windows as the inference
host.

---

## 2. Wire protocol (exact)

One WebSocket connection per session. JSON text messages carry control
metadata; the JPEG bytes of a frame are a separate binary message immediately
after the JSON that describes it.

### Server → client

| Message | Meaning |
| --- | --- |
| `{"type":"queue_position","position":N,"ahead":N}` | Waiting for the single GPU slot. Repeated. |
| `{"type":"session_granted"}` | The client may send `start`. |
| `{"type":"started", ...}` | Session created. Includes `width`, `height`, `frames_per_next_chunk`, `output_codec`, `input_codec`, `ref_image`, `detection_mode`, `use_pe`. |
| `{"type":"chunk_start","chunk_idx":N}` | A chunk is being processed. |
| `{"type":"output_frame", ...}` + **binary JPEG** | One edited frame. `source_seq` and `t_capture_ms` tie it back to an input. |
| `{"type":"chunk_done","frames_in":N,"frames_out":N,"next_chunk_needs":N}` | Chunk acknowledged. `frames_in` is cumulative and is the app's backpressure signal. While a face/person gate is closed the server also emits this with unchanged `frames_out`, so the app keeps sending frames instead of stalling on in-flight backpressure. |
| `{"type":"pong","t":<echo>,"ts":<server ms>}` | Reply to `ping`. |
| `{"type":"waiting_face","reason":"..."}` / `{"type":"no_person"}` | The face/person gate is holding output. The app surfaces this as a status hint. |
| `{"type":"session_reset","reason":"..."}` | Server reset the temporal state (for example after a scene change). |
| `{"type":"flow_drop","dropped_total":N}` | Server dropped frames because the client is behind. |
| `{"type":"session_timeout","message":"..."}` | The server released the slot (upstream idles out after ~10 s without output). The app reconnects if auto-reconnect is enabled. |
| `{"type":"error","message":"..."}` | Protocol/session error. Never contains the bearer token. |

### Client → server

1. `start` after `session_granted`:

```json
{
  "type": "start",
  "session_id": "<client generated>",
  "prompt": "cinematic studio lighting",
  "width": 840,
  "height": 480,
  "use_pe": false,
  "detection_mode": "near",
  "seed": 42,
  "kv_reset_frames": 0,
  "output_quality": 60,
  "fps": 24,
  "output_codec": "mjpeg",
  "input_codec": "mjpeg",
  "freeze_kv_on_static": false,
  "profile_timings": false,
  "ref_image": "data:image/png;base64,..."
}
```

`ref_image` is optional. The server accepts either a data URL or bare base64
and decodes it as the identity reference. `detection_mode` is `off`, `near`,
or `full`.

`detection_mode` semantics (server-side):

* `off`: no face or body gate; accepted frames go straight to editing.
* `near` (default): face-geometry gate only. A detected face must be centered
  for a single subject (`|cx - 0.5| <= 0.35`) and stay stable for about one
  second of declared-fps frames. There is no torso-room requirement by
  default and no YOLO body-presence check, so normal desk framing does not
  need to show a full body. Possible `waiting_face.reason` values are
  `no_face`, `off_center`, `settling`, and `too_close` (only when a non-zero
  `fg_min_below_ratio` is explicitly configured). If the face later
  disappears, the server emits `no_person` with `reason: "no_face"` after the
  absence debounce.
* `full`: face gate plus YOLO full-body gate. It additionally requires a
  visible full person box and can hold on `full_body_needed` or `no_person`.

2. One frame:

```text
{"type":"frame_meta","session_id":"...","seq":N,"t_capture_ms":<capture wall clock>}
<binary JPEG bytes>
```

The server pairs the most recent `frame_meta` with the next binary message.

3. `{"type":"ack","session_id":"...","recv":<received output frames>}` after
   chunks. `{"type":"ping","session_id":"...","t":<client ms>,"recv":N,"rtt":N}`
   every 5 seconds. `{"type":"stop","session_id":"..."}` on Stop.

`session_id` is checked by the app on inbound messages: anything for a stale
session is ignored, so a reconnect cannot mix frames from two sessions.

### Backpressure and pacing

* The app sends at most `fps` frames per second.
* It stops sending while `sent - chunk_done.frames_in >= maxInFlightFrames`.
* At most one JPEG encode and one output decode run at a time. A frame that
  cannot be encoded or sent is dropped and counted; nothing queues without
  bound.
* A received output frame is paired with the pending `output_frame` metadata.
  If metadata and bytes get out of sync (older server, malformed stream), the
  pending metadata is cleared and the bytes are ignored.
* The server itself rejects frames sent before `start`.

---

## 3. App configuration

Settings → **Cloud**:

| Field | Default | Notes |
| --- | --- | --- |
| Server URL | empty | `host`, `http(s)://`, `ws(s)://`, with an optional path prefix. No default endpoint. |
| WebSocket path | `/ws` | Joined to an http(s) URL prefix. An explicit `ws(s)://.../custom` endpoint is used as-is. |
| Access token | empty | Sent as `Authorization: Bearer ...`. **Never persisted**; it is cleared when the app exits. |
| Connect timeout | 15 s | HTTP and WebSocket handshake. |
| Auto reconnect | on | Linear backoff, capped at 30 s. |
| Max reconnect attempts | 5 | Then the engine reports `error`. |
| Reconnect delay | 3 s | Multiplied by the attempt number. |
| Width / height | 840 × 480 | Passed in `start`; the server snaps to its alignment. |
| FPS | 24 | Also used for client-side pacing. |
| Output quality | 60 | 1–100. |
| Detection mode | near | `off`, `near`, `full`. `full` enables body detection on the server. |
| Prompt enhancement | off | Sets `use_pe`. Recommended off for low-VRAM hosts. |
| Max in-flight frames | 12 | 1–64. |
| Mock mode | off | See §6. |
| Prompt | empty | Required to start. |

`JoyAiConfig.validate()` returns human-readable problems. Invalid schemes,
frame rate, quality, in-flight limits, and detection modes are blocking.
Unencrypted `http`/`ws` and non-multiple-of-8 dimensions are warnings: both
are legitimate on a LAN during testing.

`JoyAiConfig` derives the endpoints:

* `https://host/prefix` → `wss://host/prefix/ws`, health at
  `https://host/prefix/health`
* explicit `wss://host/stream` → used unchanged; health at
  `https://host/health`
* bare `host:port` → `https://host:port`

---

## 4. Session states

The engine exposes `JoyAiState`:

`unconfigured → idle → connecting → ready/processing → stopping →
disconnected`, with `error` and `mock` as terminal/parallel states.

Mapping from server events:

| Server event | Engine state |
| --- | --- |
| no URL | `unconfigured` |
| socket opened | `connecting` |
| `queue_position` | `connecting` (with queue position) |
| `session_granted` → client sends `start` | `connecting` |
| `started` | `processing` (or `mock`) |
| first decoded output | `processing` |
| `stop` → socket closed | `stopping` → `disconnected` |
| socket error / exhausted reconnect | `error` |
| `session_timeout` | `connecting` if reconnecting, else `disconnected` |

The Studio screen maps this to its eight user-visible states (Idle,
Initializing, Ready, Connecting, Processing, Stopping, Disconnected, Error)
and keeps the local preview alive the whole time.

---

## 5. Failure isolation and privacy

* The engine never throws from `process()`. A cloud failure returns the last
  output frame, or the raw camera frame while waiting, so video and local
  audio keep running.
* JoyAI, LivePortrait, and Seed-VC initialize and degrade independently.
  A cloud failure cannot stop the local capture pipeline.
* Before the first cloud Start, the app shows a consent dialog that names the
  endpoint and says camera frames will leave the machine. Declining starts
  nothing and captures nothing. The dialog can be disabled with
  Settings → General → "Confirm before cloud streaming"; while it is enabled
  (the default) every cloud Start requires an explicit confirmation.
* No frames are encoded or sent before `started`.
* Stop sends `stop`, cancels timers/subscriptions, and closes the socket
  immediately. Reconnect timers are cancelled so a stopped session cannot
  resurrect itself.
* Engine errors are sanitized: `Bearer <token>` is replaced with
  `Bearer ***` before being written to the session log or shown in the UI.
  Frames and reference images are never logged.
* Reference images are local files, read only during `prepareAvatar`, checked
  for type (PNG/JPEG/WebP) and size (≤ 25 MB), and sent only inside the
  `start` message.

---

## 6. Mock mode

Mock mode is for UI and state testing on a machine with no GPU host:

* It simulates `queue_position` → `session_granted` → `started` and a
  `session_timeout` on stop.
* It **discards** all binary input and never emits output frames. The preview
  stays local. The status text says "mock" and the server echoes `mock: true`.
* It never claims to have edited a frame. Do not present mock mode as a
  working cloud integration.

---

## 7. Connection test

"Test connection" in Settings → Cloud performs two independent checks:

1. `GET /health` with the bearer token. It expects JSON with
   `ok == true` and `runtime_loaded == true`. It reports `device` and any
   `error`. A 401/403 is reported as a credential problem. A 2xx that is not
   JSON is reported as "reachable but not verifiable".
2. A WebSocket upgrade on the configured endpoint. It connects, waits 250 ms,
   and closes. It never sends `start`, so no session is created and no frames
   are sent. A handshake failure is reported separately.

This distinguishes "server down", "model still loading", "wrong token",
"TLS problem", and "WebSocket path wrong".

---

## 8. Server requirements

### Hardware

* Linux + NVIDIA CUDA. The model stack is not supported on Windows for
  real-time use.
* The research target is an RTX 5090 32 GB at 840 × 480, 24 FPS, with FP8 and
  SageAttention, prompt enhancement off: roughly 21.5 GiB steady and about
  28 GiB peak. These are planning numbers from
  `docs/research-brief.md`, not measurements from this repo.
* A smaller GPU can run the server, but expect lower resolution/FPS and more
  dropped frames.

### Software

* A Python environment with the upstream JoyAI-Video-Edit 1.1 dependencies
  (PyTorch + CUDA, FastAPI, uvicorn, and the model runtime).
* The DiT, VAE, and text-encoder checkpoints the upstream server expects
  (`--dit-ckpt`, `--vae-ckpt`, `--text-encoder-ckpt`).
* Optional: prompt-enhancer weights or API credentials if `--use-pe` is on.
* Optional: YuNet/person-detector ONNX files for the face/body gates. Missing
  ones degrade the gate rather than crash the server.

### Run

```bash
# On the GPU host, from the JoyAI-Video-Edit server directory
python server.py --host 0.0.0.0 --port 8080 \
  --width 840 --height 480 --fps 24 \
  --output-quality 60 --no-use-pe
```

Then either expose port 8080 behind TLS, or reach it through an SSH tunnel.

### TLS and auth

The upstream server has no authentication and speaks plain HTTP/WebSocket.
Do not expose it directly to the internet.

Two supported deployment shapes:

1. **SSH tunnel (simplest, encrypted in transit):**

   ```bash
   ssh -N -L 8080:127.0.0.1:8080 user@gpu-host
   ```

   Set the app URL to `http://127.0.0.1:8080`. The app warns that the endpoint
   is not encrypted; over an SSH tunnel that warning is informational.

2. **Reverse proxy with TLS + bearer token:** terminate TLS at nginx/Caddy,
   forward `/ws` and `/health`, and require `Authorization: Bearer <token>`.
   Set the app URL to `https://...` and paste the token into Settings → Cloud.
   The token is held in memory only.

Dart verifies TLS certificates by default. A self-signed certificate fails
with a clear "TLS certificate verification failed" message; use a trusted
certificate (for example Let's Encrypt) rather than disabling verification.

### Lium hosting (intended, not purchased)

There is no Lium deployment in this repository. When one exists:

1. Provision a Linux CUDA template with enough VRAM for the chosen
   resolution (32 GB for the 840 × 480 target).
2. Install the server environment and checkpoints on persistent storage.
3. Start `server.py` bound to the host's private interface.
4. Reach it through Lium's SSH/port-forward mechanism or a TLS proxy.
5. Put the resulting URL and token into Settings → Cloud and run
   "Test connection".

Do not commit a host IP, URL, or credential. The app has no built-in default.

---

## 9. Known limitations

* Live cloud inference has **not** been run from this machine; there is no
  configured Linux/CUDA host. The code path is implemented against the
  upstream protocol and covered by unit tests and mock mode.
* The app requests MJPEG only. H.264 would need a decoder in the Flutter
  pipeline and is intentionally unsupported.
* `session_timeout` after ~10 s without output is an upstream behaviour; the
  app reconnects, but a paused session will visibly re-queue.
* The connection test proves reachability, not that a specific prompt or
  reference image will produce a good edit.
* Output frames are decoded on the UI isolate. At 840 × 480 / 24 FPS this is
  the intended ceiling; higher settings are not validated.
