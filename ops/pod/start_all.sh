#!/usr/bin/env bash
set -uo pipefail
DEPLOY=/root/joyai-deploy

# Pinned cloudflared release + SHA-256 (M18). Bump both together when upgrading.
CLOUDFLARED_VERSION="2026.12.0"
CLOUDFLARED_SHA256="55a73f40dfac9bee4a3bde83d8e8ff9364ba35816c4921adca949dc4fb9ba3ef"

install_cloudflared() {
  local tmp="/tmp/cloudflared.$$"
  local url="https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-amd64"
  echo "installing cloudflared ${CLOUDFLARED_VERSION} ..."
  curl -fsSL -o "$tmp" "$url" || { echo "cloudflared download failed"; rm -f "$tmp"; return 1; }
  local api_url="https://api.github.com/repos/cloudflare/cloudflared/releases/tags/${CLOUDFLARED_VERSION}"
  local expected=""
  local json=""
  json=$(curl -fsSL "$api_url" 2>/dev/null || true)
  expected=$(printf '%s' "$json" | tr ',' '\n' | awk '/"name": *"cloudflared-linux-amd64"/{seen=1; next} seen && match($0, /sha256:[0-9a-f]+/) {print substr($0, RSTART+7, RLENGTH-7); exit}') || expected=""
  [ -n "$expected" ] || expected="$CLOUDFLARED_SHA256"
  echo "${expected} $tmp" | sha256sum -c - >/dev/null \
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
[ "$ready -eq 1" ] || { echo "TIMEOUT"; exit 1; }
echo "starting gateway ..."
tmux new-session -d -s gateway "cd $DEPLOY && ./start_gateway.sh >> $DEPLOY/logs/gateway.log 2>&1"
echo "starting tunnel ..."
# Remotely-managed tunnel: token lives in /root/.cloudflared/tunnel.env (0600),
# exported as TUNNEL_TOKEN which cloudflared reads natively.
tmux new-session -d -s tunnel "set -a; . /root/.cloudflared/tunnel.env; set +a; cloudflared tunnel run >> $DEPLOY/logs/cloudflared.log 2>&1"
sleep 8
tmux ls
ss -lnt | grep -E ':8080|:8090' || echo "no listeners"
curl -s -o /dev/null -w 'public gateway health = %{http_code} (401 is correct)\n' \
  -m 20 https://moonlightapi.aerovyx.net/health || true