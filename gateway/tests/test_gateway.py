"""Gateway tests. Run from the repository root:

    .\\.venv\\Scripts\\python.exe -m unittest discover -s gateway/tests
"""

from __future__ import annotations

import asyncio
import base64
import json
import tempfile
import time
import unittest
from dataclasses import replace
from pathlib import Path
from typing import Any

from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

try:
    from gateway.app import create_app
    from gateway.config import GatewaySettings
    from gateway.licensing import LicenseDenied
except ModuleNotFoundError:  # pragma: no cover - direct gateway dir execution
    from app import create_app
    from config import GatewaySettings
    from licensing import LicenseDenied


def hint_token(device: str, *, signature: str = "not-checked-here") -> str:
    payload = json.dumps({"device": device, "sub": "entitlement-1"}).encode()
    encoded = base64.urlsafe_b64encode(payload).rstrip(b"=").decode()
    return f"{encoded}.{signature}"


class FakeLicensing:
    def __init__(self) -> None:
        self.validate_result: dict[str, Any] = {
            "ok": True,
            "deviceId": "device-a",
            "planId": "creator",
            "planName": "Creator",
            "cloudAllowed": True,
            "limitSeconds": 3600,
            "usedSeconds": 0,
            "reservedSeconds": 0,
            "remainingSeconds": 3600,
            "period": "2026-11",
        }
        self.validate_error: LicenseDenied | None = None
        self.start_error: LicenseDenied | None = None
        self.start_result: dict[str, Any] = {"active": True, "sessionId": "s"}
        self.calls: list[tuple[str, str]] = []
        self.validations = 0

    async def validate(self, token: str, device_id: str) -> dict[str, Any]:
        self.validations += 1
        self.calls.append(("validate", device_id))
        if self.validate_error is not None:
            raise self.validate_error
        return dict(self.validate_result)

    async def start(self, token: str, device_id: str, session_id: str) -> dict[str, Any]:
        self.calls.append(("start", session_id))
        if self.start_error is not None:
            raise self.start_error
        return dict(self.start_result)

    async def heartbeat(
        self, token: str, device_id: str, session_id: str
    ) -> dict[str, Any]:
        self.calls.append(("heartbeat", session_id))
        return {"active": True, "exhausted": False}

    async def end(self, token: str, device_id: str, session_id: str) -> dict[str, Any]:
        self.calls.append(("end", session_id))
        return {"active": False}

    async def aclose(self) -> None:
        return None


_END = object()


class FakeUpstream:
    def __init__(self, initial: list[Any] | None = None) -> None:
        self.sent: list[Any] = []
        self.closed = False
        self._queue: asyncio.Queue[Any] = asyncio.Queue()
        for message in initial or []:
            self._queue.put_nowait(message)

    def __aiter__(self) -> "FakeUpstream":
        return self

    async def __anext__(self) -> Any:
        message = await self._queue.get()
        if message is _END:
            raise StopAsyncIteration
        return message

    async def send(self, message: Any) -> None:
        self.sent.append(message)

    async def close(self) -> None:
        if not self.closed:
            self.closed = True
            self._queue.put_nowait(_END)


class GatewayTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.settings = GatewaySettings(
            licensing_url="https://licensing.test",
            gateway_secret="test-gateway-secret",
            heartbeat_seconds=60,
            validation_cache_seconds=15,
            max_sessions=8,
            max_sessions_per_device=1,
        )
        self.licensing = FakeLicensing()
        self.upstreams: list[FakeUpstream] = []
        self.upstream_error: Exception | None = None
        self.health_result: dict[str, Any] = {"ok": True, "runtime_loaded": True}
        self.health_error: Exception | None = None

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _upstream_connect(self):
        async def connect() -> FakeUpstream:
            if self.upstream_error is not None:
                raise self.upstream_error
            upstream = FakeUpstream(
                [json.dumps({"type": "queue_position", "position": 0})]
            )
            self.upstreams.append(upstream)
            return upstream

        return connect

    def _health_check(self):
        async def check() -> dict[str, Any]:
            if self.health_error is not None:
                raise self.health_error
            return dict(self.health_result)

        return check

    def _app(self, settings: GatewaySettings | None = None):
        return create_app(
            settings or self.settings,
            licensing=self.licensing,
            upstream_connect=self._upstream_connect(),
            health_check=self._health_check(),
        )

    def _client(self, settings: GatewaySettings | None = None) -> TestClient:
        return TestClient(self._app(settings))

    def _headers(self, device: str = "device-a") -> dict[str, str]:
        return {"Authorization": f"Bearer {hint_token(device)}"}

    # --------------------------------------------------------------- health
    def test_health_requires_a_bearer_entitlement(self) -> None:
        client = self._client()
        missing = client.get("/health")
        self.assertEqual(missing.status_code, 401)
        self.assertEqual(missing.json()["code"], "missing_token")

        malformed = client.get("/health", headers={"Authorization": "Bearer junk"})
        self.assertEqual(malformed.status_code, 401)
        self.assertEqual(malformed.json()["code"], "invalid_token")

    def test_health_reports_authenticated_state_and_readiness(self) -> None:
        client = self._client()
        response = client.get("/health", headers=self._headers())
        self.assertEqual(response.status_code, 200, response.text)
        body = response.json()
        self.assertTrue(body["ok"])
        self.assertTrue(body["gateway"]["authenticated"])
        self.assertEqual(body["gateway"]["planId"], "creator")
        self.assertEqual(body["gateway"]["cloud"]["remainingSeconds"], 3600)

    def test_health_rejects_starter_and_exhausted_allowance(self) -> None:
        self.licensing.validate_result["cloudAllowed"] = False
        starter = self._client().get("/health", headers=self._headers())
        self.assertEqual(starter.status_code, 403)
        self.assertEqual(starter.json()["code"], "cloud_not_included")

        self.licensing.validate_result["cloudAllowed"] = True
        self.licensing.validate_result["remainingSeconds"] = 0
        exhausted = self._client().get("/health", headers=self._headers())
        self.assertEqual(exhausted.status_code, 402)
        self.assertEqual(exhausted.json()["code"], "cloud_exhausted")

    def test_health_surfaces_licensing_and_upstream_failures(self) -> None:
        self.licensing.validate_error = LicenseDenied(
            "This subscription has been revoked.", status_code=403, code="revoked"
        )
        revoked = self._client().get("/health", headers=self._headers())
        self.assertEqual(revoked.status_code, 403)
        self.assertEqual(revoked.json()["code"], "revoked")

        self.licensing.validate_error = None
        self.health_error = RuntimeError("connection refused")
        unavailable = self._client().get("/health", headers=self._headers())
        self.assertEqual(unavailable.status_code, 503)
        self.assertEqual(unavailable.json()["code"], "upstream_unavailable")

    def test_health_uses_a_short_validation_cache(self) -> None:
        client = self._client()
        self.assertEqual(client.get("/health", headers=self._headers()).status_code, 200)
        self.assertEqual(client.get("/health", headers=self._headers()).status_code, 200)
        self.assertEqual(self.licensing.validations, 1)

    # ----------------------------------------------------------- websocket
    def test_websocket_rejects_missing_and_invalid_credentials(self) -> None:
        client = self._client()
        with self.assertRaises(WebSocketDisconnect) as missing:
            with client.websocket_connect("/ws"):
                pass
        self.assertEqual(missing.exception.code, 4401)

        with self.assertRaises(WebSocketDisconnect) as malformed:
            with client.websocket_connect(
                "/ws", headers={"Authorization": "Bearer nonsense"}
            ):
                pass
        self.assertEqual(malformed.exception.code, 4401)

    def test_websocket_rejects_revoked_starter_and_exhausted(self) -> None:
        self.licensing.validate_error = LicenseDenied(
            "This subscription has been revoked.", status_code=403, code="revoked"
        )
        with self.assertRaises(WebSocketDisconnect) as revoked:
            with self._client().websocket_connect("/ws", headers=self._headers()):
                pass
        self.assertEqual(revoked.exception.code, 4403)

        self.licensing.validate_error = None
        self.licensing.validate_result["cloudAllowed"] = False
        with self.assertRaises(WebSocketDisconnect) as starter:
            with self._client().websocket_connect("/ws", headers=self._headers()):
                pass
        self.assertEqual(starter.exception.code, 4403)

        self.licensing.validate_result["cloudAllowed"] = True
        self.licensing.validate_result["remainingSeconds"] = 0
        with self.assertRaises(WebSocketDisconnect) as exhausted:
            with self._client().websocket_connect("/ws", headers=self._headers()):
                pass
        self.assertEqual(exhausted.exception.code, 4402)

    def test_websocket_requires_a_successful_cloud_session_start(self) -> None:
        self.licensing.start_error = LicenseDenied(
            "Cloud GPU minutes are exhausted.", status_code=402, code="cloud_exhausted"
        )
        with self.assertRaises(WebSocketDisconnect) as denied:
            with self._client().websocket_connect("/ws", headers=self._headers()):
                pass
        self.assertEqual(denied.exception.code, 4402)
        self.assertTrue(self.upstreams and self.upstreams[0].closed)
        self.assertNotIn("end", [name for name, _ in self.licensing.calls])

    def test_websocket_forwards_text_and_binary_in_order(self) -> None:
        client = self._client()
        with client.websocket_connect("/ws", headers=self._headers()) as ws:
            greeting = ws.receive_json()
            self.assertEqual(greeting["type"], "queue_position")
            ws.send_json({"type": "start", "width": 640, "height": 360})
            ws.send_bytes(b"\xff\xd8frame")

        deadline = time.monotonic() + 2
        while time.monotonic() < deadline and not any(
            name == "end" for name, _ in self.licensing.calls
        ):
            time.sleep(0.01)

        upstream = self.upstreams[0]
        self.assertEqual(len(upstream.sent), 2)
        self.assertEqual(json.loads(upstream.sent[0])["type"], "start")
        self.assertEqual(upstream.sent[1], b"\xff\xd8frame")
        self.assertIn("start", [name for name, _ in self.licensing.calls])
        self.assertIn("end", [name for name, _ in self.licensing.calls])
        self.assertTrue(upstream.closed)

    def test_websocket_handles_an_unavailable_upstream_without_charging(self) -> None:
        self.upstream_error = ConnectionError("no JoyAI")
        with self.assertRaises(WebSocketDisconnect) as unavailable:
            with self._client().websocket_connect("/ws", headers=self._headers()):
                pass
        self.assertEqual(unavailable.exception.code, 1011)
        self.assertNotIn("start", [name for name, _ in self.licensing.calls])

    def test_websocket_enforces_one_session_per_device(self) -> None:
        client = self._client()
        with client.websocket_connect("/ws", headers=self._headers()) as first:
            first.receive_json()
            with self.assertRaises(WebSocketDisconnect) as limited:
                with client.websocket_connect("/ws", headers=self._headers()):
                    pass
            self.assertEqual(limited.exception.code, 4429)


    # ------------------------------------------------- M6 / M11 regressions
    def test_websocket_forwards_every_protocol_control_type(self) -> None:
        """Every client->server type in docs/joyai-integration.md must pass."""
        client = self._client()
        with client.websocket_connect("/ws", headers=self._headers()) as ws:
            ws.receive_json()
            ws.send_json({"type": "start", "width": 840, "height": 480, "fps": 24})
            ws.send_json({"type": "frame_meta", "session_id": "s", "seq": 1})
            ws.send_json({"type": "ack", "session_id": "s", "recv": 1})
            ws.send_json({"type": "ping", "session_id": "s", "t": 1})
            ws.send_json({"type": "stop", "session_id": "s"})

        deadline = time.monotonic() + 2
        while time.monotonic() < deadline and not any(
            name == "end" for name, _ in self.licensing.calls
        ):
            time.sleep(0.01)

        types = [
            json.loads(text)["type"]
            for text in self.upstreams[0].sent
            if isinstance(text, str)
        ]
        self.assertEqual(types, ["start", "frame_meta", "ack", "ping", "stop"])

    def test_websocket_clamps_start_to_the_configured_ceiling(self) -> None:
        settings = replace(
            self.settings,
            max_start_width=1280,
            max_start_height=720,
            max_start_fps=30,
        )
        client = self._client(settings)
        with client.websocket_connect("/ws", headers=self._headers()) as ws:
            ws.receive_json()
            ws.send_json(
                {
                    "type": "start",
                    "width": 7680,
                    "height": 4320,
                    "fps": 120,
                    "prompt": "keep me",
                }
            )

        deadline = time.monotonic() + 2
        while time.monotonic() < deadline and not any(
            name == "end" for name, _ in self.licensing.calls
        ):
            time.sleep(0.01)

        start = json.loads(self.upstreams[0].sent[0])
        self.assertEqual(
            (start["width"], start["height"], start["fps"]), (1280, 720, 30)
        )
        self.assertEqual(start["prompt"], "keep me")

    def test_websocket_rejects_unknown_control_types(self) -> None:
        client = self._client()
        with self.assertRaises(WebSocketDisconnect) as rejected:
            with client.websocket_connect("/ws", headers=self._headers()) as ws:
                ws.receive_json()
                ws.send_json({"type": "load", "path": "/etc/shadow"})
                # Force the server to process the frame and close.
                ws.receive_json()
        self.assertEqual(rejected.exception.code, 4400)
        self.assertFalse(self.upstreams[0].sent)

    def test_health_rate_limits_distinct_tokens_per_client(self) -> None:
        """A flood of distinct bogus tokens is throttled per client.

        Repeated calls with one token are absorbed by the validation cache,
        so the limiter has to be exercised with separate tokens.
        """
        settings = replace(self.settings, preauth_rate_per_minute=2)
        client = self._client(settings)
        first = client.get("/health", headers=self._headers("device-1"))
        self.assertEqual(first.status_code, 200)
        second = client.get("/health", headers=self._headers("device-2"))
        self.assertEqual(second.status_code, 200)
        limited = client.get("/health", headers=self._headers("device-3"))
        self.assertEqual(limited.status_code, 429)
        self.assertEqual(limited.json()["code"], "rate_limited")

    def test_health_cache_absorbs_repeats_without_spending_quota(self) -> None:
        settings = replace(self.settings, preauth_rate_per_minute=1)
        client = self._client(settings)
        for _ in range(5):
            response = client.get("/health", headers=self._headers())
            self.assertEqual(response.status_code, 200)

if __name__ == "__main__":
    unittest.main()
