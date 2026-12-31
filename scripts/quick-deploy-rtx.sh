#!/usr/bin/env bash
set -euo pipefail

# One-command quick deployment orchestrator for NVIDIA RTX 40 (Ada SM 8.9)
# and RTX 50 (Blackwell SM 12.0) hosts.
#
# Consolidates GPU detection, model asset normalization, runtime compilation
# (llama.cpp CUDA dual-arch or vLLM GGUF plugin), and conflict-free service install.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PRESET="standalone"
BACKEND=""
MODEL_SRC=""
MODEL_MOVE=0
SKIP_HF_CONFIG=0
SKIP_RUNTIME_BUILD=0
INSTALL_APT=0
DOCKER_CUDA_IMAGE="${MAVI_CUDA_DOCKER_IMAGE:-}"
VERIFY_AFTER=0
DRY_RUN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --preset) PRESET="$2"; shift ;;
    --backend) BACKEND="$2"; shift ;;
    --model-src) MODEL_SRC="$2"; shift ;;
    --move-models) MODEL_MOVE=1 ;;
    --skip-hf-config) SKIP_HF_CONFIG=1 ;;
    --skip-runtime-build) SKIP_RUNTIME_BUILD=1 ;;
    --install-apt) INSTALL_APT=1 ;;
    --docker-cuda-image) DOCKER_CUDA_IMAGE="$2"; shift ;;
    --verify) VERIFY_AFTER=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: quick-deploy-rtx.sh [options]

Options:
  --preset standalone|codeploy   Deployment profile (default: standalone)
                                 - standalone: vLLM, ports 20204/80/8000, desktop autostart on
                                 - codeploy:   llama.cpp CUDA, ports 20204/18080/18000, desktop untouched
  --backend vllm|llamacpp        Override preset inference backend
  --model-src <dir>              Source dir containing GGUF model weights to copy/move and validate
  --move-models                  Move instead of copy when --model-src is set
  --skip-hf-config               Skip downloading hf-config/ files during model prep
  --skip-runtime-build           Skip compiling llama.cpp / vllm-gguf-plugin (use existing binary/venv)
  --install-apt                  Install required Ubuntu build packages via apt-get
  --docker-cuda-image <image>    Compile llama.cpp inside a CUDA 12.8+ Docker image (for hosts without nvcc)
  --verify                       Run scripts/verify-deployment.sh after install
  --dry-run                      Print resolved GPU plan and sub-commands without modifying system

Key environment overrides:
  MAVI_USER, MAVI_APP_DIR, MAVI_INFERENCE_ROOT, MAVI_MODEL_DIR,
  MAVI_ADMIN_PORT, MAVI_GATEWAY_PORT, MAVI_UPSTREAM_PORT, MAVI_CAPACITY_TIER,
  MAVI_CUDA_VISIBLE_DEVICES, MAVI_LLAMA_CACHE_TYPE_K, MAVI_LLAMA_CACHE_TYPE_V,
  MAVI_VLLM_KV_CACHE_DTYPE, MAVI_VLLM_ATTENTION_BACKEND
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

if [ "$PRESET" = "codeploy" ]; then
  [ -z "$BACKEND" ] && BACKEND="${MAVI_ENGINE_BACKEND:-llamacpp}"
  : "${MAVI_GATEWAY_PORT:=18080}"
  : "${MAVI_UPSTREAM_PORT:=18000}"
  : "${MAVI_ENGINE_UNIT:=mavi-vllm-engine.service}"
  : "${MAVI_CONFIGURE_DESKTOP:=0}"
  : "${MAVI_INFERENCE_ROOT:=/opt/mavi-llm/inference}"
  : "${MAVI_MODEL_DIR:=/opt/mavi-llm/models/liuxing}"
elif [ "$PRESET" = "standalone" ]; then
  [ -z "$BACKEND" ] && BACKEND="${MAVI_ENGINE_BACKEND:-vllm}"
  : "${MAVI_GATEWAY_PORT:=80}"
  : "${MAVI_UPSTREAM_PORT:=8000}"
  : "${MAVI_ENGINE_UNIT:=qwen3.8-vllm.service}"
  : "${MAVI_CONFIGURE_DESKTOP:=1}"
else
  echo "ERROR: Invalid --preset '$PRESET' (expected standalone or codeploy)" >&2
  exit 2
fi

export MAVI_ENGINE_BACKEND="$BACKEND"
export MAVI_GATEWAY_PORT MAVI_UPSTREAM_PORT MAVI_ENGINE_UNIT MAVI_CONFIGURE_DESKTOP
: "${MAVI_USER:=mavi}"
user_home="$(eval echo "~$MAVI_USER" 2>/dev/null || echo "/home/$MAVI_USER")"
: "${MAVI_APP_DIR:=$REPO_ROOT}"
: "${MAVI_INFERENCE_ROOT:=$user_home/inference}"
: "${MAVI_MODEL_DIR:=$MAVI_INFERENCE_ROOT/models/liuxing}"
: "${MAVI_ADMIN_PORT:=20204}"
export MAVI_USER MAVI_APP_DIR MAVI_INFERENCE_ROOT MAVI_MODEL_DIR MAVI_ADMIN_PORT

echo "=========================================="
echo "  mavi-vllm Quick Deploy (RTX 40 / RTX 50)"
echo "=========================================="
echo "Preset:         $PRESET"
echo "Backend:        $MAVI_ENGINE_BACKEND"
echo "User / App:     $MAVI_USER / $MAVI_APP_DIR"
echo "Inference root: $MAVI_INFERENCE_ROOT"
echo "Model dir:      $MAVI_MODEL_DIR"
echo "Ports:          admin=$MAVI_ADMIN_PORT gateway=$MAVI_GATEWAY_PORT upstream=$MAVI_UPSTREAM_PORT"
echo ""

echo "[1/5] Detecting NVIDIA GPU architecture and compatibility..."
DETECT_ENV="$("$SCRIPT_DIR/detect-nvidia-gpu.sh" --env)"
eval "$DETECT_ENV"
"$SCRIPT_DIR/detect-nvidia-gpu.sh" --text
echo ""

# Apply VRAM-aware KV quantization defaults automatically on 16G cards unless overridden
if [ "$MAVI_ENGINE_BACKEND" = "llamacpp" ] && [ -n "${RECOMMENDED_LLAMA_CACHE_K:-}" ] && [ -z "${MAVI_LLAMA_CACHE_TYPE_K:-}" ]; then
  export MAVI_LLAMA_CACHE_TYPE_K="$RECOMMENDED_LLAMA_CACHE_K"
  export MAVI_LLAMA_CACHE_TYPE_V="$RECOMMENDED_LLAMA_CACHE_V"
  echo "[INFO] Auto-enabled llama.cpp KV cache quantization (${MAVI_LLAMA_CACHE_TYPE_K}) for ${CAPACITY_TIER}"
fi
if [ "$MAVI_ENGINE_BACKEND" = "vllm" ] && [ -n "${RECOMMENDED_VLLM_KV_DTYPE:-}" ] && [ -z "${MAVI_VLLM_KV_CACHE_DTYPE:-}" ]; then
  export MAVI_VLLM_KV_CACHE_DTYPE="$RECOMMENDED_VLLM_KV_DTYPE"
  echo "[INFO] Auto-enabled vLLM KV cache dtype (${MAVI_VLLM_KV_CACHE_DTYPE}) for ${CAPACITY_TIER}"
fi

echo "[2/5] Checking system build dependencies..."
APT_PKGS=(build-essential cmake libboost-dev libssl-dev libsqlite3-dev nlohmann-json3-dev python3-venv python3-dev git curl rsync ninja-build)
if [ "$INSTALL_APT" -eq 1 ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  [dry-run] apt-get update && apt-get install -y ${APT_PKGS[*]}"
  else
    apt-get update && apt-get install -y "${APT_PKGS[@]}"
  fi
else
  echo "  [info] Skipping apt install (pass --install-apt to install: ${APT_PKGS[*]})"
fi

echo "[3/5] Preparing model assets..."
if [ -n "$MODEL_SRC" ]; then
  PREP_ARGS=(--src "$MODEL_SRC" --dest "$MAVI_MODEL_DIR")
  [ "$MODEL_MOVE" -eq 1 ] && PREP_ARGS+=(--move) || PREP_ARGS+=(--copy)
  [ "$SKIP_HF_CONFIG" -eq 1 ] && PREP_ARGS+=(--skip-hf-config)
  [ "$DRY_RUN" -eq 1 ] && PREP_ARGS+=(--dry-run)
  bash "$SCRIPT_DIR/prepare-model-assets.sh" "${PREP_ARGS[@]}"
else
  echo "  [info] No --model-src provided; assuming weights already reside in $MAVI_MODEL_DIR"
fi

echo "[4/5] Building inference runtime ($MAVI_ENGINE_BACKEND)..."
if [ "$SKIP_RUNTIME_BUILD" -eq 1 ]; then
  echo "  [info] Skipped (--skip-runtime-build)"
elif [ "$MAVI_ENGINE_BACKEND" = "llamacpp" ]; then
  BUILD_ARGS=(--bundle-cuda-libs)
  [ -n "$DOCKER_CUDA_IMAGE" ] && BUILD_ARGS+=(--docker-image "$DOCKER_CUDA_IMAGE")
  [ "$DRY_RUN" -eq 1 ] && BUILD_ARGS+=(--dry-run)
  bash "$SCRIPT_DIR/build-llamacpp-cuda.sh" "${BUILD_ARGS[@]}"
else
  BUILD_ARGS=()
  [ "$DRY_RUN" -eq 1 ] && BUILD_ARGS+=(--dry-run)
  bash "$SCRIPT_DIR/build-vllm-gguf-plugin.sh" "${BUILD_ARGS[@]}"
fi

echo "[5/5] Installing mavi-vllm systemd services..."
INSTALL_ARGS=(--preset "$PRESET")
[ "$DRY_RUN" -eq 1 ] && INSTALL_ARGS+=(--dry-run)
bash "$SCRIPT_DIR/install-nvidia-rtx.sh" "${INSTALL_ARGS[@]}"

if [ "$VERIFY_AFTER" -eq 1 ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] Would run: bash $SCRIPT_DIR/verify-deployment.sh --admin-port $MAVI_ADMIN_PORT --gateway-port $MAVI_GATEWAY_PORT --upstream-port $MAVI_UPSTREAM_PORT"
  else
    bash "$SCRIPT_DIR/verify-deployment.sh" \
      --admin-port "$MAVI_ADMIN_PORT" \
      --gateway-port "$MAVI_GATEWAY_PORT" \
      --upstream-port "$MAVI_UPSTREAM_PORT"
  fi
else
  echo ""
  echo "Next: verify deployment end-to-end:"
  echo "  MAVI_API_KEY='<your-key>' bash scripts/verify-deployment.sh --admin-port $MAVI_ADMIN_PORT --gateway-port $MAVI_GATEWAY_PORT --upstream-port $MAVI_UPSTREAM_PORT"
fi
