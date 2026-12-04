# Licensing security model

This document describes what the activation system protects, what it does
not, and the deployment checks that matter. It is deliberately blunt: a
local-first Windows app cannot be made tamper-proof against a determined
user, but casual code sharing, forged payments, and trivial under-reporting
can be stopped.

## Assets

- **Activation codes** (`ML-XXXX-XXXX-XXXX`) printed after payment.
- **Entitlement tokens**: HMAC-signed JSON bound to one installation id.
- **`license.json`**: the cached token, entitlement summary, device id, and
  last usage snapshot.
- **The license service** and its database (SQLite locally, remote libSQL/Turso
  in production).
- **Payment webhooks** and provider API credentials.

## Threats and current controls

| Threat | Control | Residual risk |
| --- | --- | --- |
| Guess an activation code | 12 symbols from a 32-character alphabet (≈60 bits) plus a persistent per-IP budget (`ACTIVATION_ATTEMPTS_PER_HOUR`). | A distributed attack can still try slowly; the budget is per IP, not global or per code. |
| Enumerate codes from error messages | Codes are looked up by HMAC hash; unknown/unpaid/revoked return different but generic messages. | The responses still reveal whether a code exists. Entropy and throttling make this impractical. |
| Point the app at a fake license server | Release builds ignore the saved server URL and pin `MOONLIGHT_LICENSE_URL`. Debug builds keep the override for local work. | A patched binary can change the constant or remove the check. |
| Turn licensing off in `settings.json` | `licenseEnforcementEnabledProvider` always returns `true` in release builds. | Same binary-patching limitation. |
| Forge an entitlement token | HMAC-SHA256 with `LICENSE_SECRET`, constant-time comparison, device binding, and an expiry check. | The app itself does not verify the token offline; it trusts the cached entitlement until a refresh corrects it. |
| Run mock payments in production | Startup refuses `PAYMENT_PROVIDER=mock` on an HTTPS origin unless `ALLOW_MOCK_PAYMENTS=1` is set deliberately. | A staging deployment can still opt in. |
| Sign tokens with the public default secret | Startup refuses the default `LICENSE_SECRET` on an HTTPS origin. | A non-HTTPS deployment is treated as development. |
| Mark an order paid with a forged webhook | Paystack HMAC-SHA512 and Flutterwave `verif-hash` are verified; amount, currency, provider, and order reference are checked. | Provider account compromise is out of scope. |
| Replay a payment webhook | Webhook event ids are stored; fulfilment is idempotent. | None material. |
| Spam checkout orders | Persistent per-IP checkout budget and a maximum email length. | Distributed spam can still fill the database slowly. |
| Abuse a leaked mock-payment link | `/mock/pay` requires the claim to belong to the referenced order. | Mock mode is development-only by definition. |
| Undo a support revocation | `deactivate` now refuses a `revoked` entitlement. Only `active` rows can become `removed`. | Fixed; covered by a regression test. |
| Under-report usage | The server clamps each report and charges the larger of the reported seconds and the wall-clock gap since that device's last heartbeat. | A modified client can stop sending heartbeats while it keeps running locally. |
| Share one activation across many PCs | Each activation consumes a device slot; the plan's `max_devices` is enforced inside `BEGIN IMMEDIATE`. | Copying the whole `license.json` clones the device id, so both machines look identical to the server. See below. |
| Spoof a client IP to bypass throttling | `TRUST_PROXY_HEADERS` defaults off. When enabled, only the first `X-Forwarded-For` entry or `CF-Connecting-IP` is used. | Enable it **only** behind a proxy that overwrites those headers. |
| SQL injection | Every query is parameterized. | None known. |
| Leak the receipt link | Claims are 256-bit random values, stored hashed, and pages send `Referrer-Policy: no-referrer`. | Access logs and browser history still contain the claim. Do not log query strings in production. |

## The honest limitations

### A copied license file looks like the same device

The device id is a random installation id stored in `license.json`, not a
hardware fingerprint. Copying the whole file to another PC reproduces the id,
so the server sees one device. Usage is still pooled, and the daily limit is
still shared, but the device cap does not stop this.

Options, in increasing cost:

1. **Support response**: on a report, revoke the suspicious entitlements and
   ask the customer to reactivate. This is what the current tooling supports.
2. **Hardware binding**: derive the id from a stable machine identifier or a
   TPM-backed key. This raises the bar but creates replacement/VM support
   problems and is still spoofable in a patched binary.
3. **Attestation**: a cloud component that requires a platform-signed
   statement. Real DRM, but it conflicts with the local-first, offline-
   tolerant design.

The current design intentionally chooses (1). Document the expectation that a
subscription is for the buyer's devices, and revoke on credible reports.

### Offline entitlement editing

`license.json` is user-readable. A user can edit the cached expiry or daily
hours. The app refreshes at launch and whenever Settings → Account refreshes;
a successful refresh replaces the edited values with the server's truth. If
the machine stays offline, the edit survives until the offline grace window
(`offlineGraceDays`, default 7 days) is exceeded — and a determined user can
edit the last-synced timestamp too.

A future improvement is to sign the cached entitlement with a key the app can
verify offline (for example Ed25519 with an embedded public key). That would
not stop a patched binary, but it would stop file editing. It is not
implemented yet.

### Usage is client-metered

The desktop app reports its own studio seconds. The server now cross-checks
the wall-clock gap between heartbeats, so reporting `0` does not help while
the client keeps checking in. A tampered client can simply stop reporting and
keep running. The only complete fix is to make the paid work happen
server-side (cloud GPU minutes) or to add binary integrity/attestation.
Local inference cannot be metered remotely.

### The token is opaque to the app

`license.json` stores the signed token, but the app does not verify its
signature locally; it relies on the entitlement summary returned with it. The
token's signature matters when talking to the server (`refresh`, `usage`,
`deactivate`), which re-derives the plan, expiry, and device from the
database. Editing only the summary therefore cannot extend access online.

## Deployment checklist

- [ ] HTTPS origin in `PUBLIC_BASE_URL`.
- [ ] Random `LICENSE_SECRET`; never the repository default.
- [ ] Real payment provider with keys; `ALLOW_MOCK_PAYMENTS` unset.
- [ ] Webhook URLs configured in the provider dashboard.
- [ ] `TRUST_PROXY_HEADERS=1` only behind a proxy you control.
- [ ] Access logs do not store query strings (claims appear in URLs).
- [ ] Database is durable: either `TURSO_DATABASE_URL` is set on an ephemeral
      host, or `MOONLIGHT_DB_PATH` is on a real persistent volume.
- [ ] Backups are tested by restoring into a staging database.
- [ ] `TURSO_AUTH_TOKEN` is stored only as a server secret, never in the
      desktop app or repository.
- [ ] Keep `LICENSE_SECRET` and `CODE_PEPPER` stable forever; rotating either
      invalidates every issued token and code.
- [ ] `/api/docs` is disabled automatically on HTTPS.
- [ ] Security headers present (`X-Frame-Options`, CSP, HSTS).
- [ ] One live transaction and one activation verified end to end.

## Incident runbook

**A code leaked publicly**

1. Find its orders and entitlements with `server.admin list-orders`.
2. Revoke each active entitlement with `server.admin revoke`.
3. Issue a replacement through the payment provider or `create-code`.

**`LICENSE_SECRET` leaked**

1. Generate a new secret and deploy it.
2. Accept that existing tokens and codes stop working; issue replacements.
3. Rotate payment provider keys if they may also be exposed.

**Chargeback or refund**

1. Revoke the entitlement. Revocation is final and the client cannot undo it.
2. Keep the order record for accounting; there is no automated refund state
   yet.

**Suspected license-file copying**

1. Compare refresh/usage timestamps and device names for the code.
2. Revoke the entitlements involved and ask the customer to reactivate the
   devices they actually own.
