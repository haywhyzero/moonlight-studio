# Moonlight / JoyAI pod runbook

Everything below lives on the persistent volume (`/root`) that Lium backs up.

## Current restore point

| Field | Value |
|---|---|
| Backup ID | `d574092c-f4cb-4b6f-9cde-5c36f11756ec` |
| Name | `pre-teardown 2026-12-04` |
| Quality | FULL, 115.6 GB, 251,539 files |
| Created | 2026-12-04 10:05–10:40 UTC |

## Rent a working pod

| Requirement | Value |
|---|---|
| GPU | RTX 5090 (1x) |
| RAM | **≥ 84 GB** available to the pod (the model needs ~54 GB; 52 GiB OOMs) |
| Disk | ≥ 150 GB usable (checkpoints are 48 GB, restore is ~114 GB) |
| Price | ≤ $0.75/hr |

Rent with the volume restored from a backup (do not attach the old pod's local volume
across machines — Lium volumes are node-local):

```bash
lium up --gpu "RTX 5090" --restore-backup <BACKUP_ID> --restore-to /root/restored -y
```

Or via the API: `POST /executors/{uuid}/rent` with `backup_log_id` and
`restore_path: /root/restored`.

## First boot after a restore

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
