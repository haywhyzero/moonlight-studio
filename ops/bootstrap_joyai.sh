#!/usr/bin/env bash
# First-boot bootstrap for a freshly restored Moonlight/JoyAI pod.
#
# Run once on a new pod whose volume was restored from a Lium backup into
# /root/restored (the restore step used by `lium up --restore-backup`).
# Afterwards use /root/joyai-deploy/start_all.sh for every normal start.
set -euo pipefail

DEPLOY=/root/joyai-deploy

echo "== move restored volume into place =="
if [ -d /root/restored ]; then
  rm -rf /root/.ollama
  for f in /root/restored/* /root/restored/.[!.]*; do
    [ -e "$f" ] || continue
    b=$(basename "$f")
    if [ -d "$f" ] && [ -d "/root/$b" ]; then
      cp -a "$f/." "/root/$b/" && rm -rf "$f"
    else
      mv -f "$f" /root/
    fi
  done
  rmdir /root/restored 2>/dev/null || true
fi

echo "== verify restore =="
test -f /root/.cloudflared/df738c8c-34b0-4283-95ee-0d036990e5c5.json || {
  echo "MISSING tunnel credentials in /root/.cloudflared"; exit 1; }
test -x "$DEPLOY/miniforge3/envs/joyai-video-edit/bin/python" || {
  echo "MISSING conda env"; exit 1; }
test -d "$DEPLOY/JoyAI-Video-Edit" || { echo "MISSING JoyAI-Video-Edit"; exit 1; }

echo "== write start_server.sh (with lenient face gate) =="
cat > "$DEPLOY/start_server.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

unset JOYOMNI_CONDA_SH JOYOMNI_CONDA_ENV || true

export PATH="/root/joyai-deploy/miniforge3/envs/joyai-video-edit/bin:$PATH"
export JOYOMNI_CACHE_ROOT="/root/joyai-deploy/deploy/deps/cache_rtx5090"
export JOYOMNI_DEVICE="cuda:0"
export JOYOMNI_HOST="127.0.0.1"
export JOYOMNI_PORT="8080"
export JOYOMNI_WIDTH="840"
export JOYOMNI_HEIGHT="480"
export JOYOMNI_FPS="24"
export JOYOMNI_FA4_ATTN="0"
export JOYOMNI_SAGE_ATTN="1"
export JOYOMNI_FP8_FAST_ACCUM="1"
export JOYOMNI_LOW_VRAM="1"
export JOYOMNI_PE_BACKEND="none"
export JOYOMNI_FACE_GATE_MIN_BELOW_RATIO="0.0"

cd /root/joyai-deploy/JoyAI-Video-Edit
echo "===== START $(date -Is) ====="
echo "python=$(command -v python)"
python -V
python - <<PY
import torch
print("torch", torch.__version__, "cuda", torch.version.cuda, "available", torch.cuda.is_available())
if torch.cuda.is_available():
    print("gpu", torch.cuda.get_device_name(0))
PY
exec bash deploy/run_server.sh --face-gate-stable-frames 8 --face-gate-move-eps 0.06 --face-gate-settle-drift 0.15
SH
chmod +x "$DEPLOY/start_server.sh"

echo "== write start_all.sh =="
cat > "$DEPLOY/start_all.sh" <<'SH'
#!/usr/bin/env bash
set -uo pipefail
DEPLOY=/root/joyai-deploy
CFG=/root/.cloudflared/config.yml

# Pinned cloudflared release + SHA-256 (M18). Bump both together when upgrading.
CLOUDFLARED_VERSION="2026.12.0"
CLOUDFLARED_SHA256="55a73f40dfac9bee4a3bde83d8e8ff9364ba35816c4921adca949dc4fb9ba3ef"

install_cloudflared() {
  local tmp="/tmp/cloudflared.$$"
  local url="https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-amd64"
  echo "installing cloudflared ${CLOUDFLARED_VERSION} ..."
  curl -fsSL -o "$tmp" "$url" || { echo "cloudflared download failed"; rm -f "$tmp"; return 1; }
  # Prefer GitHub's published digest; fall back to the pinned constant.
  local api_url="https://api.github.com/repos/cloudflare/cloudflared/releases/tags/${CLOUDFLARED_VERSION}"
  local expected=""
  local json=""
  json=$(curl -fsSL "$api_url" 2>/dev/null || true)
  expected=$(printf '%s' "$json" | tr ',' '\n' | awk '/"name": *"cloudflared-linux-amd64"/{seen=1; next} seen && match($0, /sha256:[0-9a-f]+/) {print substr($0, RSTART+7, RLENGTH-7); exit}') || expected=""
  [ -n "$expected" ] || expected="$CLOUDFLARED_SHA256"
  echo "${expected}  $tmp" | sha256sum -c - >/dev/null \
    || { echo "cloudflared checksum MISMATCH - refusing to install"; rm -f "$tmp"; return 1; }
  install -m 0755 "$tmp" /usr/local/bin/cloudflared && rm -f "$tmp"
  echo "cloudflared installed (sha256 verified)"
}

for s in joyai gateway tunnel; do tmux kill-session -t "$s" 2>/dev/null || true; done
if ! command -v cloudflared >/dev/null 2>&1; then
  install_cloudflared || exit 1
fi
echo "starting JoyAI ..."
tmux new-session -d -s joyai "cd $DEPLOY && ./start_server.sh >> $DEPLOY/logs/server.log 2>&1"
echo -n "waiting for JoyAI on :8080 "
ready=0
for _ in $(seq 1 300); do
  if curl -sf -m 2 -o /dev/null http://127.0.0.1:8080/health 2>/dev/null; then echo "ready"; ready=1; break; fi
  if ! tmux has-session -t joyai 2>/dev/null; then echo "DIED"; tail -20 "$DEPLOY/logs/server.log"; exit 1; fi
  echo -n "."; sleep 2
done
[ "$ready" -eq 1 ] || { echo "TIMEOUT"; exit 1; }
echo "starting gateway ..."
tmux new-session -d -s gateway "cd $DEPLOY && ./start_gateway.sh >> $DEPLOY/logs/gateway.log 2>&1"
echo "starting tunnel ..."
tmux new-session -d -s tunnel "cloudflared --config $CFG tunnel run >> $DEPLOY/logs/cloudflared.log 2>&1"
sleep 8
tmux ls
ss -lnt | grep -E ':8080|:8090' || echo "no listeners"
curl -s -o /dev/null -w 'public gateway health = %{http_code} (401 is correct)\n' \
  -m 20 https://moonlightapi.aerovyx.net/health || true
SH
chmod +x "$DEPLOY/start_all.sh"

echo "== syntax check =="
bash -n "$DEPLOY/start_server.sh" && echo start_server_ok
bash -n "$DEPLOY/start_all.sh" && echo start_all_ok

echo
echo "Bootstrap complete. Start everything with:"
echo "  /root/joyai-deploy/start_all.sh"
