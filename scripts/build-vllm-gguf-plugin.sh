#!/usr/bin/env bash
set -euo pipefail

# Build and patch vllm-gguf-plugin for NVIDIA RTX 40 (SM 8.9) and RTX 50 (SM 12.0).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: build-vllm-gguf-plugin.sh [--dry-run]

Environment variables:
  MAVI_INFERENCE_ROOT         Inference root (default: /home/mavi/inference)
  MAVI_VLLM_GGUF_PLUGIN_DIR   Plugin source dir (default: $MAVI_INFERENCE_ROOT/src/vllm-gguf-plugin-e454affe0ca23c9dc8754ec3033270cb30622ed5)
  MAVI_CUDA_HOME              CUDA toolkit root override (auto-detected from venv cu13/cu12 or /usr/local/cuda)
  MAVI_TORCH_CUDA_ARCH_LIST   PyTorch CUDA arch list override (default: auto, "8.9;12.0+PTX" on CUDA >= 12.8)
  MAVI_PORTABLE_ARCHS         1 (default) targets RTX 40 + RTX 50; 0 targets local GPU only
  MAVI_BUILD_JOBS             Parallel compilation jobs (default: nproc)
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

INFERENCE_ROOT="${MAVI_INFERENCE_ROOT:-/home/mavi/inference}"
PLUGIN_DIR="${MAVI_VLLM_GGUF_PLUGIN_DIR:-$INFERENCE_ROOT/src/vllm-gguf-plugin-e454affe0ca23c9dc8754ec3033270cb30622ed5}"
VENV_DIR="$INFERENCE_ROOT/venv-vllm"
BUILD_JOBS="${MAVI_BUILD_JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"

detect_cuda_home() {
  if [ -n "${MAVI_CUDA_HOME:-}" ]; then
    echo "$MAVI_CUDA_HOME"
    return
  fi
  if [ -d "$VENV_DIR/lib" ]; then
    local found
    found="$(find "$VENV_DIR/lib" -maxdepth 4 -type d \( -path '*/site-packages/nvidia/cu13' -o -path '*/site-packages/nvidia/cu12' \) 2>/dev/null | sort -r | head -n 1 || true)"
    if [ -n "$found" ]; then
      echo "$found"
      return
    fi
  fi
  if [ -d /usr/local/cuda ]; then
    echo /usr/local/cuda
    return
  fi
  echo "$VENV_DIR/lib/python3.12/site-packages/nvidia/cu13"
}

RESOLVED_CUDA_HOME="$(detect_cuda_home)"
NVCC_BIN="${MAVI_NVCC:-}"
if [ -z "$NVCC_BIN" ] && [ -x "$RESOLVED_CUDA_HOME/bin/nvcc" ]; then
  NVCC_BIN="$RESOLVED_CUDA_HOME/bin/nvcc"
fi

ARCH_LIST="${MAVI_TORCH_CUDA_ARCH_LIST:-}"
CUDA_VERSION=""
if [ -z "$ARCH_LIST" ]; then
  if DETECT_ENV="$(MAVI_INFERENCE_ROOT="$INFERENCE_ROOT" MAVI_NVCC="$NVCC_BIN" "$SCRIPT_DIR/detect-nvidia-gpu.sh" --env 2>/dev/null)"; then
    eval "$DETECT_ENV"
    ARCH_LIST="$TORCH_CUDA_ARCH_LIST"
  else
    ARCH_LIST="8.9;12.0+PTX"
  fi
fi

if [ -n "$NVCC_BIN" ] && { command -v "$NVCC_BIN" >/dev/null 2>&1 || [ -x "$NVCC_BIN" ]; }; then
  CUDA_VERSION="$("$NVCC_BIN" --version 2>/dev/null | sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1)"
fi

if echo ";$ARCH_LIST;" | grep -Eq ';12\.[0-9](\+PTX)?;' && [ -n "$CUDA_VERSION" ]; then
  CUDA_MAJOR="${CUDA_VERSION%%.*}"
  CUDA_MINOR="${CUDA_VERSION#*.}"
  if [ "$CUDA_MAJOR" -lt 12 ] || { [ "$CUDA_MAJOR" -eq 12 ] && [ "$CUDA_MINOR" -lt 8 ]; }; then
    echo "ERROR: TORCH_CUDA_ARCH_LIST='$ARCH_LIST' requires CUDA >= 12.8 for Blackwell (RTX 50), found nvcc $CUDA_VERSION." >&2
    exit 2
  fi
fi

echo "=== vllm-gguf-plugin CUDA Build Plan ==="
echo "Inference root:        $INFERENCE_ROOT"
echo "Plugin dir:            $PLUGIN_DIR"
echo "CUDA_HOME:             $RESOLVED_CUDA_HOME"
echo "CUDA version:          ${CUDA_VERSION:-unknown}"
echo "TORCH_CUDA_ARCH_LIST:  $ARCH_LIST"
echo "MAX_JOBS:              $BUILD_JOBS"

if [ "$DRY_RUN" -eq 1 ]; then
  exit 0
fi

if [ ! -d "$PLUGIN_DIR" ]; then
  echo "ERROR: Plugin source directory not found: $PLUGIN_DIR" >&2
  exit 1
fi

export CUDA_HOME="$RESOLVED_CUDA_HOME"
export TORCH_CUDA_ARCH_LIST="$ARCH_LIST"
export MAX_JOBS="$BUILD_JOBS"
export PATH="$VENV_DIR/bin:$RESOLVED_CUDA_HOME/bin:$PATH"

# Ensure cu13/cu12 symlinks exist for plugin compilation and FlashInfer JIT linking
if [ -d "$RESOLVED_CUDA_HOME/lib" ]; then
  if [ ! -e "$RESOLVED_CUDA_HOME/lib64" ]; then
    ln -s lib "$RESOLVED_CUDA_HOME/lib64"
  fi
  if [ ! -e "$RESOLVED_CUDA_HOME/lib/libcudart.so" ]; then
    for cand in libcudart.so.13 libcudart.so.12; do
      if [ -e "$RESOLVED_CUDA_HOME/lib/$cand" ]; then
        ln -s "$cand" "$RESOLVED_CUDA_HOME/lib/libcudart.so"
        break
      fi
    done
  fi
  if [ -f /usr/lib/x86_64-linux-gnu/libcuda.so.1 ] && [ ! -e "$RESOLVED_CUDA_HOME/lib/stubs/libcuda.so" ]; then
    mkdir -p "$RESOLVED_CUDA_HOME/lib/stubs"
    ln -sf /usr/lib/x86_64-linux-gnu/libcuda.so.1 "$RESOLVED_CUDA_HOME/lib/stubs/libcuda.so"
  fi
fi

# Apply vLLM 0.33.0 / transformers 5.x + MTP compatibility patches before installing
MAVI_INFERENCE_ROOT="$INFERENCE_ROOT" MAVI_VLLM_GGUF_PLUGIN_DIR="$PLUGIN_DIR" \
  "$VENV_DIR/bin/python" "$SCRIPT_DIR/patch-vllm-gguf-compat.py"

if command -v uv >/dev/null 2>&1; then
  uv pip install --python "$VENV_DIR/bin/python" --no-build-isolation --no-deps -e "$PLUGIN_DIR"
else
  "$VENV_DIR/bin/pip" install --no-build-isolation --no-deps -e "$PLUGIN_DIR"
fi

MAVI_INFERENCE_ROOT="$INFERENCE_ROOT" "$VENV_DIR/bin/python" "$SCRIPT_DIR/patch-loader-memory.py"
echo "Built and patched vllm-gguf-plugin successfully for $ARCH_LIST"
