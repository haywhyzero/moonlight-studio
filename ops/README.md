# Moonlight / JoyAI pod runbook

Everything below lives on the persistent volume (`/root`) that Lium backs up.

## Restore point status

**Current backup: `d709e889-1d02-4c9c-87d9-6fb44eaeddb7`** ("testing-session
2026-12-09", FULL, 65.8 GB, 133,471 files) — taken from live pod `0e1d3679`.
Pod `0e1d3679` now has a backup configuration (`/root`, 6h frequency,
**7-day retention**) so it keeps fresh copies automatically.

Previous backups: `d3c1ec89` (2026-12-07, FULL 63.7 GB) still valid; the
pre-teardown `d574092c` (2026-12-04) **expired and is unrecoverable** — Lium
refuses restores from non-completed backups.

### Manual R2 snapshots (independent of Lium)

Bucket `moonlight-pod-backups` holds two split-tarball snapshots of the
**original 2026-12-03 pod** (pre-rebuild), pushed manually during initial
setup — not by Lium:

| Snapshot | Uploaded (UTC) | Size | Parts |
|---|---|---|---|
| `20261203T172926Z/` | 2026-12-03 17:29 | 47.79 GB | 12 |
| `20261203T184400Z/` (`LATEST`) | 2026-12-03 18:44 | 47.80 GB | 12 |

≈95.6 GB total (what the Cloudflare dashboard shows). Contents are the old
pod, not the current restored one — for the current state use Lium backup
`d709e889`. Each snapshot has `manifest.json` + `SHA256SUMS`; the tar stream
is **already zstd-compressed** (verified 2026-12-09 via magic bytes), so
recompression is pointless. Restore = download parts,
`cat part-* | zstd -d | tar x`, verify sums.

## Current pod (restored, 2026-12-09)

| Field | Value |
|---|---|
| Pod ID | `0e1d3679-1f10-4dc5-a707-3bb4e01e57d7` |
| Node | Ploiesti, Romania (spot) — `d94584b2-a574-4820-aff0-c4314397da82` |
| GPU / RAM | 1x RTX 5090 / 94 GB |
| Price | $0.78/hr |
| SSH | `ssh -i ~/.ssh/moonlight_joyai_ed25519 root@cryptodata.go.ro -p 40500` |
| Stack | JoyAI :8080 + gateway :8090 + cloudflared tunnel — all live; public `/health` = 401 |

Restored from backup `d3c1ec89` (2026-12-09), then ran
`ops/pod/post_restore.sh`. The token tunnel needed a config with ingress
rules (`/root/.cloudflared/config.yml`: `moonlightapi.aerovyx.net` →
`http://127.0.0.1:8090`); token-only runs return 503 ("No ingress rules").

### Rebuild from scratch (if a restore is ever impossible)

`ops/rebuild_joyai.sh` + `ops/rebuild_joyai_part2.sh` + `ops/rebuild_joyai_part3.sh`
follow the upstream `DEPLOYMENT.md` RTX 5090 path. Gotchas found in practice:

- The Lium image pins torch 2.12 via `/etc/pip.conf` — set `PIP_CONFIG_FILE=/dev/null`.
- Do not use `set -u`: the cuda-nvcc conda activate script references unset
  variables and kills the script.
- `hf download` `--include "vae/*"` glob syntax fails ("File not found ...
  vae/%2A"); pass explicit file paths instead.
- First boot after a *cold* volume is very slow (CUDA kernel autotune + 48 GB
  weights over an encrypted mount). Restores carry the warm compile cache.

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
