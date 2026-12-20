# JoyAI Pod Runbook

Manual, step-by-step operation of the JoyAI streaming backend behind
`https://moonlightapi.aerovyx.net`. Every step is a paste-able terminal
command (PowerShell on Windows, bash on the pod) and says what output
you should see. If a step fails, the guard prints `!!! FAIL:` and stops.

Current references (Dec 2026):

| Thing | Value |
|---|---|
| Lium API key | `$env:LIUM_API_KEY` (Windows user env) |
| Pod ID | `2b9ae65a-35a6-4ef9-a5ab-0e816ee8ac89` (name `joyai-1`, 48 h TTL) |
| Node | `cab40e71-d8bb-4322-ac88-2582bb337923` (RTX 5090 32 GB, Bekasi ID, $0.60/hr) |
| Template | `1c70819e-fa71-4ee2-8f46-6a0508c7a321` (PyTorch Latest) |
| SSH | `ssh -p <port> root@<ip>` — port/IP come from step 2 below |
| R2 bucket | `moonlight-pod-backups` (creds: user-scope env `CLOUDFLARE_ACCESS_KEY_ID`, `CLOUDFLARE_SECRET_ACCESS_KEY`) |
| Current backup | `20261220T023436Z` (R2 `LATEST` points at it) |
| Public URL | `https://moonlightapi.aerovyx.net/health` → **401 is healthy** |

---

## 1. Check the pod is alive (Windows PowerShell)

```powershell
$k = $env:LIUM_API_KEY
curl.exe -sS "https://lium.io/api/pods" -H "X-API-Key: $k"
```

- Pod listed with `"status":"RUNNING"` → continue to step 2.
- `[]` (empty list) → the pod died or the TTL expired. Skip to **section 9 (rent a new pod)**.

## 2. Connect (Windows PowerShell)

Get the live SSH coordinates:

```powershell
curl.exe -sS "https://lium.io/api/pods/2b9ae65a-35a6-4ef9-a5ab-0e816ee8ac89" -H "X-API-Key: $env:LIUM_API_KEY" | python -c "import json,sys; d=json.load(sys.stdin); print(d.get('ssh_connect_cmd'))"
```

Connect with the printed command. If SSH refuses connection, the pod is
booting or dead — poll step 1 every minute; if still dead after ~5 min,
go to section 9.

If you get **REMOTE HOST IDENTIFICATION HAS CHANGED**, the pod was
recreated on new hardware. Clear the stale key:

```powershell
ssh-keygen -R "[<ip>]:<port>"
```

Then reconnect.

> **Windows shell note:** PowerShell mangles `$(...)`, `||` and inline
> `$var` inside SSH command strings. For anything non-trivial, put the
> script in a local `.sh` file, `scp` it to the pod, then run
> `sed -i 's/\r//g' file.sh && bash file.sh` on the pod. Never paste
> complex bash one-liners through PowerShell.

## 3. Sanity check the pod (on the pod)

```bash
tmux -V; cloudflared --version; curl --version | head -1; zstd --version | head -1
nvidia-smi --query-gpu=name,memory.used,memory.total --format=csv
ls /root/joyai-deploy/start_server.sh /root/joyai-deploy/start_gateway.sh
ls /root/.cloudflared/tunnel.env
```

Expected: `tmux 3.2a`, an RTX 5090 line, all files listed. If tools are
missing (fresh pod), install them:

```bash
apt-get update -qq && apt-get install -y -qq tmux zstd curl ca-certificates tar unzip >/dev/null
curl -sL https://downloads.rclone.org/rclone-current-linux-amd64.zip -o /tmp/rclone.zip && (cd /tmp && unzip -oq rclone.zip) && install -m755 /tmp/rclone*/rclone /usr/local/bin/rclone
curl -sL https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -o /usr/local/bin/cloudflared && chmod +x /usr/local/bin/cloudflared
```

If `/root/joyai-deploy` or `/root/.cloudflared` is missing entirely →
restore first (**section 4**). Otherwise jump to **section 5**.

## 4. Restore from R2 (only on a fresh/empty pod)

On the pod. Fill in the two R2 keys (Windows user-scope env vars; print
them locally with `[Environment]::GetEnvironmentVariable('CLOUDFLARE_ACCESS_KEY_ID','User')`).

```bash
mkdir -p /root/.config/rclone
cat > /root/.config/rclone/rclone.conf <<'CONF'
[r2]
type = s3
provider = Cloudflare
access_key_id = <ACCESS_KEY_ID>
secret_access_key = <SECRET_ACCESS_KEY>
endpoint = https://e24989a59c28ace68fd396be6afe5701.r2.cloudflarestorage.com
region = auto
CONF
chmod 600 /root/.config/rclone/rclone.conf
```

Then run the restore (background-safe, ~20–40 min for 48 GB):

```bash
cat > /root/restore.sh <<'EOF'
#!/bin/bash
set -uo pipefail
rm -f /root/restore_done.flag
SNAP=$(rclone cat r2:moonlight-pod-backups/LATEST) || { echo LATEST_FAIL; exit 1; }
echo "SNAP=$SNAP"
mkdir -p /root/r2parts && cd /root/r2parts || exit 1
rclone copy "r2:moonlight-pod-backups/$SNAP/" . --include 'part-*' --s3-chunk-size 64M --transfers 4 --stats 120s --retries 5 --retries-sleep=10s || { echo COPY_FAIL; exit 1; }
rclone copy "r2:moonlight-pod-backups/$SNAP/SHA256SUMS" . || { echo SUMS_FAIL; exit 1; }
rclone copy "r2:moonlight-pod-backups/$SNAP/manifest.json" . || { echo MANIFEST_FAIL; exit 1; }
sha256sum -c SHA256SUMS || { echo SHA_FAIL; exit 1; }
cat part-* | zstd -d | tar x -C / || { echo EXTRACT_FAIL; exit 1; }
rm -rf /root/r2parts
echo "RESTORE_OK $SNAP" > /root/restore_done.flag
EOF
nohup bash /root/restore.sh > /root/restore_run.log 2>&1 &
```

Watch it:

```bash
tail -f /root/restore_run.log
```

Must end with `RESTORE_OK <stamp>`. Any `*_FAIL` = stop and report the
last lines; do NOT start the server.

**rclone quirk:** on this pod build rclone often prints
`501 NotImplemented` / `403 AccessDenied` *after* an operation succeeded.
Those are spurious post-call checks — verify by listing, not exit codes.

## 5. Start the stack (guarded — fails loudly)

The deployed `/root/joyai-deploy/start_all.sh` is the guarded version.
Run it in the foreground so you see everything:

```bash
bash /root/joyai-deploy/start_all.sh
```

What it does, in order — any failure prints `!!! FAIL: <reason>` + the
relevant log tail and exits non-zero:

1. **Preconditions:** tmux/cloudflared/curl installed, deploy scripts and
   `tunnel.env` present, and the server file must NOT contain the
   known-bad `CLIENT-RES` patch (section 8).
2. **[1/4] JoyAI** on `:8080` — waits up to 10 min (model load ~6.5 min).
   If the process dies it dumps `server.log` and aborts.
3. **[2/4] Gateway** on `:8090` — HTTP 401 is the correct answer here.
4. **[3/4] Tunnel** — waits for cloudflared registration.
5. **[4/4] Public check** — `https://moonlightapi.aerovyx.net/health`
   must return **401**. This is the check that catches "local curls look
   fine but the app can't connect": local `127.0.0.1` curls bypass the
   tunnel entirely.

Success ends with:

```
================ STARTUP SUMMARY ================
joyai / gateway / tunnel sessions listed
local :8080 -> 200 (want 200)
local :8090 -> 401 (want 401)
public -> 401 (want 401)
ALL CHECKS PASSED. The app can connect now.
```

If it prints `!!! FAIL`, do NOT dismiss it — jump to **section 7**.

## 6. Watch a live session (optional)

```bash
tail -f /root/joyai-deploy/logs/server.log
```

Healthy markers:

- `WS-STARTED width=840 height=480` — **any other resolution is wrong**
  (the server must always run at 840×480; the client upscales/downscales).
- `STREAM chunk=N ... elapsed=` between ~0.33 and 0.5 s. Anything 4–22 s
  means a recompile storm — kill the session, check section 8.

Other logs: `/root/joyai-deploy/logs/gateway.log`,
`/root/joyai-deploy/logs/cloudflared.log`.

## 7. Recovery per failure

| Symptom | Cause | Fix (on the pod) |
|---|---|---|
| `!!! FAIL: tmux/cloudflared not installed` | fresh pod image | section 3 tool install, re-run section 5 |
| `start_server.sh missing` | no restore done | section 4, then section 5 |
| `CLIENT-RES patch` fail | backup predates the revert | section 8 revert, then section 5 |
| JoyAI DIED at startup | GPU OOM or crash | `nvidia-smi` — if memory is stuck full: `tmux kill-server`, then re-run. If it repeats, `reboot` the pod via `curl -X POST "https://lium.io/api/pods/<id>/reboot" -H "X-API-Key: $env:LIUM_API_KEY"`, wait for SSH, re-run section 5 |
| chunks 4–22 s | non-840×480 shape hit torch recompile | end the app session; server recovers on its own; verify next `WS-STARTED` says 840×480 |
| gateway died | port/venv issue | `tail -30 /root/joyai-deploy/logs/gateway.log`; check `gateway.env` exists; re-run section 5 |
| tunnel died / public ≠ 401 | token or network | `tail -20 /root/joyai-deploy/logs/cloudflared.log`; token lives in `/root/.cloudflared/tunnel.env`; re-run section 5 |
| public = 000 but local 200/401 | tunnel down | this exact split = section 7 row above; the guarded script cannot end in this state, it fails loudly |
| everything 000 + SSH refused | pod died | section 9 |

## 8. Known-bad patch: CLIENT-RES

The 840×480 revert. Any backup older than `20261220T023436Z` may contain
the CLIENT-RES patch (honouring client-requested sizes → torch recompile
storms at Low-VRAM). Check:

```bash
grep -c "CLIENT-RES" /root/joyai-deploy/JoyAI-Video-Edit/deploy/xvideo/serving/serve_joyomni_streaming.py
```

`0` = good. Non-zero = restore the newest backup, or ask for the revert
script (replaces the CLIENT-RES hunk around line 1681 with code that
always uses `args.width`/`args.height`). After editing, verify:

```bash
python3 -m py_compile /root/joyai-deploy/JoyAI-Video-Edit/deploy/xvideo/serving/serve_joyomni_streaming.py && echo COMPILE_OK
```

## 9. Rent a new pod (Windows PowerShell)

```powershell
$k = $env:LIUM_API_KEY
$pub = (Get-Content "$env:USERPROFILE\.ssh\id_ed25519.pub" -Raw).Trim()
'{"pod_name":"joyai-1","template_id":"1c70819e-fa71-4ee2-8f46-6a0508c7a321","gpu_count":1,"user_public_key":"' + $pub + '","termination_hours":48}' | Set-Content -Encoding ascii $env:TEMP\rent.json
curl.exe -sS -X POST "https://lium.io/api/executors/cab40e71-d8bb-4322-ac88-2582bb337923/rent" -H "X-API-Key: $k" -H "Content-Type: application/json" --data-binary "@$env:TEMP\rent.json"
```

- Node `cab40e71…` full or changed? Find an RTX 5090 32 GB single-GPU
  node: `curl.exe -sS "https://lium.io/api/public/v1/nodes"` and pick one
  with `gpu_model: "RTX 5090"`, `gpu_memory_gb: 32`, cheap `$`, low
  latency region.
- Wait for `RUNNING` (2–5 min image pull), then start at **section 2**.
- A new pod needs: tools (section 3) → restore (section 4) → start
  (section 5). Full cold start ≈ 1.5 h, mostly backup download.

## 10. Backup (do this after any config change, before tearing down)

On the pod:

```bash
nohup bash /root/joyai-deploy/backup/create_backup.sh > /root/backup_run.log 2>&1 &
```

It **kills all tmux sessions** (including the running stack). After it
finishes:

```bash
tail -5 /root/backup_run.log        # must say BACKUP_COMPLETE <stamp>
rclone cat r2:moonlight-pod-backups/LATEST   # must equal <stamp>
```

Then restart the stack (`bash /root/joyai-deploy/start_all.sh`).

**Purge rule:** never delete an R2 backup until the replacement is
uploaded, listed (14 files) and `LATEST` flipped. Delete only by stamp:

```bash
rclone purge "r2:moonlight-pod-backups/<OLD_STAMP>"
```

(The trailing 403 versioning error during purge is spurious — confirm
with `rclone lsd r2:moonlight-pod-backups/`.)

## 11. Teardown (when testing is done — stops billing)

Windows PowerShell:

```powershell
curl.exe -sS -X DELETE "https://lium.io/api/pods/2b9ae65a-35a6-4ef9-a5ab-0e816ee8ac89" -H "X-API-Key: $env:LIUM_API_KEY"
```

Backup first (section 10) if anything on the pod is newer than the last
R2 backup — a deleted pod's disk is gone permanently.

---

### Quick cheat-sheet (happy path)

```
1. PowerShell: pod RUNNING?           (section 1)
2. SSH in                             (section 2)
3. bash /root/joyai-deploy/start_all.sh   (section 5)
4. Wait for "ALL CHECKS PASSED" (~7 min)
5. Test the app; watch server.log     (section 6)
6. When done: backup → teardown       (sections 10, 11)
```