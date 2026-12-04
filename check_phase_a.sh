#!/usr/bin/env bash
set -uo pipefail

printf '===== IDENTITY / OS =====\n'
id
date -Is
uname -a
printf '\n'
for f in /etc/os-release /proc/1/cgroup; do
  if [ -r "$f" ]; then
    printf -- '--- %s ---\n' "$f"
    cat "$f"
    printf '\n'
  fi
done

printf '===== GPU =====\n'
if command -v nvidia-smi >/dev/null 2>&1; then
  nvidia-smi
  printf '\n'
  nvidia-smi --query-gpu=index,name,driver_version,memory.total,memory.used,memory.free --format=csv
else
  echo 'nvidia-smi: NOT FOUND'
fi
printf '\n'

printf '===== CPU / RAM =====\n'
nproc
lscpu | grep -E '^(Architecture|CPU\(s\)|Model name|Thread|Core|Socket)' || true
free -h
printf '\n'

printf '===== DISK =====\n'
df -h / /root /workspace 2>/dev/null || df -h
printf '\n'

printf '===== TOOLCHAIN =====\n'
for c in git curl conda mamba micromamba python python3 pip hf nvcc tmux screen; do
  if command -v "$c" >/dev/null 2>&1; then
    printf '%-12s %s\n' "$c" "$(command -v "$c")"
  else
    printf '%-12s NOT FOUND\n' "$c"
  fi
done
printf '\n'

printf '===== CUDA RUNTIME / DEVICES =====\n'
if command -v nvcc >/dev/null 2>&1; then nvcc --version; fi
if [ -d /usr/local ]; then find /usr/local -maxdepth 1 -type d -name 'cuda*' -printf '%f\n' 2>/dev/null; fi
ls -l /dev/nvidia* 2>/dev/null || true
printf '\n'

printf '===== NETWORK TO REQUIRED SOURCES (HEAD ONLY) =====\n'
for u in \
  https://github.com/jd-opensource/JoyAI-Video-Edit.git \
  https://huggingface.co/jdopensource/JoyAI-Video-Edit \
  https://huggingface.co/XiaomiMiMo/MiMo-VL-7B-RL-2508 \
  https://huggingface.co/btbtyler09/Qwen3.6-27B-GPTQ-4bit; do
  printf -- '--- %s ---\n' "$u"
  curl -sSIL --max-time 10 "$u" | grep -E '^(HTTP/|location:|content-length:)' | head -20 || true
done
printf '\n'

printf '===== ENVIRONMENT HINTS (NO SECRETS) =====\n'
printf 'HOME=%s\nSHELL=%s\nPWD=%s\n' "${HOME:-}" "${SHELL:-}" "${PWD:-}"
printf 'CONDA_PREFIX=%s\nCONDA_SHLVL=%s\n' "${CONDA_PREFIX:-unset}" "${CONDA_SHLVL:-unset}"

printf '===== PHASE A INSPECTION COMPLETE =====\n'
