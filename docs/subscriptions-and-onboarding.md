# Subscriptions, onboarding, and daily limits

This document describes the paid-access flow that now ships with Moonlight
Studio: the website and license API in `server/`, the desktop onboarding
dialogs, pricing, device policy, and the daily usage limit.

The earlier planning notes in
[cloud-hybrid-and-subscriptions.md](./cloud-hybrid-and-subscriptions.md)
remain useful for cloud GPU design. This file is the operational reference for
the code that exists today.

For the threat model — what can and cannot be enforced against a modified
client — see [licensing-security.md](./licensing-security.md). Website setup
lives in [`server/README.md`](../server/README.md).

## Pricing

Prices are configured once as a monthly amount in `server/plans.py` and stored
in kobo. Longer terms apply the configured discount and are rounded to whole
naira.

| Plan | Monthly | 6 months (−15%) | 12 months (−25%) | Daily studio time | Devices | Output | Cloud minutes |
|---|---:|---:|---:|---:|---:|---|---:|
| Starter | ₦150,000 | ₦765,000 | ₦1,350,000 | 2 h | 1 | 720p / 24 fps | 0 |
| Creator | ₦300,000 | ₦1,530,000 | ₦2,700,000 | 4 h | 2 | 1080p / 30 fps | 60 |
| Studio | ₦600,000 | ₦3,060,000 | ₦5,400,000 | 8 h | 3 | 1080p / 60 fps | 240 |

Creator is marked as the recommended plan on the website. The same catalogue
is served by `GET /api/plans`, so the app, website, and tests cannot drift
apart.

## Device policy

A subscription code is not a single-device code. It is a subscription for the
plan's device count:

- The first device to activate starts the term. Its `starts_at`/`expires_at`
  window is copied to every later device on the same code, so adding a second
  machine weeks later does not reset or extend the term.
- Each device gets its own entitlement row and signed token. A token is bound
  to the random installation id in `license.json`, not to hardware.
- Activation is rejected with HTTP `409` and code `device_limit` when the plan
  is already active on its maximum number of devices.
- Re-entering the same code on an already-activated device returns that
  device's entitlement; it is a harmless retry.
- **Remove this device** in Settings → Account calls `/api/v1/deactivate`. The
  device is marked `removed` and its slot becomes free immediately, so a
  replacement computer can activate. The old token is rejected on refresh.
  The same machine can re-enter the code later while a slot is free; a device
  revoked by support stays revoked.
- Support can revoke any entitlement with
  `python -m server.admin revoke --entitlement-id ...`. Support revocation is
  final for that device, unlike a user's "Remove this device".

The device id is intentionally a random installation id. It identifies an app
installation during support and activation, but it is not an anti-cheat
hardware fingerprint.

## Daily usage limit

Usage is pooled **per subscription code**, not per device. Three Studio
devices share one 8-hour daily allowance; they cannot each get 8 hours.

- The app reports elapsed studio time every 60 seconds while the studio is
  running, plus a final partial report when the session stops.
- Each report carries an event id built from the device id and timestamp. The
  server records event ids in `usage_events`, so a retried request cannot
  double-count.
- The server rejects or clamps deltas above `MAX_USAGE_DELTA_SECONDS`
  (default 300 seconds) per request. It also charges the larger of the
  reported seconds and the wall-clock gap since that device's last heartbeat,
  so a client that reports `0` still accrues time while it checks in.
- The day key is the UTC date. The counter resets at **00:00 UTC**, which is
  01:00 in Nigeria (WAT) while the offset stays at +1.
- `/api/v1/usage` returns the shared `usedSeconds`, `limitSeconds`, and
  `remainingSeconds`. The app caches that snapshot so the account panel and
  Studio gate remain useful when briefly offline.
- When the shared pool is exhausted, the app stops an active session and
  explains that the limit resets at 00:00 UTC. Starting a new session is
  blocked with the same explanation.

Usage is attributed to the code, so removing and re-adding a device does not
reset the day's counter.

## App onboarding

`StartupGate` wraps the app shell and runs once per installation:

1. **One-time setup** (`RequirementsDialog`). It detects FFmpeg, the Python
   worker environment (`.venv` plus `websockets`/`numpy`), and the VB-CABLE
   sound device. Installation opens a visible PowerShell window for winget or
   the vendor download page; nothing is downloaded silently. The dialog
   re-checks automatically and can be reopened later from
   Settings → Account.
2. **Activation** (`SubscriptionDialog`). The user pastes the
   `ML-XXXX-XXXX-XXXX` code from checkout. Activation binds the subscription
   to this installation and starts the term.
3. The shell opens even if activation is skipped. Settings and requirements
   stay available, but Start Studio is blocked until an entitlement is active.

Completion is stored in `license.json`; changing `settings.json` does not
repeat onboarding. The splash duration and the `showOnboarding` flag are
separate so tests never open a modal.

### Settings → Account

The Account section shows:

- plan, term, expiry, and the status pill (active, expired, revoked, etc.);
- devices used / allowed;
- the shared daily usage bar and reset explanation;
- Refresh, Change code, and Remove this device;
- Install missing pieces / Re-check for prerequisites;
- the activation server URL under Advanced, plus the device id and
  `license.json` path for support.

The server URL defaults to `MOONLIGHT_LICENSE_URL` at build time and falls
back to `http://127.0.0.1:8787`. Set it to the public HTTPS origin for a
release build. The studio gate enforces activation, expiry, and the daily
pool. Capture resolution and frame rate are clamped to the plan at Start:
Settings can hold a higher preference, but a Starter session opens at
720p/24 and Creator at 1080p/30. Cloud GPU minutes are returned in the
entitlement but are not metered by the local pipeline yet.

## Running the service locally

From the repository root:

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r server\requirements.txt
$env:PYTHONPATH = (Get-Location).Path
$env:PAYMENT_PROVIDER = "mock"
.\.venv\Scripts\python.exe -m uvicorn server.app:app --port 8787
```

Open `http://127.0.0.1:8787` for the site, `/pricing` for plans, and
`/activate` for the activation guide. With `PAYMENT_PROVIDER=mock`, checkout
opens a test-payment page and then shows the code. The mock adapter must never
be used for real sales.

Useful operator commands:

```powershell
python -m server.admin init-db
python -m server.admin create-code --plan creator --term yearly --email buyer@example.com
python -m server.admin list-orders
python -m server.admin show-code --reference ml_...
python -m server.admin revoke --entitlement-id ...
```

`create-code` records the order as paid and prints its deterministic code.
`show-code` re-derives the same code from the order, so a code never needs to
be stored in plaintext.

## Payment providers

`PAYMENT_PROVIDER` accepts `mock`, `paystack`, or `flutterwave`.

### Paystack

```dotenv
PAYMENT_PROVIDER=paystack
PUBLIC_BASE_URL=https://studio.example.com
PAYSTACK_SECRET_KEY=sk_live_...
PAYSTACK_CURRENCY=NGN
LICENSE_SECRET=replace-with-a-long-random-secret
```

- Checkout initializes a transaction and redirects to Paystack.
- `/payment/callback` verifies the reference with the Paystack API before
  fulfilling the order.
- `/webhooks/paystack` verifies the signature, records the event id, and marks
  the order paid. Fulfilment is idempotent.

### Flutterwave

```dotenv
PAYMENT_PROVIDER=flutterwave
PUBLIC_BASE_URL=https://studio.example.com
FLUTTERWAVE_SECRET_KEY=FLWSECK-...
FLUTTERWAVE_SECRET_HASH=your-dashboard-webhook-hash
FLUTTERWAVE_CURRENCY=NGN
LICENSE_SECRET=replace-with-a-long-random-secret
```

- Checkout creates a Standard payment and redirects to Flutterwave.
- `/payment/callback` verifies the transaction.
- `/webhooks/flutterwave` validates the `verif-hash` header before fulfilment.

The browser redirect alone never grants a code. A code is created only after
the provider API or a signed webhook confirms the amount and currency.

## Configuration

| Variable | Purpose | Default |
|---|---|---|
| `MOONLIGHT_DB_PATH` | Local SQLite file; ignored when Turso is configured | `server/data/moonlight.sqlite3` |
| `TURSO_DATABASE_URL` | Remote libSQL/Turso URL for durable storage | empty |
| `TURSO_AUTH_TOKEN` | Turso database token | empty |
| `PUBLIC_BASE_URL` | Public origin used in callbacks | `http://127.0.0.1:8787` |
| `WEBSITE_URL` | Link used by the app/site | `PUBLIC_BASE_URL` |
| `DOWNLOAD_URL` | Windows installer URL; empty hides download buttons | empty |
| `PAYMENT_PROVIDER` | `mock`, `paystack`, `flutterwave` | `mock` |
| `LICENSE_SECRET` | Signs entitlement tokens and derives code hashes | dev placeholder |
| `CODE_PEPPER` | Optional separate pepper for code hashes | `LICENSE_SECRET:code` |
| `ACTIVATION_ATTEMPTS_PER_HOUR` | Persistent per-IP activation limit | `20` |
| `CHECKOUT_ATTEMPTS_PER_HOUR` | Persistent per-IP order-creation limit | `30` |
| `MAX_USAGE_DELTA_SECONDS` | Largest accepted usage report | `300` |
| `TRUST_PROXY_HEADERS` | Use forwarded client IPs behind a trusted proxy | `0` |
| `ALLOW_MOCK_PAYMENTS` | Permit mock payments on an HTTPS origin (staging only) | `0` |

`LICENSE_SECRET` and `CODE_PEPPER` must be set once before the first paid
order and then kept stable. Rotating them invalidates outstanding codes and
tokens. An HTTPS origin refuses to start with the development secret or with
the mock payment provider unless `ALLOW_MOCK_PAYMENTS=1`.

## API summary

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/api/plans` | Plan catalogue and term prices |
| `POST` | `/api/v1/activate` | Bind a code to a device, return entitlement + usage |
| `POST` | `/api/v1/refresh` | Re-validate a device token and return current usage |
| `POST` | `/api/v1/usage` | Idempotently add studio seconds to the shared pool |
| `POST` | `/api/v1/deactivate` | Revoke this device and free its slot |
| `GET` | `/api/v1/health` | Service and payment readiness |
| `POST` | `/webhooks/paystack` | Signed Paystack fulfilment |
| `POST` | `/webhooks/flutterwave` | Signed Flutterwave fulfilment |

Activation is rate-limited per client IP. All money is integer kobo/naira;
the website and API use the same rounding.

## Tests

```powershell
# Server
$env:PYTHONPATH = (Get-Location).Path
.\.venv\Scripts\python.exe -m unittest discover -s server/tests

# App
cd app
flutter analyze
flutter test
```

The server tests cover deterministic codes, duplicate redemption, amount
mismatches, webhook idempotency, multi-device activation, the `device_limit`
error, shared usage across devices, deactivation freeing a slot, re-adding a
removed device, and expiry. The app tests cover entitlement/usage parsing,
device counts, the Start Studio gate, and the shell with onboarding disabled.

## Deployment checklist

1. Set a strong, stable `LICENSE_SECRET`; never ship the dev value.
2. Set `PUBLIC_BASE_URL` to the public HTTPS origin and put the service behind
   TLS. Configure `TRUST_PROXY_HEADERS=1` only behind a trusted proxy.
3. Choose the live payment provider and configure its secret key (and
   Flutterwave secret hash). Register the webhook URLs in the provider
   dashboard.
4. Publish the Windows build and set `DOWNLOAD_URL`; without it, download
   buttons stay hidden and `/download/windows` returns 404.
5. Build the app with
   `--dart-define=MOONLIGHT_LICENSE_URL=https://studio.example.com`.
   Release builds ignore the editable server URL in Settings → Account.
6. Back up `server/data/moonlight.sqlite3` or move to a managed database
   before taking real orders. SQLite is adequate for a small premium
   customer count but is a single-host file.
7. Keep `PAYMENT_PROVIDER=mock` out of production. It marks orders paid
   without money, and an HTTPS origin refuses to start with it unless
   `ALLOW_MOCK_PAYMENTS=1` is set deliberately.
8. Set a random `LICENSE_SECRET`; an HTTPS origin refuses the default.
9. Verify one real low-value purchase end to end, then refund it, before
   announcing the store.

## Known limitations

- Client-side enforcement cannot be made tamper-proof. The signed entitlement,
  expiry, and shared usage are checked by the server, but the desktop app
  ultimately decides to start local capture. Release builds pin the server URL
  and always enforce the subscription; a patched binary is still possible.
  Cloud sessions must enforce the entitlement again at the media gateway when
  that service exists.
- Device identity is an installation id, not a hardware fingerprint, so a user
  who copies `license.json` to another machine looks like the same device.
  Usage stays pooled and the offline grace still applies, but the device cap
  is not hardware DRM. See `docs/licensing-security.md`.
- The daily pool is shared by code, which is the correct multi-device model,
  but it also means a support replacement keeps the day's usage.
- Live Paystack/Flutterwave checkout has not been exercised with production
  keys and a public HTTPS callback in this repository.
- `DOWNLOAD_URL` is empty until a Windows installer is published.
- The studio enforces activation, expiry, daily time, and the plan's capture
  resolution/FPS ceiling. Cloud GPU minutes are returned to the app but not
  metered locally; the cloud worker has to enforce them.
