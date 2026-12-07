# Moonlight / JoyAI pod runbook

Everything below lives on the persistent volume (`/root`) that Lium backs up.

## Restore point status

**Current backup: `d3c1ec89-79e3-49c9-8217-ff50db7dbb2b`** ("pre-delete
2026-12-07 (retry)", FULL, 63.7 GB, 77,193 files) — taken from pod
`6977bdb3` (Stockholm) just before deletion. It contains the full rebuild:
conda env, JoyAI code, SageAttention + joyomni_ops builds, all weights,
detectors, compile cache, tunnel token, and gateway.env. **Use it soon and
verify restorability before deleting anything** — the previous backup expired
after ~3 days despite a 30-day expectation, and Lium refuses restores from
non-completed backups. When the next pod runs, set a backup configuration with
an explicit retention (`POST /api/backup-configs`) instead of relying on the
default 2-day window.

Old backup `d574092c-f4cb-4b6f-9cde-5c36f11756ec` ("pre-teardown 2026-12-04")
**expired and is unrecoverable**.

## Current pod (rebuild, 2026-12-07)

| Field | Value |
|---|---|
| Pod ID | `6977bdb3-047c-4437-989e-930b889d874f` |
| Node | Stockholm, Sweden — `62731358-2bbf-40d6-ab0a-23a77d951e43` |
| GPU / RAM | 1x RTX 5090 / 94 GB |
| Price | $0.64/hr, auto-termination 2026-12-08 06:17 UTC |
| SSH | `ssh -i ~/.ssh/moonlight_joyai_ed25519 root@84.32.98.91 -p 3099` |

Empty pod: no tunnel credentials, no conda env, no JoyAI, no gateway.env.
Rebuild from scratch with `ops/rebuild_joyai.sh` (run in tmux; logs to
`/root/joyai-deploy/logs/rebuild.log`). It follows the upstream
JoyAI-Video-Edit `DEPLOYMENT.md` RTX 5090 path: conda env, nvcc 12.8,
SageAttention (patched), joyomni_ops, DiT+VAE+MiMo-VL weights, ONNX
detectors. Note: the Lium image pins torch 2.12 via `/etc/pip.conf` —
the script sets `PIP_CONFIG_FILE=/dev/null` so JoyAI's pinned torch 2.9.1+cu128
installs cleanly.

After the rebuild you still need, manually:

1. Cloudflare tunnel: recreate or reconnect the tunnel for
   `moonlightapi.aerovyx.net` (the old credentials JSON is lost); place
   `/root/.cloudflared/config.yml`.
2. `gateway.env` with `JOYAI_GATEWAY_SECRET` (never committed).
3. The gateway code + start_gateway.sh on the pod.

## Rent a pod (requirements, unchanged)

| Requirement | Value |
|---|---|
| GPU | RTX 5090 (1x — pass `gpu_count: 1`; omitting it rents the whole node) |
| RAM | **≥ 84 GB** available to the pod (the model needs ~54 GB; 52 GiB OOMs) |
| Disk | ≥ 150 GB usable (checkpoints are 48 GB) |
| Price | ≤ $0.75/hr |
| Location | Europe (latency) |

API: `POST https://lium.io/api/executors/{uuid}/rent` with `X-API-Key`,
`pod_name`, `user_public_key`, `template_id`, `gpu_count: 1`,
`termination_hours`, `expected_price_per_gpu_hour`. With a *completed* backup:
add `backup_log_id` + `restore_path: /root/restored`.

## First boot after a restore

Only applies when a backup restore actually populated `/root` (see status above —
currently it can't; use `ops/rebuild_joyai.sh` on an empty pod instead).

```bash
bash ops/bootstrap_joyai.sh   # from this repo, on the pod
```

It moves `/root/restored/*` into `/root`, verifies the tunnel credentials and
conda env, writes `start_server.sh` (lenient face gate) and `start_all.sh`, and
syntax-checks both.

## Every normal start

```bash
/root/joyai-deploy/start_all.sh
```

Brings up JoyAI (`127.0.0.1:8080`), the licensing gateway (`127.0.0.1:8090`) and
the Cloudflare tunnel, then prints the public health code (401 = healthy).

## Face gate

The DiT only starts editing after the subject is centred and still. Defaults
(24 still frames, `move-eps 0.02`, `settle-drift 0.05`) never pass under normal
detector jitter, so `start_server.sh` passes:

```
--face-gate-stable-frames 8 --face-gate-move-eps 0.06 --face-gate-settle-drift 0.15
```

Remove those and sessions will show `frames_in > 0, frames_out = 0` again.

## Notes

- Deployment SSH keys live in `%USERPROFILE%\.ssh` (or `~/.ssh` on Linux), never
  in the repo working tree. `.gitignore` blocks the old `moonlight-joyai*`
  filenames as a guard. Pass the path explicitly, e.g.
  `ssh -i ~/.ssh/moonlight_joyai_ed25519 root@<host> -p <port>`.
- `cloudflared` is not in the pod image; `start_all.sh` installs the pinned
  version and verifies its SHA-256 before running it.
- `gateway.env` (secret) is on the volume only — never commit it.
- Sessions are only functional when the server log shows
  `[FACE-GATE] passed -> editing starts` followed by `[STREAM] chunk=... out_frames=...`.
