# Moonlight Studio — Security Audit

- Date: 2026-12-05
- Mode: read-only static review (no files were modified, no exploits executed)
- Scope: `server/`, `gateway/`, `app/`, `python/`, `native/`, `installer/`, `ops/`, `scripts/`, repo/config/dependencies
- Result: **0 Critical · 2 High · 13 Medium · 15 Low/Info**

Findings are ordered by practical exploitability. Each item lists the code path, a concrete exploit, and the fix. Ownership tags at the end are for splitting work between the cloud, server, app, and ops agents.

## Executive summary

The trust boundary is inconsistent. The website signs and verifies licences, but the client trusts its own cached entitlement and the random `deviceId` it supplies. Cloud usage is metered from heartbeats, but the gap between the last heartbeat and socket close is never charged. Studio hours are metered from client-reported events, and a repeated `eventId` stops the server from charging while still refreshing the activity timestamp.

The highest business impact is therefore **free/unlimited studio and cloud usage**, followed by **seat-limit bypass by copying `license.json`**. The payment and production guards are solid only when `PUBLIC_BASE_URL` is exactly `https://…`; a non-HTTPS or case-variant deployment silently enables the default signing secret and mock payments.

## High

### H1 — Cloud GPU seconds between the last heartbeat and socket close are never billed

- Location: `server/service.py:1249-1258` (`end_cloud_session`), `server/service.py:812-855` (reaper)
- Exploit: Open `/ws`, stream for 25 seconds, close before the 30-second heartbeat fires. `reserved_seconds` is `0`, and `_commit_cloud_seconds` returns early, so the session is free. Repeating this gives unlimited GPU time. Every normal session also gets its final partial interval free.
- Fix: On end and reap, compute `elapsed = min(max(0, now - last_seen), MAX_USAGE_DELTA_SECONDS)` and commit `reserved + elapsed`. Never return early on a zero reservation. Add a test for a session that closes before the first heartbeat.

### H2 — Studio usage is client-controlled; duplicate `eventId` disables charging

- Location: `server/service.py:722-755`; client `app/lib/features/licensing/license_providers.dart:276-313`
- Exploit: A modified client sends every tick with the same `eventId`. The row exists, the `usage_daily` increment is skipped, but `last_usage_at` is still refreshed (`:751`), so the server-measured gap is also discarded. Studio hours never grow. The client can also simply not call `/api/v1/usage`; no server-side session gate stops rendering.
- Additional detail: `event_id.strip()[:96]` makes any IDs sharing the first 96 characters collide.
- Fix: Always bill the server-measured elapsed time; dedupe only the client-reported `seconds`. Key events on `(entitlement_id, event_id)` and reject over-length IDs. Make `eventId` a server-issued per-session sequence. Enforce the quota in an authoritative session endpoint and return `402` when exhausted.

**Attack chain:** H1 + H2 + M1 = one paid code, unlimited seats, unlimited studio hours, free cloud GPU.

## Medium

### M1 — Device binding is a copyable random string

- Location: `app/lib/features/licensing/license_models.dart:14-18`, `license_store.dart:74-96`; server check `server/service.py:1282-1295`; slots `:533-548`
- Exploit: Copy `license.json` (token + `deviceId`) to unlimited PCs. The server only compares the claimed `deviceId`, so every copy is the same device and `max_devices` is bypassed. If a valid `(code, deviceId)` pair is known, the server reissues a token for that device with no proof of possession.
- Fix: Hardware/TPM-backed install identity, or a server-issued machine key stored in DPAPI/Keychain; challenge/response for reissue; detect clones server-side; per-code activation throttle.

### M2 — Client-side entitlement is trusted without signature verification

- Location: `app/lib/features/licensing/license_providers.dart:83-108`, `license_models.dart:110`, `license_store.dart:46-59`
- Exploit: `license.json` is plaintext JSON. Set `entitlement.status` to `active` and a far-future expiry; `_initialState` reports `LicensePhase.active` with no signature check, unlocking paid local features offline.
- Fix: Sign entitlement payloads (Ed25519/HMAC with an embedded public key) and verify before use. Treat cached entitlement as untrusted until a successful `/usage` refresh. Refuse unsigned or corrupt records.

### M3 — Private Buds plans are purchasable from public `/checkout`

- Location: `server/app.py:195-207` (page gate), `:237-260` (`/checkout` accepts any `PLANS` id), `server/service.py:152-162`
- Exploit: POST `/checkout` with `plan_id=bud_month&term=single_use` without the `/buds` token. The private catalogue is purchasable without the gate.
- Fix: Reject `plan.is_single_use` in `/checkout` unless the request carries the buds token, or expose a separate token-gated Buds checkout route.

### M4 — Production safety is keyed only to the `PUBLIC_BASE_URL` scheme

- Location: `server/config.py:104-110`, `:133-146`, `:21`
- Exploit: Deploy with `PUBLIC_BASE_URL=http://…` (or `HTTPS://…`, which fails the case-sensitive check) → `is_production` is false. Startup then accepts the default `LICENSE_SECRET`, allows `PAYMENT_PROVIDER=mock`, omits HSTS, and sets the `buds_token` cookie without `Secure`. An attacker can order, use `/mock/pay`, mark it paid, and receive a free activation code.
- Fix: Explicit `ENVIRONMENT=production` flag; fail closed unless HTTPS and non-default secrets; normalize scheme case; permit mock only in a named staging environment.

### M5 — Zero or missing payment amount bypasses the underpayment check

- Location: `server/service.py:276-281`; `server/payments.py:81-89`, `:156-164`, `:256-264`
- Exploit: `if verification.amount_kobo and verification.amount_kobo < order["amount_kobo"]` does nothing when the response amount is `0`. The mock adapter returns `0`, and real adapters coerce missing fields to `0`. A success response therefore fulfils a paid order for free.
- Fix: Require `amount_kobo > 0` and `amount_kobo >= order["amount_kobo"]`, plus a non-empty currency. Exempt only an explicit mock path.

### M6 — Gateway forwards arbitrary WebSocket commands; no plan-tier caps

- Location: `gateway/app.py:463-487`; client builds `start` in `app/lib/infrastructure/joyai/joyai_frame_processor.dart:107-134`; server validates only `cloudAllowed`/minutes `server/service.py:926-952`
- Exploit: A 720p Starter buyer sends `{"type":"start","width":7680,"height":4320,"fps":120}` directly to `/ws` → VRAM/GPU exhaustion and tier bypass. Unknown frame types are forwarded.
- Fix: Parse and allowlist WS message types in the gateway; clamp `start` to the `maxWidth/maxHeight/maxFps` returned by the authority.

### M7 — Rate limits are bypassable via spoofable proxy headers

- Location: `server/app.py:517-533`; `server/render.yaml:29-30` (`TRUST_PROXY_HEADERS=1` always)
- Exploit: Send a different `X-Forwarded-For` per request (the first entry is used) or `CF-Connecting-IP` when XFF is absent. Rotate it to bypass the 20/hour activation and 30/hour checkout limits → code brute-force, order spam, DB growth. Direct requests to the Render origin bypass Cloudflare entirely.
- Fix: Trust only explicit proxy CIDRs; use the rightmost untrusted hop; accept `CF-Connecting-IP` only when the origin is Cloudflare-only; keep the origin unreachable directly.

### M8 — Blocking provider calls in async handlers; unauthenticated callback triggers outbound requests

- Location: `server/app.py:303-333`, `:335-371`, `:237-260`; `server/payments.py:130-151`
- Exploit: Flood `GET /payment/callback?reference=x` (or a pending-claim `/checkout/success`). Each request runs synchronous `requests.get` with a 20 s timeout inside an `async def`, blocking the event loop and stalling every page/API. No reference validation or rate limit occurs before the outbound call.
- Fix: Validate reference format and that it matches an order before any network call; rate-limit callbacks; use a threadpool or async httpx; bound concurrency.

### M9 — Unbounded webhook body read before signature verification

- Location: `server/app.py:480-512`
- Exploit: POST a very large body to `/webhooks/paystack` or `/webhooks/flutterwave`; `body = await request.body()` fully buffers it before HMAC validation → memory/CPU exhaustion or OOM.
- Fix: Enforce a Content-Length/stream cap (e.g. 64 KB) before reading; reject oversized bodies.

### M10 — Activation code and claim leak through URL, logs, and caches

- Location: `server/app.py:226-229`, `:303-333`, `:335-371`; `server/templates/success.html:24-28`; headers `:122-137`
- Exploit: `claim` is a bearer secret that renders the activation code at `/checkout/success?claim=…`. It is carried in the payment callback URL and browser history; uvicorn/proxy logs commonly record query strings. No `Cache-Control: no-store`; claims never expire. Anyone with log/cache access can open the URL and get the code forever. The buds secret is also carried in `?token=`.
- Fix: `Cache-Control: no-store` on success/mock/buds, redact query strings in logs, shorten/expire claims, use a one-time cookie/session, strip the claim after first render.

### M11 — Gateway pre-auth amplification

- Location: `gateway/app.py:242-320`
- Exploit: Every `/health` and `/ws` with a parseable bearer triggers a Render HTTPS `/validate` call. Flood bogus tokens to exhaust the gateway and the licensing authority. No per-IP/global cap.
- Fix: Rate-limit per client IP/device, cache negatives briefly, cap concurrent pre-auth handshakes.

### M12 — Local worker WebSockets accept any origin and unauthenticated commands

- Location: `python/workers/{liveportrait,wav2lip,musetalk,beatrice,motion,voice,faceswap,meanvc2}_worker/main.py` (`websockets.serve(..., "127.0.0.1", port)`), `python/common/protocol/frames.py`
- Exploit: Any web page the user visits can open `ws://127.0.0.1:<port>`, send `init`/`prepare`/`shutdown`/binary frames, and supply arbitrary `imagePath` or model configs → worker hijack, GPU/model-reload DoS, local image read through processed output.
- Fix: Per-launch random bearer token shared with the client; validate `Origin`; reject non-loopback; whitelist `imagePath` under the app's model/media directories.

### M13 — `torch.load` on unpinned downloads permits code execution

- Location: `python/workers/wav2lip_worker/main.py:75`, `wav2lip/inference.py:162`, `liveportrait/src/utils/helper.py:128,153`, `musetalk/.../unet.py:44`, `scripts/setup/download_musetalk_weights.py:34-104`
- Exploit: MuseTalk/LivePortrait weights come from unpinned Hugging Face repos, Google Drive, and `download.pytorch.org`, without checksum verification. A compromised repo or poisoned mirror yields a pickle that executes code when `torch.load` runs. User-supplied model files are equally unsafe.
- Fix: `torch.load(..., weights_only=True)`/safetensors, pin SHA-256 and HF revision commits, reject mismatches.

### M14 — Releases are unsigned by default; self-signed fallback uses a public password

- Location: `installer/build-installer.ps1:178-208,258`, `installer/moonlight-studio.iss:51,56-59`, `installer/create-self-signed-cert.ps1:22`
- Exploit: Default builds produce an unsigned `.exe`; the installer runs elevated (`PrivilegesRequired=admin`) and registers a DLL with `regsvr32`. A tampered installer or `moonlight-vcam.dll` runs elevated with no Authenticode verification. Self-signed builds use the known password `moonlight-dev`.
- Fix: Make CA-backed signing mandatory for releases; fail the build otherwise; never ship self-signed artifacts; remove the default password; verify signatures before registration.

### M15 — Expiry trusts the user's clock and configurable offline grace

- Location: `app/lib/features/licensing/license_providers.dart:214-263`, `app/lib/app/settings/app_settings.dart:551-595`, `license_models.dart:65`
- Exploit: Set the clock back or set `offlineGraceDays` to a huge value in `settings.json` → cached entitlement stays active indefinitely offline; the cached token is not signature-verified.
- Fix: Verify token signature/payload in-app, clamp grace to a server-signed not-after, use a monotonic/attested time source.

### M16 — Elevated vendor installers are not signature-verified; one VB-CABLE path skips checksum

- Location: `app/lib/features/models/model_installer.dart:479-495`; `app/assets/models/catalog.json:448-451`; `app/lib/features/licensing/requirements_service.dart:648-661`
- Exploit: A tampered catalog/HF/GitHub/vendor download executes arbitrary code as admin via UAC `RunAs`, bypassing ExecutionPolicy. The requirements path skips even the catalog SHA-256. (The normal catalog download path does verify 64-char hashes.)
- Fix: Require `Get-AuthenticodeSignature` publisher verification for vendored executables; add the catalog SHA-256 check to the requirements script; use only the verified catalog path.

### M17 — Plaintext OpenSSH private key in the working tree

- Location: `moonlight-joyai:1-7` (ignored at `.gitignore:55`, never tracked)
- Exploit: Any folder copy, backup, or zip leaks the unencrypted Ed25519 private key → host SSH access (likely the GPU/tunnel host). The public key sits beside it.
- Fix: Move to a secret store, add a passphrase, restrict permissions (`chmod 600`), exclude it from backups, rotate if it ever left the machine.

### M18 — Root bootstrap installs an unpinned `cloudflared` binary

- Location: `ops/bootstrap_joyai.sh:76-81`
- Exploit: `releases/latest/download/cloudflared-linux-amd64` is downloaded and executed as root with no checksum/signature. A compromised release, DNS/CDN MITM, or mirror yields a root backdoor on the GPU host holding tunnel credentials and models.
- Fix: Pin the version and verify SHA-256/GPG before install; prefer a signed package repo.

## Low / Info

| Severity | Finding | Location | Fix |
|---|---|---|---|
| Low | `/buds` token compared non-constant-time, 30-day static cookie, `?token=` exposure | `server/app.py:195-221` | `hmac.compare_digest`, hashed session cookie, one-time token |
| Low | Public health discloses storage/provider readiness | `server/app.py:463-473` | Return only `{"status":"ok"}` |
| Low | Activation error oracle (`unknown_code`, `unpaid_code`, `device_limit`) | `server/service.py:418-431`, `:497-548` | Generic failures, per-code throttle, uniform timing |
| Low | Paystack reference interpolated into outbound URL | `server/payments.py:145-149` | Validate `^ml_[0-9a-f]{32}$`, encode, reject unknown references |
| Low | Buyer emails, webhook payloads, provider errors logged/returned | `server/email_service.py:208-274`, `server/service.py:330-347`, `server/app.py:157-172` | Redact PII, store minimal webhook data, generic provider errors |
| Low | Outdated/unpinned dependencies: Pillow 10.2.0, python-multipart ≥0.0.9, torch 1.1.0, TensorFlow 2.12.0, unpinned deepface/gdown/huggingface_hub | `gateway/requirements.txt`, `server/requirements.txt`, `python/requirements/*.txt`, `requirements_all.txt` | Pin + hashes; Pillow ≥10.3, python-multipart ≥0.0.18; drop old torch/Wav2Lip; `pip-audit` |
| Low | Biometric/output samples tracked (`female_reference.wav`, `testPic*.png`, `.pt`/`.pkl`); `.gitignore` misses `*.pt/*.pkl/*.wav` | repo root, `app/assets/models/meanvc2/wavlm_large_cfg.pt` | Synthetic fixtures, extend `.gitignore`, `git filter-repo` if sensitive |
| Low | Cloudflare account ID/email in working tree | `.wrangler/cache/wrangler-account.json` (untracked/ignored) | Delete, keep outside backups |
| Low | Signing password passed on command line; default `moonlight-dev`; signing optional | `installer/sign-file.ps1:69`, `installer/build-installer.ps1:186,253-258` | Cert-store signing, prompt/secret store, mandatory in release CI |
| Low | No CI security gates; actions not SHA-pinned | `server/.github/workflows/keep_alive.yml` | gitleaks, pip-audit, Dependabot, pinned action SHAs |
| Low | Admin CLI has no auth/audit; prints codes and buyer emails | `server/admin.py:66-130` | `--yes` for destructive ops, audit log, mask emails |
| Low | User-configurable plaintext `http://` JoyAI endpoint leaks bearer token/frames | `app/lib/domain/models/joyai_config.dart:207-213`, `joyai_transport.dart:62-70` | Allow `http` only for loopback |
| Low | Unauthenticated localhost MJPEG stream exposes camera/avatar feed | `app/lib/infrastructure/virtual_camera/mjpeg_server.dart:22-23` | Per-session token query, Origin check, bind only while streaming |
| Low | Shared-memory camera mapping is readable/writable by same-user processes | `native/moonlight-vcam/src/vcam_shared.h:25` | Restrictive DACL, nonce/handshake header, per-session naming |
| Info | Docs exposed on non-HTTPS deployments; mock verifier accepts any reference | `server/app.py:93-95`, `server/payments.py:81-89` | Disable docs publicly; keep mock strictly dev-only |
| Info | Root repo ignores `server/`; it is versioned in its own nested repo | `.gitignore:53` | Consider consolidating repos so the trust boundary is reviewed with the site |

## What held up

- No SQL injection: user data is parameterized; only internal `PRAGMA table_info({table})` is interpolated.
- No Jinja template injection, no path traversal, no zip-slip (archive extraction guards output paths), no CORS wildcard, no open redirect.
- Token format has no `alg` field, so no algorithm confusion; HMAC comparison is constant-time.
- CSP/HSTS/X-Frame-Options present; docs disabled in production; no inline styles/scripts.
- Gateway requires a non-empty secret at startup; bearer auth on WS; JoyAI bound to loopback; per-session/device limits; licensing revalidation.
- Installer `regsvr32` paths are quoted; normal model catalogue downloads verify SHA-256.
- No real secrets are tracked in either repo; root `.env` is empty and ignored; the SSH key and `server/.env` are untracked/ignored.

## Fix order

### P0 — revenue and entitlement integrity (cloud + server)

1. **H1** bill the final cloud interval on end/reap (`service.py:1249`, `:812`); add a no-heartbeat test.
2. **H2** stop `eventId` replay from suppressing charges; bill server elapsed; server-issued session IDs; `402` on exhaustion.
3. **M4** explicit production flag and fail-closed startup on default secret/mock/HSTS; normalize scheme.
4. **M5** reject zero/missing payment amounts.
5. **M3** token-gate Buds checkout or reject `is_single_use` on public `/checkout`.

### P1 — licensing and client trust (app + server)

6. **M1** hardware/TPM-bound device identity, challenge/response reissue, clone detection.
7. **M2 / M15** signed entitlements, verify before use, signed not-after, clamp offline grace.
8. **M7** correct proxy trust and rightmost-hop client IP.
9. **M10** `no-store` on claim/code pages, log redaction, expiring one-time claims.

### P2 — gateway and local surface

10. **M6** allowlist WS frames and clamp `start` to plan caps.
11. **M11** gateway pre-auth rate limits and negative caching.
12. **M8 / M9** async-safe provider calls, reference validation, bounded webhook bodies.
13. **M12** authenticated worker sockets with Origin checks and path allowlists.
14. **M13** `weights_only`/safetensors + pinned hashes for all model downloads.

### P3 — distribution, ops, hygiene

15. **M14 / M16** mandatory Authenticode signing and verified vendor installs; no default PFX password.
16. **M17 / M18** move the SSH key to a secret store; pin and verify `cloudflared`.
17. **Low items**: dependency pinning and upgrades, `.gitignore` coverage and sample purge, CI scanning, health/config minimization, `buds` token hardening, logging redaction, MJPEG/shared-memory hardening, admin CLI audit.

## Suggested ownership split

| Area | Findings | Owner |
|---|---|---|
| Cloud usage accounting, heartbeats, session lifecycle | H1, H2 (server side), M6 | Cloud implementation agent |
| Checkout, payments, production config, claims | M3, M4, M5, M8, M9, M10, M7 | Website/server agent |
| Client licensing, device identity, offline grace | M1, M2, M15, H2 (client side) | Desktop app agent |
| Gateway | M6, M11 | Gateway/cloud agent |
| Installer, model downloads, vendor execution | M13, M14, M16, M18 | Installer/ops agent |
| Local workers, camera/mic surface | M12, MJPEG/shared-memory lows | Desktop/app agent |
| Repo, secrets, dependencies, CI | M17, dependency/biometric/CI lows | Ops agent |

## Verification checklist after fixes

- Cloud: session closed before first heartbeat is billed; reaper bills elapsed; repeated `eventId` cannot reduce charge; daily reset still works; 30/60/120 min limits hold at the gateway.
- Licensing: edited `license.json` does not activate; copied `license.json` on a second machine is rejected/limited; reissue requires proof.
- Payments: zero/missing amount rejected; private Buds plan cannot be bought without the token; non-HTTPS/default-secret deployment refuses to start.
- Gateway: 8K/120fps `start` rejected or clamped; bogus-token flood is throttled.
- Ops: private key out of the working tree; `cloudflared` checksum pinned; release binaries signed; dependencies audited.
