# JoyAI gateway — production deployment

Moonlight Studio desktop app
→ Cloudflare Tunnel (TLS/WSS termination)
→ JoyAI authentication & cloud-minute gateway on the Lium GPU host
→ private JoyAI FastAPI/WebSocket server (loopback only)

The Render-hosted licensing backend remains the authority for subscription
validation. The gateway never touches video frames except to proxy WebSocket
messages between the desktop app and JoyAI, and it never routes through Render.

## 1. Architecture

| Host | Component | Listens on | Reachable from |
|------|-----------|------------|----------------|
| Lium GPU host | JoyAI server | `127.0.0.1:8080` (HTTP+WS) | gateway only |
| Lium GPU host | JoyAI gateway | `127.0.0.1:8090` (HTTP+WS) | Cloudflare Tunnel |
| Render | licensing backend | `https://moonlight.aerovyx.net` | gateway + desktop app |
| Desktop app | Moonlight Studio | — | `https://moonlightapi.aerovyx.net` |

Only the gateway is public. JoyAI's port 8080 is bound to loopback and is
never exposed to the internet. Cloudflare Tunnel terminates TLS and forwards
`https://moonlightapi.aerovyx.net` and `wss://moonlightapi.aerovyx.net/ws` to
the gateway on `127.0.0.1:8090`.

`moonlight.aerovyx.net` (the website / licensing origin) stays behind
Cloudflare Access OTP and is unchanged.

## 2. Gateway service (`gateway/`)

A small FastAPI service that:

* authenticates `Authorization: Bearer <device-entitlement>` on `/health` and `/ws`;
* validates the entitlement against Render (server-to-server, `GATEWAY_SECRET`);
* enforces cloud-minute allowances via atomic reservations (`start` / `heartbeat` / `end`);
* proxies the JoyAI WebSocket protocol transparently (text + binary, in order);
* closes sessions and commits reserved seconds on disconnect, crash, or retry.

### Run

```bash
# On the Lium GPU host, inside the gateway's Python environment
JOYAI_GATEWAY_SECRET="<render-gateway-secret>" \
JOYAI_GATEWAY_LICENSING_URL="https://moonlight.aerovyx.net" \
JOYAI_GATEWAY_WS_URL="ws://127.0.0.1:8080/ws" \
JOYAI_GATEWAY_HEALTH_URL="http://127.0.0.1:8080/health" \
JOYAI_GATEWAY_HOST="127.0.0.1" \
JOYAI_GATEWAY_PORT="8090" \
JOYAI_GATEWAY_HEARTBEAT_SECONDS="30" \
JOYAI_GATEWAY_MAX_SESSIONS="8" \
python -m gateway
```

or with uvicorn:

```bash
uvicorn gateway.app:app --host 127.0.0.1 --port 8090
```

### Environment variables

| Variable | Default | Meaning |
|----------|---------|---------|
| `JOYAI_GATEWAY_SECRET` | _(required)_ | Service-to-service secret Render checks on `/api/v1/gateway/*`. Generate with `python -c "import secrets; print(secrets.token_urlsafe(48))"`. Never ship this to the desktop app. |
| `JOYAI_GATEWAY_LICENSING_URL` | `https://moonlight.aerovyx.net` | Render licensing origin. |
| `JOYAI_GATEWAY_WS_URL` | `ws://127.0.0.1:8080/ws` | Private JoyAI WebSocket endpoint (loopback). |
| `JOYAI_GATEWAY_HEALTH_URL` | `http://127.0.0.1:8080/health` | Private JoyAI health endpoint. |
| `JOYAI_GATEWAY_HOST` | `127.0.0.1` | Gateway bind address. |
| `JOYAI_GATEWAY_PORT` | `8090` | Gateway bind port. |
| `JOYAI_GATEWAY_HEARTBEAT_SECONDS` | `30` | How often the gateway charges cloud minutes to Render. |
| `JOYAI_GATEWAY_MAX_SESSIONS` | `8` | Process-local cap on concurrent GPU sessions. |
| `JOYAI_GATEWAY_MAX_SESSIONS_PER_DEVICE` | `1` | Concurrent sessions per device. |
| `JOYAI_GATEWAY_MAX_MESSAGE_BYTES` | `8388608` | Max WebSocket frame size. |
| `JOYAI_GATEWAY_LOG_LEVEL` | `info` | Uvicorn log level. |

The gateway refuses to start when `JOYAI_GATEWAY_SECRET` is empty — an
unauthenticated media gateway is not a deployable state.

## 3. Render licensing backend (`server/`)

Set on Render (environment variables only — never in source, never committed):

```bash
# Separate gateway-only credential. Distinct from LICENSE_SECRET and CODE_PEPPER.
GATEWAY_SECRET="<same-value-as-above>"

# Stale cloud sessions are reaped after this many seconds without a heartbeat.
CLOUD_SESSION_STALE_SECONDS=120
```

`LICENSE_SECRET` and `CODE_PEPPER` stay on Render only. The gateway holds
`GATEWAY_SECRET` and calls:

* `POST /api/v1/gateway/validate` — signature + current DB state (active/revoked/expired, plan, cloud allowance)
* `POST /api/v1/gateway/session/start` — reserve allowance atomically (`BEGIN IMMEDIATE`)
* `POST /api/v1/gateway/session/heartbeat` — charge server-measured elapsed time, cap the reservation at the remaining allowance
* `POST /api/v1/gateway/session/end` — commit reserved seconds and close the session

A missing/empty `GATEWAY_SECRET` makes Render return 404 for these paths, so
the feature looks absent rather than open.

### Cloud-minute accounting

* Unit: wall-clock seconds of an authenticated JoyAI WebSocket session.
* Starter: 0 minutes → cloud access rejected.
* Creator: 60 minutes per UTC calendar month.
* Studio: 240 minutes per UTC calendar month.
* Single-use passes: one lifetime allowance.
* `cloud_usage` holds committed seconds; `cloud_sessions` holds seconds
  reserved by live sockets. Stale sessions are reaped and committed once, so a
  crashed gateway cannot hold allowance forever or double-charge a retry.
* Heartbeats charge only server-measured elapsed time, capped at
  `MAX_USAGE_DELTA_SECONDS` (300 s) per report.

## 4. Cloudflare Tunnel

Install `cloudflared` on the Lium GPU host and authenticate once:

```bash
cloudflared tunnel create moonlight-gateway
cloudflared tunnel route dns moonlight-gateway moonlightapi.aerovyx.net
```

Create the tunnel config (e.g. `~/.cloudflared/config.yml`):

```yaml
tunnel: <tunnel-id>
credentials-file: ~/.cloudflared/<tunnel-id>.json

ingress:
  # Public JoyAI gateway — HTTPS + WSS, terminated by Cloudflare.
  - hostname: moonlightapi.aerovyx.net
    service: http://127.0.0.1:8090
  - service: http_status:404
```

Run the tunnel:

```bash
cloudflared tunnel run moonlight-gateway
```

Route result (Cloudflare dashboard → Tunnel → Public hostname):

| Public hostname | Service | TLS | Auth |
|-----------------|---------|-----|------|
| `moonlightapi.aerovyx.net` | `http://127.0.0.1:8090` (gateway) | HTTPS/WSS | gateway bearer token |
| `moonlight.aerovyx.net` | Render licensing | HTTPS | Cloudflare Access OTP (unchanged) |

Only remove JoyAI's OTP requirement after gateway authentication is implemented
and verified. Do not disable the tunnel or expose port 8080 directly.

## 5. Desktop app integration

Release builds use `https://moonlightapi.aerovyx.net` (via
`MOONLIGHT_CLOUD_URL`, default `https://moonlightapi.aerovyx.net`) and the
WebSocket resolves to `wss://moonlightapi.aerovyx.net/ws`. TLS verification is
preserved.

The app automatically supplies the existing signed device entitlement as
`Authorization: Bearer <entitlement>` — there is no manual token field and no
second activation system.

"Test connection" in Settings → Cloud:

1. obtains the current entitlement from the licensing store;
2. sends it to `GET /health`;
3. verifies the gateway response;
4. performs the authenticated WebSocket handshake;
5. reports authentication, exhaustion, model-readiness, and TLS errors
   separately.

It never starts an inference session.

## 6. Verification (executed)

* Server unit tests: `server/tests` — 44 passed (gateway auth, revoke/expiry,
  plan gating, exhaustion, concurrency, idempotent end).
* Gateway tests: `gateway/tests` — 11 passed (missing/invalid/revoked/expired
  tokens, starter rejection, exhaustion, upstream failure, ordering, one
  session per device).
* `flutter analyze`: no issues.
* Flutter tests: 141 passed.

Live Lium/Cloudflare deployment verification is external to this machine.

## 7. Optional camera-off mode

Skipped for this release. The camera capture, FFmpeg process, and engine
startup are tightly coupled to the Studio session graph; adding a clean
camera-on/off toggle would require reworking `CapturePipeline` and engine
initialization ordering, which risks breaking the working video path. The
gateway, MeanVC2 interpreter repair, FFmpeg lifecycle fix, and bounded audio
backlog are the shipping work for this release.
