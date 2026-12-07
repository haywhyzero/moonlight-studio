#!/usr/bin/env bash
# Full JoyAI rebuild on an EMPTY pod (the 2026-12-04 Lium backup expired and
# could not be restored). Follows JoyAI-Video-Edit DEPLOYMENT.md for the
# RTX 5090 path: PE disabled, SageAttention on, FP8 fast-accum on, low-VRAM.
# Run inside tmux; logs to /root/joyai-deploy/logs/rebuild.log.
# NOTE: no -u: the cuda-nvcc conda activate script references unset vars and
# would kill the whole script under set -u.
set -eo pipefail

DEPLOY=/root/joyai-deploy
REPO=$DEPLOY/JoyAI-Video-Edit
CONDA=$DEPLOY/miniforge3
LOG=$DEPLOY/logs/rebuild.log
mkdir -p "$DEPLOY/logs"
exec > >(tee -a "$LOG") 2>&1

# shellcheck disable=SC1091
source "$CONDA/etc/profile.d/conda.sh"

# The Lium pod image pins torch 2.12.0+cu130 via /etc/pip.conf constraints;
# JoyAI needs its own pinned torch 2.9.1+cu128 inside the conda env.
export PIP_CONFIG_FILE=/dev/null

echo "== [1/7] conda env + base deps =="
conda create -n joyai-video-edit python=3.10 -y
conda activate joyai-video-edit
cd "$REPO"
python -m pip install --upgrade pip setuptools wheel
python -m pip install -r deploy/requirements.txt
python -m pip install 'huggingface_hub[cli]'

echo "== [2/7] nvcc 12.8 in env =="
conda install -y -c conda-forge cuda-nvcc=12.8 cuda-cudart-dev=12.8 \
  libcublas-dev libcusparse-dev libcusolver-dev
nvcc --version | grep release
nvcc --list-gpu-code | grep -E 'sm_100|sm_120'

echo "== [3/7] SageAttention 2.2.0 (with cudagraph stream fix) =="
mkdir -p deploy/tmp
rm -rf deploy/tmp/SageAttention
git clone https://github.com/thu-ml/SageAttention.git deploy/tmp/SageAttention
cd deploy/tmp/SageAttention
git checkout d1a57a546c3d395b1ffcbeecc66d81db76f3b4b5
git apply ../../sageattention-cudagraph-stream.patch
export CUDA_HOME="$CONDA_PREFIX"
export TORCH_CUDA_ARCH_LIST=12.0
EXT_PARALLEL=4 NVCC_APPEND_FLAGS="--threads 8" MAX_JOBS=32 \
  python setup.py install
cd "$REPO"

echo "== [4/7] joyomni_ops (FP8 GEMM, cutlass dcf215af) =="
rm -rf deploy/tmp/cutlass
git clone https://github.com/NVIDIA/cutlass.git deploy/tmp/cutlass
git -C deploy/tmp/cutlass checkout dcf215af
export JOYOMNI_OPS_CUDA_ARCHS=$(python -c "import torch; cc = torch.cuda.get_device_capability(0); print(f'{cc[0]}{cc[1]}a' if cc[0] >= 9 else f'{cc[0]}{cc[1]}')")
echo "building joyomni_ops for sm_$JOYOMNI_OPS_CUDA_ARCHS"
JOYOMNI_OPS_CUTLASS_DIR="$REPO/deploy/tmp/cutlass" \
  python -m pip install --no-build-isolation ./deploy/joyomni_ops

echo "== [5/7] weights (DiT + xVAE + MiMo-VL; PE disabled so no Qwen) =="
mkdir -p deploy/deps/checkpoints deploy/deps/cache_rtx5090
hf download jdopensource/JoyAI-Video-Edit \
  --repo-type model \
  --local-dir deploy/deps/checkpoints/JoyAI-Video-Edit \
  --include "dit/joyai_video_edit_dit_1101_face++.pth" "vae/*"
hf download XiaomiMiMo/MiMo-VL-7B-RL-2508 \
  --repo-type model \
  --local-dir deploy/deps/checkpoints/MiMo-VL-7B-RL-2508

echo "== [6/7] ONNX detectors (YuNet + YOLOv8n @ imgsz=320) =="
curl -fsSL -o deploy/deps/checkpoints/face_detection_yunet_2023mar.onnx \
  https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx
conda create -n yolo-export python=3.10 -y
conda activate yolo-export
python -m pip install --index-url https://pypi.org/simple/ \
  --extra-index-url https://download.pytorch.org/whl/cpu \
  ultralytics onnx onnxslim
python -m pip uninstall -y opencv-python || true
python -m pip install --index-url https://pypi.org/simple/ opencv-python-headless
python -c "from ultralytics import YOLO; YOLO('yolov8n.pt').export(format='onnx', imgsz=320, opset=12)"
mv yolov8n.onnx "$REPO/deploy/deps/checkpoints/"
cd "$REPO"
conda deactivate
conda env remove -n yolo-export -y

echo "== [7/7] verify imports =="
conda activate joyai-video-edit
python - <<'PY'
import torch, cv2, av, transformers, diffusers
print("torch", torch.__version__, "| cuda", torch.version.cuda,
      "| avail", torch.cuda.is_available(), "| gpus", torch.cuda.device_count())
print("cv2", cv2.__version__, "| transformers", transformers.__version__)
import sageattention; print("sageattention: OK")
import joyomni_ops; print("joyomni_ops: OK | has_fp8 =", joyomni_ops.has_fp8())
PY
ls -la deploy/deps/checkpoints/
echo "== REBUILD COMPLETE =="