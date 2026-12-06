"""Per-launch bearer authentication for local worker WebSockets (M12).

Workers listen on 127.0.0.1, but any web page a user visits can also open
`ws://127.0.0.1:<port>` from the browser. Two guards close that hole:

* The client must present `Authorization: Bearer <token>` where the token is
  the per-launch value passed through `MOONLIGHT_WORKER_TOKEN` by the app
  (WorkerManager generates it per process start).
* Requests carrying an `Origin` header are rejected outright: browsers
  always send it, the Dart IPC client never does.

If `MOONLIGHT_WORKER_TOKEN` is unset the worker runs unauthenticated, which
is intended for manual development only (`python main.py --port 8801`).
"""

from __future__ import annotations

import hmac
import os
from typing import Any, Awaitable, Callable

TOKEN_ENV = "MOONLIGHT_WORKER_TOKEN"
POLICY = "1008"  # close code meaning "policy violation"


def _headers(websocket: Any):
    """Request headers across websockets legacy and asyncio implementations."""
    legacy = getattr(websocket, "request_headers", None)
    if legacy is not None:
        return legacy
    request = getattr(websocket, "request", None)
    if request is not None:
        headers = getattr(request, "headers", None)
        if headers is not None:
            return headers
    return {}


def authorized(websocket: Any) -> bool:
    expected = os.environ.get(TOKEN_ENV, "").strip()
    if not expected:
        # Development mode: no token configured, allow loopback use.
        return True
    if _headers(websocket).get("Origin"):
        return False
    presented = _headers(websocket).get("Authorization", "")
    scheme, _, secret = presented.partition(" ")
    if scheme.lower() != "bearer" or not secret:
        return False
    return hmac.compare_digest(secret.strip(), expected)


def guard(
    handler: Callable[..., Awaitable[None]],
) -> Callable[..., Awaitable[None]]:
    """Wrap a worker handler so unauthorized connections are closed."""

    async def wrapped(websocket: Any, *args: Any) -> None:
        if not authorized(websocket):
            try:
                await websocket.close(code=int(POLICY), reason="unauthorized")
            except Exception:  # noqa: BLE001 - peer may already be gone
                pass
            return
        await handler(websocket, *args)

    return wrapped