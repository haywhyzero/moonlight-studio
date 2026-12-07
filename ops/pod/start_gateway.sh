#!/usr/bin/env bash
set -euo pipefail

cd /root/joyai-deploy/moonlight
set -a
. /root/joyai-deploy/gateway.env
set +a
exec /root/joyai-deploy/gateway-venv/bin/python -m gateway