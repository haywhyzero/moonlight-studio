# Prompt for the JoyAI cloud-side agent

Copy everything below this line into the cloud agent's session.

---

You own the JoyAI cloud stack:

```
Moonlight Studio desktop app
  -> Cloudflare Tunnel  wss://moonlightapi.aerovyx.net/ws
  -> gateway            http://127.0.0.1:8090
  -> JoyAI upstream     http://127.0.0.1:8080  (loopback only)
```

Your job is to find and fix why a real desktop session gets no output
frames and drops. Do not change the desktop app; it follows
`docs/joyai-integration.md` and is not the failing side in the evidence below.

## What is already established from the desktop side

These are facts from the client code and live checks. Treat them as inputs,
not hypotheses to debate.

- The client sends `start`, then `{"type":"frame_meta","session_id":...}` +
  binary JPEG for each frame, and expects `{"type":"output_frame",...}` +
  binary JPEG for each output.
- The client has **no local face detector**. The UI strings
  `Waiting for a centred face (<reason>)` and `No person detected...` can
  only come from your `waiting_face` / `no_person` events.
- Therefore, when those gate messages appear:
  - the app -> server WebSocket path is alive (you are receiving frames), and
  - the server -> app path is alive (the app is receiving your events).
- The app's `Received` counter stays 0 because your server emits no
  `output_frame` while the gate is closed. That is expected, not a client bug.
- When your server sends `session_timeout`, the client reconnects. A closed
  gate therefore looks like "connection keeps dropping".
- The client ignores any inbound message whose `session_id` differs from the
  client-generated one (or omits it). If you generate your own id, echo the
  client's id exactly or omit the field.
- The client treats `chunk_done.frames_in` as **cumulative** and uses
  `max()` for backpressure.

## Current live evidence (as of 2026-12-03)

```
https://moonlight.aerovyx.net/pricing    -> 200   (Render is fine)
https://moonlightapi.aerovyx.net/health  -> 530   error code: 1033
```

Cloudflare **1033** means the tunnel connector for
`moonlightapi.aerovyx.net` is not connected. Nothing can reach the gateway
until `cloudflared tunnel run moonlight-gateway` is up on the GPU host and the
gateway is listening on `127.0.0.1:8090`.

## Desktop session parameters actually used

- Capture: `640x360 @ 15 fps`
- `start` payload: `width=840`, `height=480`, `fps=24`,
  `detection_mode=near`, `output_quality=60`, `seed=42`,
  `kv_reset_frames=0`, `freeze_kv_on_static=false`,
  `profile_timings=false`, `input_codec=mjpeg`, `output_codec=mjpeg`,
  `ref_image=<data URL>`
- The client center-crops 640x360 to 840x480 (7:4) and upscales. This does
  not zoom the face, so "too close" is unlikely to be caused by client
  cropping.
- Correct public endpoint: `wss://moonlightapi.aerovyx.net/ws`
  (WebSocket path `/ws`).

## Unsolved problems

1. **Tunnel/gateway availability.** `moonlightapi.aerovyx.net` returns
   Cloudflare 1033. Confirm the tunnel connector, the gateway process, and
   the upstream process are all running and healthy.
2. **The face/person gate never opens.** The client sees `waiting_face`
   reasons such as `no_face` and "too close", and `no_person`; no
   `output_frame` is ever produced; the session then hits `session_timeout`
   and reconnects in a loop.
3. **Possible output-pairing mismatch.** If you emit a binary JPEG without a
   preceding `output_frame` JSON, or under a different `type` name, the
   client silently drops it (it now logs this as
   `binary frame without output_frame meta`).
4. **Possible `start` negotiation mismatch.** Confirm you accept the payload
   above and that `started.width/height` match what you actually expect on
   the wire. If you clamp or pad dimensions, say so explicitly.
5. **Possible fps/idle-timeout mismatch.** The client declares 24 fps but the
   camera only produces 15 fps. If your idle timer or chunk scheduler assumes
   24 fps, it may time out even while frames are arriving.
6. **Possible `ref_image` decode failure.** Verify the data URL decodes and
   report `started.ref_image` truthfully.
7. **Unclear `detection_mode` semantics.** Document what `off`, `near`, and
   `full` do, and which `waiting_face.reason` values each can emit.

## What is most likely wrong (ranked)

1. The tunnel connector is down (1033), so no session can reach you.
2. Once the tunnel is up, the upstream face/detector gate rejects normal
   desk-distance frames (too close / no face), produces no output, and the
   idle timeout then releases the slot.
3. If the gate is not the cause, the next most likely cause is a protocol
   mismatch on the output path: missing/renamed `output_frame`, binary sent
   without metadata, or a `session_id` that does not echo the client's.

## What to do, in order

1. Bring up the stack and prove reachability:
   - `cloudflared tunnel info moonlight-gateway`
   - gateway up on `127.0.0.1:8090`
   - upstream `/health` on `127.0.0.1:8080`
   - from outside, `https://moonlightapi.aerovyx.net/health` must return an
     auth JSON error (401/403), not 530.
2. Add server-side logging for one full session:
   - WS accept / close code and reason
   - received `start` payload (redact `ref_image`)
   - `started` dimensions and codecs
   - every `waiting_face` with the exact `reason`, the detected face bbox,
     and the frame dimensions
   - every `no_person`
   - `chunk_start` / `chunk_done` with `frames_in`, `frames_out`,
     `next_chunk_needs`
   - every `output_frame` emit
   - `session_timeout`
3. Reproduce with a normal desk-distance face. Record the gate reason(s) and
   the bbox-to-frame ratio that triggers them.
4. Test `detection_mode=off`:
   - If output flows with `off`, the gate/thresholds are the defect. Fix the
     thresholds or document the exact framing required.
   - If it still does not flow, focus on the output pipeline and message
     pairing.
5. Confirm the exact output wire sequence for one frame:
   `{"type":"output_frame",...}` immediately followed by the binary JPEG,
   with no interleaved messages, and with the client's `session_id` echoed
   (or omitted).
6. Confirm `chunk_done.frames_in` is cumulative.
7. Confirm what resets the idle timeout. If only output resets it, a closed
   gate will always time out; either keep the session alive while frames are
   arriving or send a keepalive event.
8. Confirm the server tolerates 15 fps input and 840x480.
9. Confirm `ref_image` decodes successfully.

## Deliverables

- Root cause of the closed gate, with the exact `reason` values and bbox
  ratios that trigger it.
- Either fixed detector thresholds or a precise statement of the framing the
  detector requires.
- Proof that `output_frame` + binary are emitted and paired (sample sequence).
- Confirmation that an idle timeout no longer fires while the gate is closed
  but frames are still arriving.
- Confirmation that the tunnel, gateway, and upstream are reachable.
- Logs from one complete session: connect -> start -> frames -> gate events
  -> output or timeout -> close code.

## Constraints

- Do not change the desktop protocol; match `docs/joyai-integration.md`.
- Keep port 8080 loopback-only and reachable only through the gateway.
- Do not disable gateway auth, TLS, or Cloudflare Tunnel.
- Correlate timestamps with the desktop log lines tagged `[joyai]` in
  `%LOCALAPPDATA%\MoonlightStudio\logs\session-*.log`.
