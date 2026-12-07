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