"""Client for the Render licensing authority.

Only this module talks to Render. It sends the gateway's own header secret;
the user's entitlement token is forwarded so Render can verify its signature
and current database state. The gateway never possesses `LICENSE_SECRET`.

Tokens are never logged and never included in exception text.
"""

from __future__ import annotations

import base64
import json
from typing import Any

import httpx


class LicenseDenied(Exception):
    """An entitlement was rejected or the authority could not be reached."""

    def __init__(self, message: str, *, status_code: int = 403, code: str = "denied"):
        super().__init__(message)
        self.message = message
        self.status_code = status_code
        self.code = code

    @property
    def transient(self) -> bool:
        return self.code in {"licensing_unavailable", "licensing_error"}


def bearer_token(header: str | None) -> str | None:
    """Extract the credential from an ``Authorization: Bearer`` header."""
    if not header:
        return None
    parts = header.split(None, 1)
    if len(parts) != 2 or parts[0].lower() != "bearer":
        return None
    token = parts[1].strip()
    return token or None


def entitlement_device_hint(token: str) -> str | None:
    """Read the signed payload's device id as a lookup hint only.

    The signature is intentionally *not* verified here. Render remains the
    authority; this value is forwarded so Render can compare it with the
    signature-protected payload and the database row.
    """
    try:
        encoded = token.split(".", 1)[0]
        padded = encoded + "=" * (-len(encoded) % 4)
        payload = json.loads(base64.urlsafe_b64decode(padded))
    except Exception:  # noqa: BLE001 - malformed opaque input
        return None
    device = payload.get("device") if isinstance(payload, dict) else None
    if isinstance(device, str) and 0 < len(device) <= 128:
        return device
    return None


class LicensingClient:
    def __init__(
        self,
        base_url: str,
        secret: str,
        *,
        timeout: float = 10.0,
        client: httpx.AsyncClient | None = None,
    ):
        self.base_url = base_url.rstrip("/")
        self.secret = secret
        self._owns_client = client is None
        self._client = client or httpx.AsyncClient(
            timeout=httpx.Timeout(timeout),
            follow_redirects=False,
        )

    async def aclose(self) -> None:
        if self._owns_client:
            await self._client.aclose()

    async def _post(self, path: str, payload: dict[str, Any]) -> dict[str, Any]:
        try:
            response = await self._client.post(
                f"{self.base_url}{path}",
                json=payload,
                headers={"x-gateway-secret": self.secret},
            )
        except httpx.HTTPError as exc:
            raise LicenseDenied(
                "The licensing service is unreachable.",
                status_code=503,
                code="licensing_unavailable",
            ) from exc

        try:
            body = response.json()
        except ValueError:
            body = {}
        if not isinstance(body, dict):
            body = {}

        if response.status_code >= 400:
            message = (
                body.get("detail")
                if isinstance(body.get("detail"), str)
                else "The licensing service rejected this request."
            )
            code = (
                body.get("code")
                if isinstance(body.get("code"), str)
                else "licensing_error"
            )
            if response.status_code >= 500:
                raise LicenseDenied(
                    "The licensing service is temporarily unavailable.",
                    status_code=503,
                    code="licensing_unavailable",
                )
            raise LicenseDenied(
                message, status_code=response.status_code, code=code
            )
        return body

    async def validate(self, token: str, device_id: str) -> dict[str, Any]:
        return await self._post(
            "/api/v1/gateway/validate",
            {"token": token, "deviceId": device_id},
        )

    async def start(self, token: str, device_id: str, session_id: str) -> dict[str, Any]:
        return await self._post(
            "/api/v1/gateway/session/start",
            {"token": token, "deviceId": device_id, "sessionId": session_id},
        )

    async def heartbeat(
        self, token: str, device_id: str, session_id: str
    ) -> dict[str, Any]:
        return await self._post(
            "/api/v1/gateway/session/heartbeat",
            {"token": token, "deviceId": device_id, "sessionId": session_id},
        )

    async def end(self, token: str, device_id: str, session_id: str) -> dict[str, Any]:
        return await self._post(
            "/api/v1/gateway/session/end",
            {"token": token, "deviceId": device_id, "sessionId": session_id},
        )
