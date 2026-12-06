"""Environment-driven gateway configuration.

Every value can be supplied through the process environment so the Lium host
can be provisioned without editing source. Secrets are read from the
environment only and are never written to disk by this service.
"""

from __future__ import annotations

import os
from dataclasses import dataclass


def _env(name: str, default: str = "") -> str:
    return os.environ.get(f"JOYAI_GATEWAY_{name}", default).strip()


def _env_int(name: str, default: int) -> int:
    raw = _env(name)
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        return default


def _env_float(name: str, default: float) -> float:
    raw = _env(name)
    if not raw:
        return default
    try:
        return float(raw)
    except ValueError:
        return default


@dataclass(frozen=True)
class GatewaySettings:
    # Render licensing authority. `/api/v1/*` is already reachable without
    # Cloudflare Access OTP, exactly like activation from the desktop app.
    licensing_url: str = "https://moonlight.aerovyx.net"
    # Separate service-to-service secret. Never sent to the desktop app and
    # never the same value as LICENSE_SECRET or CODE_PEPPER.
    gateway_secret: str = ""

    # Private JoyAI server. Keep it bound to loopback on the GPU host.
    joyai_ws_url: str = "ws://127.0.0.1:8080/ws"
    joyai_health_url: str = "http://127.0.0.1:8080/health"

    host: str = "127.0.0.1"
    port: int = 8090

    # Cloud-minute accounting heartbeat. The licensing backend charges only
    # server-measured elapsed time, so a missed heartbeat is not double billed.
    heartbeat_seconds: float = 30.0
    heartbeat_failure_limit: int = 3
    # Short cache for the read-only /health entitlement check. WebSocket
    # sessions never use it: they call the licensing backend directly.
    validation_cache_seconds: float = 15.0

    connect_timeout_seconds: float = 15.0
    http_timeout_seconds: float = 10.0
    upstream_close_timeout_seconds: float = 5.0

    # Resource limits.
    max_sessions: int = 8
    max_sessions_per_device: int = 1
    max_message_bytes: int = 8 * 1024 * 1024

    # Pre-auth amplification guard (M11). Every /health and /ws handshake with
    # a parseable bearer triggers an outbound licensing call; these caps stop
    # the gateway from being used as a reflector against the authority.
    preauth_rate_per_minute: int = 30
    max_concurrent_validates: int = 16

    # Ceilings applied to client "start" commands (M6). Per-plan caps should
    # come from the licensing authority; until /validate returns them, the
    # gateway enforces a conservative global cap so a tampered client cannot
    # request 8K/120fps sessions.
    max_start_width: int = 1920
    max_start_height: int = 1080
    max_start_fps: int = 30

    log_level: str = "info"

    def validate_for_startup(self) -> None:
        if not self.gateway_secret:
            raise RuntimeError(
                "JOYAI_GATEWAY_SECRET is required; refusing to run an "
                "unauthenticated media gateway."
            )
        if not self.licensing_url.startswith(("https://", "http://")):
            raise RuntimeError("JOYAI_GATEWAY_LICENSING_URL must be an HTTP(S) URL.")
        if not self.joyai_ws_url.startswith(("ws://", "wss://")):
            raise RuntimeError("JOYAI_GATEWAY_WS_URL must be a ws(s):// URL.")
        if not self.joyai_health_url.startswith(("http://", "https://")):
            raise RuntimeError("JOYAI_GATEWAY_HEALTH_URL must be an HTTP(S) URL.")
        if self.max_sessions < 1 or self.max_sessions_per_device < 1:
            raise RuntimeError("Session limits must be at least 1.")
        if self.heartbeat_seconds <= 0:
            raise RuntimeError("JOYAI_GATEWAY_HEARTBEAT_SECONDS must be positive.")
        if self.preauth_rate_per_minute < 1 or self.max_concurrent_validates < 1:
            raise RuntimeError("Pre-auth limits must be at least 1.")
        if min(self.max_start_width, self.max_start_height, self.max_start_fps) < 1:
            raise RuntimeError("Start ceilings must be at least 1.")


def load_settings() -> GatewaySettings:
    return GatewaySettings(
        licensing_url=_env("LICENSING_URL", "https://moonlight.aerovyx.net").rstrip("/"),
        gateway_secret=os.environ.get("JOYAI_GATEWAY_SECRET", "").strip(),
        joyai_ws_url=_env("WS_URL", "ws://127.0.0.1:8080/ws"),
        joyai_health_url=_env("HEALTH_URL", "http://127.0.0.1:8080/health"),
        host=_env("HOST", "127.0.0.1"),
        port=_env_int("PORT", 8090),
        heartbeat_seconds=_env_float("HEARTBEAT_SECONDS", 30.0),
        heartbeat_failure_limit=max(1, _env_int("HEARTBEAT_FAILURE_LIMIT", 3)),
        validation_cache_seconds=max(0.0, _env_float("VALIDATION_CACHE_SECONDS", 15.0)),
        connect_timeout_seconds=max(1.0, _env_float("CONNECT_TIMEOUT_SECONDS", 15.0)),
        http_timeout_seconds=max(1.0, _env_float("HTTP_TIMEOUT_SECONDS", 10.0)),
        upstream_close_timeout_seconds=max(
            0.5, _env_float("UPSTREAM_CLOSE_TIMEOUT_SECONDS", 5.0)
        ),
        max_sessions=max(1, _env_int("MAX_SESSIONS", 8)),
        max_sessions_per_device=max(1, _env_int("MAX_SESSIONS_PER_DEVICE", 1)),
        max_message_bytes=max(1024, _env_int("MAX_MESSAGE_BYTES", 8 * 1024 * 1024)),
        preauth_rate_per_minute=max(1, _env_int("PREAUTH_RATE_PER_MINUTE", 30)),
        max_concurrent_validates=max(1, _env_int("MAX_CONCURRENT_VALIDATES", 16)),
        max_start_width=max(1, _env_int("MAX_START_WIDTH", 1920)),
        max_start_height=max(1, _env_int("MAX_START_HEIGHT", 1080)),
        max_start_fps=max(1, _env_int("MAX_START_FPS", 30)),
        log_level=_env("LOG_LEVEL", "info").lower() or "info",
    )
