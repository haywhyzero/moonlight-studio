"""Moonlight JoyAI authentication and cloud-minute gateway.

The gateway runs beside the private JoyAI server on the GPU host. It is the
only public entry point: Cloudflare Tunnel terminates TLS and forwards to this
service, which authenticates the existing Moonlight device entitlement, asks
the Render licensing backend for authoritative state, enforces cloud-minute
allowances, and proxies the JoyAI WebSocket protocol transparently.
"""
