#!/usr/bin/env bash
# Idempotent local model presence check. Never downloads or touches the network.
set -euo pipefail

MODELS_DIR="${QWENDIVE_MODELS_DIR:-$HOME/.qwendive/models}"

missing=()

check_model_file() {
  local rel="$1"
  local min_bytes="$2"
  local path="$MODELS_DIR/$rel"
  if [[ ! -f "$path" ]]; then
    missing+=("$rel (缺失)")
    return
  fi
  local size
  size="$(stat -f%z "$path" 2>/dev/null || echo 0)"
  if (( size <= min_bytes )); then
    missing+=("$rel (大小 ${size} 字节，未达到阈值 >${min_bytes} 字节)")
  fi
}

check_model_file "silero_vad.onnx" 102400
check_model_file "3dspeaker_campplus.onnx" 10485760
check_model_file "sense-voice-int8/model.int8.onnx" 104857600
check_model_file "sense-voice-int8/tokens.txt" 10240

if (( ${#missing[@]} > 0 )); then
  echo "模型文件缺失或不完整，目录：$MODELS_DIR" >&2
  for item in "${missing[@]}"; do
    echo "  - $item" >&2
  done
  echo "请先在仓库根目录运行 QWENDIVE_MODELS_DIR=<目录> python3 scripts/download_models.py 下载一次模型" >&2
  echo "（当前目录可执行：QWENDIVE_MODELS_DIR=\"$MODELS_DIR\" python3 scripts/download_models.py）" >&2
  exit 1
fi

echo "Models ready at $MODELS_DIR"
exit 0
