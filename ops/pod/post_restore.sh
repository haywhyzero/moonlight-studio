#!/usr/bin/env bash
# Post-restore: move /root/restored into place and start the stack.
# The backup contains everything (conda env, JoyAI, builds, weights, cache,
# tunnel.env, gateway.env, start scripts) so no rebuild is needed.
set -eo pipefail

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

echo "== verify =="
test -x "$DEPLOY/miniforge3/envs/joyai-video-edit/bin/python" || { echo "MISSING conda env"; exit 1; }
test -d "$DEPLOY/JoyAI-Video-Edit" || { echo "MISSING JoyAI"; exit 1; }
test -f /root/.cloudflared/tunnel.env || { echo "MISSING tunnel.env"; exit 1; }
test -f "$DEPLOY/gateway.env" || { echo "MISSING gateway.env"; exit 1; }
test -x "$DEPLOY/start_all.sh" || { echo "MISSING start_all.sh"; exit 1; }
ls "$DEPLOY/JoyAI-Video-Edit/deploy/deps/checkpoints/" | head
chmod 600 /root/.cloudflared/tunnel.env "$DEPLOY/gateway.env" 2>/dev/null || true
echo "verify OK"

echo "== start stack =="
mkdir -p "$DEPLOY/logs"
nohup bash "$DEPLOY/start_all.sh" > "$DEPLOY/logs/start_all.log" 2>&1 &
sleep 20
cat "$DEPLOY/logs/start_all.log"