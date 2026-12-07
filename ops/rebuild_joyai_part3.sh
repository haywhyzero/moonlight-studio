#!/usr/bin/env bash
# Step 5 onward of ops/rebuild_joyai_part2.sh (weights + detectors + verify).
# Steps 3 (SageAttention) and 4 (joyomni_ops) are verified complete on the pod.
set -eo pipefail

DEPLOY=/root/joyai-deploy
REPO=$DEPLOY/JoyAI-Video-Edit
CONDA=$DEPLOY/miniforge3

source "$CONDA/etc/profile.d/conda.sh"
conda activate joyai-video-edit
export PIP_CONFIG_FILE=/dev/null
cd "$REPO"

echo "== [5/7] weights (DiT + xVAE + MiMo-VL; PE disabled so no Qwen) =="
mkdir -p deploy/deps/checkpoints deploy/deps/cache_rtx5090
hf download jdopensource/JoyAI-Video-Edit \
  --repo-type model \
  --local-dir deploy/deps/checkpoints/JoyAI-Video-Edit \
  dit/joyai_video_edit_dit_1101_face++.pth \
  vae/config.json \
  vae/diffusion_pytorch_model.safetensors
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