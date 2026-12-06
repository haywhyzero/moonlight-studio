"""FastAPI gateway: entitlement auth, cloud-minute accounting, JoyAI proxy.

Public surface (Cloudflare Tunnel -> this service):

    GET  /health   authenticated readiness probe, never starts a GPU session
    WS   /ws       authenticated JoyAI WebSocket proxy

JoyAI stays on loopback. Its `/load`, `/debug`, and administrative endpoints
are never routed here.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import threading
import time
import uuid
from contextlib import asynccontextmanager
from typing import Any, Awaitable, Callable

import httpx
import websockets
from fastapi import FastAPI, Request, WebSocket
from fastapi.responses import JSONResponse

from .config import GatewaySettings, load_settings
from .licensing import (
    LicenseDenied,
    LicensingClient,
    bearer_token,
    entitlement_device_hint,
)

logger = logging.getLogger("joyai_gateway")

HealthCheck = Callable[[], Awaitable[dict[str, Any]]]
UpstreamConnect = Callable[[], Awaitable[Any]]

_UPSTREAM_UNAVAILABLE = "JoyAI is not reachable on this host."


class MessageTooLarge(Exception):
    pass


class ProtocolViolation(Exception):
    pass


# Control-plane message types the JoyAI protocol actually uses (M6).
# Video payload rides as binary frames; anything else is rejected.
_ALLOWED_WS_TEXT_TYPES = frozenset({"start", "frame_meta", "ack", "ping"})


def _clamp_int(value: Any, ceiling: int) -> int:
    if isinstance(value, bool):
        return ceiling
    try:
        number = int(value)
    except (TypeError, ValueError):
        return ceiling
    return max(1, min(number, ceiling))


def _gate_text_frame(text: str, settings: GatewaySettings) -> str:
    """Allowlist control messages and clamp ``start`` resolution (M6)."""
    try:
        payload = json.loads(text)
    except ValueError as exc:
        raise ProtocolViolation("Control frame is not valid JSON.") from exc
    if not isinstance(payload, dict):
        raise ProtocolViolation("Control frame must be a JSON object.")
    kind = payload.get("type")
    if not isinstance(kind, str) or kind not in _ALLOWED_WS_TEXT_TYPES:
        raise ProtocolViolation("Unknown control message type.")
    if kind == "start":
        # Clamp only fields the client actually sent; missing keys stay
        # absent so upstream applies its own defaults.
        for key, ceiling in (
            ("width", settings.max_start_width),
            ("height", settings.max_start_height),
            ("fps", settings.max_start_fps),
        ):
            if key in payload:
                payload[key] = _clamp_int(payload[key], ceiling)
    return json.dumps(payload)


def _peer_key(headers: Any, client: Any) -> str:
    """Stable rate-limit key for one client connection (M11)."""
    forwarded = headers.get("cf-connecting-ip")
    if forwarded:
        return forwarded.strip()[:64] or "unknown"
    host = getattr(client, "host", None)
    return (host or "unknown")[:64]


class ValidationCache:
    """Short-lived cache for the read-only /health check.

    WebSocket sessions never consult it: every start and heartbeat validates
    against the licensing authority so revocation and exhaustion take effect
    during a live session.
    """

    def __init__(self, ttl_seconds: float):
        self.ttl = max(0.0, ttl_seconds)
        self._items: dict[str, tuple[float, dict[str, Any]]] = {}

    @staticmethod
    def _key(token: str) -> str:
        return hashlib.sha256(token.encode("utf-8")).hexdigest()

    def get(self, token: str) -> dict[str, Any] | None:
        if self.ttl <= 0:
            return None
        entry = self._items.get(self._key(token))
        if entry is None:
            return None
        expires_at, value = entry
        if expires_at < time.monotonic():
            self._items.pop(self._key(token), None)
            return None
        return value

    def put(self, token: str, value: dict[str, Any]) -> None:
        if self.ttl <= 0:
            return
        if len(self._items) > 512:
            self._items.clear()
        self._items[self._key(token)] = (time.monotonic() + self.ttl, value)

    def pop(self, token: str) -> None:
        self._items.pop(self._key(token), None)


class SessionBudget:
    """Process-local guard against runaway concurrent GPU sessions."""

    def __init__(self, settings: GatewaySettings):
        self.max_sessions = settings.max_sessions
        self.max_per_device = settings.max_sessions_per_device
        self._lock = threading.Lock()
        self._total = 0
        self._by_device: dict[str, int] = {}

    def try_acquire(self, device_id: str) -> bool:
        with self._lock:
            if self._total >= self.max_sessions:
                return False
            if self._by_device.get(device_id, 0) >= self.max_per_device:
                return False
            self._total += 1
            self._by_device[device_id] = self._by_device.get(device_id, 0) + 1
            return True

    def release(self, device_id: str) -> None:
        with self._lock:
            self._total = max(0, self._total - 1)
            current = self._by_device.get(device_id, 0)
            if current <= 1:
                self._by_device.pop(device_id, None)
            else:
                self._by_device[device_id] = current - 1


class PreauthGuard:
    """Rate limit and concurrency cap for pre-auth licensing calls (M11).

    Every /health and /ws handshake with a parseable bearer triggers an
    outbound call to the licensing authority. Flooding bogus tokens must not
    turn the gateway into a reflector, so each client key gets a sliding
    one-minute budget and the process caps concurrent validations.
    """

    def __init__(self, per_minute: int, max_concurrent: int):
        self._per_minute = max(1, per_minute)
        self._semaphore = asyncio.Semaphore(max(1, max_concurrent))
        self._hits: dict[str, list[float]] = {}

    def allow(self, key: str) -> bool:
        now = time.monotonic()
        window = [t for t in self._hits.get(key, ()) if now - t < 60.0]
        if len(window) >= self._per_minute:
            self._hits[key] = window
            return False
        window.append(now)
        self._hits[key] = window
        if len(self._hits) > 4096:
            self._hits.clear()
        return True

    def concurrency(self) -> asyncio.Semaphore:
        return self._semaphore


class DenyCache:
    """Brief negative cache so bogus tokens are not re-validated (M11)."""

    def __init__(self, ttl_seconds: float):
        self.ttl = max(0.0, ttl_seconds)
        self._items: dict[str, tuple[float, int, str, str]] = {}

    @staticmethod
    def _key(token: str) -> str:
        return hashlib.sha256(token.encode("utf-8")).hexdigest()

    def get(self, token: str) -> tuple[int, str, str] | None:
        if self.ttl <= 0:
            return None
        entry = self._items.get(self._key(token))
        if entry is None:
            return None
        expires_at, status_code, code, message = entry
        if expires_at < time.monotonic():
            self._items.pop(self._key(token), None)
            return None
        return status_code, code, message

    def put(self, token: str, status_code: int, code: str, message: str) -> None:
        if self.ttl <= 0:
            return
        if len(self._items) > 512:
            self._items.clear()
        self._items[self._key(token)] = (
            time.monotonic() + self.ttl,
            status_code,
            code,
            message,
        )


def _error(status_code: int, code: str, message: str) -> JSONResponse:
    return JSONResponse(
        {"detail": message, "code": code}, status_code=status_code
    )


def _ws_close_code_from_status(status_code: int) -> int:
    if status_code == 401:
        return 4401
    if status_code == 402:
        return 4402
    if status_code in {403, 404}:
        return 4403
    if status_code == 409:
        return 4409
    if status_code == 429:
        return 4429
    if status_code >= 500:
        return 1013
    return 4400


def _ws_close_code(error: LicenseDenied) -> int:
    return _ws_close_code_from_status(error.status_code)


def _require_entitlement(header: str | None) -> tuple[str, str]:
    token = bearer_token(header)
    if not token:
        raise LicenseDenied(
            "A bearer entitlement is required.",
            status_code=401,
            code="missing_token",
        )
    device = entitlement_device_hint(token)
    if not device:
        raise LicenseDenied(
            "Malformed entitlement token.",
            status_code=401,
            code="invalid_token",
        )
    return token, device


async def _safe_close(websocket: WebSocket, code: int, reason: str) -> None:
    try:
        await websocket.close(code=code, reason=reason[:120])
    except Exception:  # noqa: BLE001 - the peer may already be gone
        pass


async def _safe_close_upstream(upstream: Any) -> None:
    try:
        await upstream.close()
    except Exception:  # noqa: BLE001
        pass


def _make_health_check(settings: GatewaySettings) -> HealthCheck:
    async def check() -> dict[str, Any]:
        async with httpx.AsyncClient(
            timeout=httpx.Timeout(settings.http_timeout_seconds),
            follow_redirects=False,
        ) as client:
            response = await client.get(settings.joyai_health_url)
        if response.status_code != 200:
            raise RuntimeError(f"JoyAI /health returned {response.status_code}.")
        body = response.json()
        if not isinstance(body, dict):
            raise RuntimeError("JoyAI /health did not return a JSON object.")
        return body

    return check


def _make_upstream_connect(settings: GatewaySettings) -> UpstreamConnect:
    async def connect() -> Any:
        return await websockets.connect(
            settings.joyai_ws_url,
            open_timeout=settings.connect_timeout_seconds,
            close_timeout=settings.upstream_close_timeout_seconds,
            max_size=settings.max_message_bytes,
            max_queue=16,
            ping_interval=20,
            ping_timeout=20,
        )

    return connect


def create_app(
    settings: GatewaySettings | None = None,
    *,
    licensing: Any | None = None,
    upstream_connect: UpstreamConnect | None = None,
    health_check: HealthCheck | None = None,
) -> FastAPI:
    settings = settings or load_settings()
    settings.validate_for_startup()

    if licensing is None:
        licensing = LicensingClient(
            settings.licensing_url,
            settings.gateway_secret,
            timeout=settings.http_timeout_seconds,
        )
    upstream_connect = upstream_connect or _make_upstream_connect(settings)
    health_check = health_check or _make_health_check(settings)

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        yield
        close = getattr(licensing, "aclose", None)
        if close is not None:
            try:
                await close()
            except Exception:  # noqa: BLE001
                pass

    app = FastAPI(
        title="Moonlight JoyAI Gateway",
        version="1.0.0",
        docs_url=None,
        redoc_url=None,
        lifespan=lifespan,
    )
    cache = ValidationCache(settings.validation_cache_seconds)
    budget = SessionBudget(settings)
    preauth = PreauthGuard(
        settings.preauth_rate_per_minute, settings.max_concurrent_validates
    )
    denies = DenyCache(min(settings.validation_cache_seconds, 15.0))

    async def validate(token: str, device: str) -> dict[str, Any]:
        return await licensing.validate(token, device)

    @app.get("/health")
    async def health(request: Request):
        try:
            token, device = _require_entitlement(
                request.headers.get("authorization")
            )
        except LicenseDenied as exc:
            return _error(exc.status_code, exc.code, exc.message)

        identity = cache.get(token)
        if identity is None:
            denied = denies.get(token)
            if denied is not None:
                return _error(denied[0], denied[1], denied[2])
            if not preauth.allow(_peer_key(request.headers, request.client)):
                return _error(
                    429, "rate_limited", "Too many validation attempts; slow down."
                )
            try:
                async with preauth.concurrency():
                    identity = await validate(token, device)
            except LicenseDenied as exc:
                denies.put(token, exc.status_code, exc.code, exc.message)
                return _error(exc.status_code, exc.code, exc.message)
            cache.put(token, identity)

        if not identity.get("cloudAllowed"):
            return _error(
                403,
                "cloud_not_included",
                "This plan does not include cloud GPU minutes.",
            )
        if int(identity.get("remainingSeconds", 0)) <= 0:
            return _error(
                402,
                "cloud_exhausted",
                "Cloud GPU minutes are exhausted for this billing period.",
            )

        try:
            upstream = await health_check()
        except Exception:  # noqa: BLE001 - any upstream failure is a 503 here
            return _error(503, "upstream_unavailable", _UPSTREAM_UNAVAILABLE)

        payload = dict(upstream)
        payload["gateway"] = {
            "status": "ok",
            "authenticated": True,
            "planId": identity.get("planId"),
            "planName": identity.get("planName"),
            "cloud": {
                "period": identity.get("period"),
                "limitSeconds": identity.get("limitSeconds"),
                "usedSeconds": identity.get("usedSeconds"),
                "reservedSeconds": identity.get("reservedSeconds"),
                "remainingSeconds": identity.get("remainingSeconds"),
            },
        }
        return JSONResponse(payload)

    @app.websocket("/ws")
    async def websocket_proxy(websocket: WebSocket):
        try:
            token, hint = _require_entitlement(
                websocket.headers.get("authorization")
            )
        except LicenseDenied as exc:
            await _safe_close(websocket, _ws_close_code(exc), exc.message)
            return

        cached_denial = denies.get(token)
        if cached_denial is not None:
            await _safe_close(
                websocket,
                _ws_close_code_from_status(cached_denial[0]),
                cached_denial[2],
            )
            return
        if not preauth.allow(_peer_key(websocket.headers, websocket.client)):
            await _safe_close(
                websocket, 4429, "Too many validation attempts; slow down."
            )
            return
        try:
            async with preauth.concurrency():
                identity = await validate(token, hint)
        except LicenseDenied as exc:
            denies.put(token, exc.status_code, exc.code, exc.message)
            logger.info("ws validate rejected code=%s", exc.code)
            await _safe_close(websocket, _ws_close_code(exc), exc.message)
            return

        device = str(identity.get("deviceId") or hint)
        if not identity.get("cloudAllowed"):
            await _safe_close(
                websocket, 4403, "This plan does not include cloud GPU minutes."
            )
            return
        if int(identity.get("remainingSeconds", 0)) <= 0:
            await _safe_close(
                websocket,
                4402,
                "Cloud GPU minutes are exhausted for this billing period.",
            )
            return

        if not budget.try_acquire(device):
            await _safe_close(
                websocket, 4429, "Too many concurrent cloud sessions."
            )
            return

        session_id = uuid.uuid4().hex
        started = False
        upstream: Any | None = None
        try:
            try:
                upstream = await upstream_connect()
            except Exception:  # noqa: BLE001
                logger.warning("upstream connect failed session=%s", session_id)
                await _safe_close(websocket, 1011, _UPSTREAM_UNAVAILABLE)
                return

            try:
                started_state = await licensing.start(token, device, session_id)
            except LicenseDenied as exc:
                logger.info(
                    "ws start rejected code=%s device=%s", exc.code, device
                )
                await _safe_close(websocket, _ws_close_code(exc), exc.message)
                return
            if not started_state.get("active", True):
                await _safe_close(
                    websocket, 4402, "Cloud GPU minutes are exhausted."
                )
                return
            started = True

            try:
                await websocket.accept()
            except Exception:  # noqa: BLE001 - client vanished during setup
                return

            logger.info(
                "cloud session open session=%s device=%s plan=%s",
                session_id,
                device,
                identity.get("planId"),
            )
            code, reason = await _run_session(
                websocket,
                upstream,
                token=token,
                device=device,
                session_id=session_id,
                settings=settings,
                licensing=licensing,
            )
            logger.info(
                "cloud session close session=%s code=%s reason=%s",
                session_id,
                code,
                reason,
            )
        finally:
            budget.release(device)
            cache.pop(token)
            if upstream is not None:
                await _safe_close_upstream(upstream)
            if started:
                try:
                    await licensing.end(token, device, session_id)
                except LicenseDenied as exc:
                    # The licensing backend reaps stale sessions and commits
                    # only already-reserved seconds, so this cannot leak
                    # unbounded allowance or an upstream GPU session.
                    logger.warning(
                        "cloud session end failed session=%s code=%s",
                        session_id,
                        exc.code,
                    )
                except Exception:  # noqa: BLE001
                    logger.warning(
                        "cloud session end failed session=%s", session_id
                    )

    return app


async def _run_session(
    websocket: WebSocket,
    upstream: Any,
    *,
    token: str,
    device: str,
    session_id: str,
    settings: GatewaySettings,
    licensing: Any,
) -> tuple[int, str]:
    stop = asyncio.Event()
    outcome: dict[str, Any] = {"code": 1000, "reason": "Session ended."}

    async def heartbeat() -> None:
        failures = 0
        while not stop.is_set():
            try:
                await asyncio.wait_for(
                    stop.wait(), timeout=settings.heartbeat_seconds
                )
                return
            except asyncio.TimeoutError:
                pass
            if stop.is_set():
                return
            try:
                state = await licensing.heartbeat(token, device, session_id)
            except LicenseDenied as exc:
                failures += 1
                if exc.transient and failures < settings.heartbeat_failure_limit:
                    continue
                outcome["code"] = _ws_close_code(exc)
                outcome["reason"] = exc.message
                await _safe_close(websocket, outcome["code"], outcome["reason"])
                await _safe_close_upstream(upstream)
                return
            except Exception:  # noqa: BLE001
                failures += 1
                if failures < settings.heartbeat_failure_limit:
                    continue
                outcome["code"] = 1013
                outcome["reason"] = "Lost contact with the licensing service."
                await _safe_close(websocket, outcome["code"], outcome["reason"])
                await _safe_close_upstream(upstream)
                return
            failures = 0
            if not state.get("active", True) or state.get("exhausted"):
                outcome["code"] = 4402
                outcome["reason"] = state.get("reason") or "Cloud GPU minutes exhausted."
                await _safe_close(websocket, outcome["code"], outcome["reason"])
                await _safe_close_upstream(upstream)
                return

    async def client_to_upstream() -> None:
        while True:
            message = await websocket.receive()
            if message["type"] == "websocket.disconnect":
                return
            text = message.get("text")
            data = message.get("bytes")
            if text is not None:
                if len(text.encode("utf-8")) > settings.max_message_bytes:
                    raise MessageTooLarge("Text frame exceeds the limit.")
                await upstream.send(_gate_text_frame(text, settings))
            elif data is not None:
                if len(data) > settings.max_message_bytes:
                    raise MessageTooLarge("Binary frame exceeds the limit.")
                await upstream.send(data)

    async def upstream_to_client() -> None:
        async for message in upstream:
            if isinstance(message, (bytes, bytearray, memoryview)):
                raw = bytes(message)
                if len(raw) > settings.max_message_bytes:
                    raise MessageTooLarge("Upstream frame exceeds the limit.")
                await websocket.send_bytes(raw)
            else:
                await websocket.send_text(str(message))

    tasks = {
        "heartbeat": asyncio.create_task(heartbeat()),
        "client": asyncio.create_task(client_to_upstream()),
        "upstream": asyncio.create_task(upstream_to_client()),
    }
    try:
        done, pending = await asyncio.wait(
            tasks.values(), return_when=asyncio.FIRST_COMPLETED
        )
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
        for name, task in tasks.items():
            if task in pending or task.cancelled():
                continue
            error = task.exception()
            if error is None:
                continue
            # A terminal heartbeat outcome (exhausted, revoked, licensing
            # lost) is the authoritative close reason. Closing the upstream
            # causes the pump tasks to fail with a connection error, and that
            # side effect must not overwrite the real reason.
            if outcome["code"] != 1000:
                continue
            if isinstance(error, MessageTooLarge):
                outcome["code"] = 4409
                outcome["reason"] = str(error)
            elif isinstance(error, ProtocolViolation):
                outcome["code"] = 4400
                outcome["reason"] = str(error)
            else:
                outcome["code"] = 1011
                outcome["reason"] = "Cloud session connection failed."
            logger.info("ws pump failed side=%s error=%s", name, type(error).__name__)
    finally:
        stop.set()
        for task in tasks.values():
            if not task.done():
                task.cancel()
        await asyncio.gather(*tasks.values(), return_exceptions=True)

    if outcome["code"] != 1000:
        await _safe_close(websocket, outcome["code"], outcome["reason"])
    else:
        await _safe_close(websocket, 1000, "Session closed.")
    return int(outcome["code"]), str(outcome["reason"])
