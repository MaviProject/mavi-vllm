#!/usr/bin/env bash
set -euo pipefail

# Build llama.cpp (llama-server) with NVIDIA CUDA support for RTX 40 (SM 8.9)
# and RTX 50 (SM 12.0) architectures.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=0
BUNDLE_CUDA_LIBS=0
DOCKER_IMAGE="${MAVI_CUDA_DOCKER_IMAGE:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --bundle-cuda-libs) BUNDLE_CUDA_LIBS=1 ;;
    --docker-image) DOCKER_IMAGE="$2"; BUNDLE_CUDA_LIBS=1; shift ;;
    -h|--help)
      cat <<'EOF'
Usage: build-llamacpp-cuda.sh [--dry-run] [--bundle-cuda-libs] [--docker-image <cuda-devel-image>]

Environment variables:
  MAVI_INFERENCE_ROOT     Inference root (default: /opt/mavi-llm/inference)
  MAVI_LLAMA_SRC          llama.cpp source directory (default: $MAVI_INFERENCE_ROOT/llama.cpp)
  MAVI_LLAMA_BUILD        CMake build directory (default: $MAVI_LLAMA_SRC/build)
  MAVI_CUDA_ARCHS         CMake CUDA architectures override (default: auto, "89;120" on CUDA >= 12.8)
  MAVI_PORTABLE_ARCHS     1 (default) builds dual SM 8.9 + SM 12.0 fatbin; 0 targets local GPU only
  MAVI_BUILD_JOBS         Parallel build jobs (default: nproc)
  MAVI_CUDA_LIB_DIR       Destination when --bundle-cuda-libs is set (default: $MAVI_INFERENCE_ROOT/cuda-libs)
  MAVI_CUDA_DOCKER_IMAGE  Optional Docker CUDA devel image (e.g. nvidia/cuda:12.8.1-devel-ubuntu24.04)
                          when host lacks nvcc; automatically enables --bundle-cuda-libs
  MAVI_NVCC               Explicit nvcc path override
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

INFERENCE_ROOT="${MAVI_INFERENCE_ROOT:-/opt/mavi-llm/inference}"
LLAMA_SRC="${MAVI_LLAMA_SRC:-$INFERENCE_ROOT/llama.cpp}"
LLAMA_BUILD="${MAVI_LLAMA_BUILD:-$LLAMA_SRC/build}"
CUDA_LIB_DIR="${MAVI_CUDA_LIB_DIR:-$INFERENCE_ROOT/cuda-libs}"
BUILD_JOBS="${MAVI_BUILD_JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"

CUDA_ARCHS="${MAVI_CUDA_ARCHS:-}"
NVCC_BIN="${MAVI_NVCC:-}"
CUDA_VERSION=""

if [ -z "$CUDA_ARCHS" ]; then
  if DETECT_ENV="$("$SCRIPT_DIR/detect-nvidia-gpu.sh" --env 2>/dev/null)"; then
    eval "$DETECT_ENV"
    CUDA_ARCHS="$CMAKE_CUDA_ARCHITECTURES"
    [ -z "$NVCC_BIN" ] && NVCC_BIN="${NVCC_BIN:-}"
  else
    # Allow building inside a headless CUDA container where nvidia-smi is absent
    CUDA_ARCHS="89;120"
  fi
fi

if [ -z "$NVCC_BIN" ]; then
  if [ -n "${CUDA_HOME:-}" ] && [ -x "${CUDA_HOME}/bin/nvcc" ]; then
    NVCC_BIN="${CUDA_HOME}/bin/nvcc"
  elif command -v nvcc >/dev/null 2>&1; then
    NVCC_BIN="$(command -v nvcc)"
  elif [ -x /usr/local/cuda/bin/nvcc ]; then
    NVCC_BIN=/usr/local/cuda/bin/nvcc
  fi
fi

if [ -n "$NVCC_BIN" ] && { command -v "$NVCC_BIN" >/dev/null 2>&1 || [ -x "$NVCC_BIN" ]; }; then
  CUDA_VERSION="$("$NVCC_BIN" --version 2>/dev/null | sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1)"
fi

# Verify CUDA >= 12.8 whenever Blackwell SM 12.0 (120) is requested
if echo ";$CUDA_ARCHS;" | grep -Eq ';12[0-9](-real|-virtual)?;' && [ -n "$CUDA_VERSION" ]; then
  CUDA_MAJOR="${CUDA_VERSION%%.*}"
  CUDA_MINOR="${CUDA_VERSION#*.}"
  if [ "$CUDA_MAJOR" -lt 12 ] || { [ "$CUDA_MAJOR" -eq 12 ] && [ "$CUDA_MINOR" -lt 8 ]; }; then
    echo "ERROR: Target CUDA architectures '$CUDA_ARCHS' include Blackwell (SM 12.0 / RTX 50 series), which requires CUDA Toolkit >= 12.8, but found nvcc $CUDA_VERSION ($NVCC_BIN)." >&2
    echo "Hint: Upgrade to CUDA 12.8+ / 13.0, or set MAVI_CUDA_ARCHS=89 for RTX 40 series only." >&2
    exit 2
  fi
fi

CMAKE_ARGS=(
  -S "$LLAMA_SRC"
  -B "$LLAMA_BUILD"
  -DCMAKE_BUILD_TYPE=Release
  -DGGML_CUDA=ON
  -DGGML_CUDA_NCCL=OFF
  -DGGML_CUDA_FA_ALL_QUANTS=ON
  -DCMAKE_CUDA_ARCHITECTURES="$CUDA_ARCHS"
  -DLLAMA_BUILD_TESTS=OFF
  -DLLAMA_BUILD_EXAMPLES=OFF
  -DLLAMA_BUILD_SERVER=ON
  -DLLAMA_BUILD_UI=OFF
  -DLLAMA_USE_PREBUILT_UI=OFF
)

if [ -n "$NVCC_BIN" ]; then
  CMAKE_ARGS+=(-DCMAKE_CUDA_COMPILER="$NVCC_BIN")
fi

echo "=== llama.cpp CUDA Build Plan ==="
echo "Source:            $LLAMA_SRC"
echo "Build dir:         $LLAMA_BUILD"
echo "Docker CUDA image: ${DOCKER_IMAGE:-<host toolchain>}"
echo "nvcc:              ${NVCC_BIN:-auto} (CUDA ${CUDA_VERSION:-unknown})"
echo "CUDA Archs:        $CUDA_ARCHS"
echo "Parallel jobs:     $BUILD_JOBS"
echo "Bundle CUDA libs:  $BUNDLE_CUDA_LIBS"
echo "Configure cmd:     cmake ${CMAKE_ARGS[*]}"
echo "Build cmd:         cmake --build $LLAMA_BUILD --target llama-server --parallel $BUILD_JOBS"

if [ "$DRY_RUN" -eq 1 ]; then
  exit 0
fi

if [ ! -f "$LLAMA_SRC/CMakeLists.txt" ]; then
  echo "ERROR: llama.cpp source not found at $LLAMA_SRC" >&2
  exit 1
fi

if [ -n "$DOCKER_IMAGE" ]; then
  mkdir -p "$LLAMA_BUILD" "$CUDA_LIB_DIR"
  docker run --rm \
    -u "$(id -u):$(id -g)" \
    -v "$LLAMA_SRC:/src" \
    -v "$LLAMA_BUILD:/build" \
    -v "$CUDA_LIB_DIR:/cuda-libs" \
    "$DOCKER_IMAGE" \
    bash -lc "set -euo pipefail
      cmake -S /src -B /build \
        -DCMAKE_BUILD_TYPE=Release \
        -DGGML_CUDA=ON \
        -DGGML_CUDA_NCCL=OFF \
        -DGGML_CUDA_FA_ALL_QUANTS=ON \
        -DCMAKE_CUDA_ARCHITECTURES='${CUDA_ARCHS}' \
        -DLLAMA_BUILD_TESTS=OFF \
        -DLLAMA_BUILD_EXAMPLES=OFF \
        -DLLAMA_BUILD_SERVER=ON \
        -DLLAMA_BUILD_UI=OFF \
        -DLLAMA_USE_PREBUILT_UI=OFF
      cmake --build /build --target llama-server --parallel '${BUILD_JOBS}'
      for libdir in /usr/local/cuda/lib64 /usr/local/cuda/targets/x86_64-linux/lib /usr/local/cuda/lib; do
        if [ -d \"\$libdir\" ]; then
          for pattern in 'libcudart.so.*' 'libcublas.so.*' 'libcublasLt.so.*'; do
            for f in \"\$libdir\"/\$pattern; do
              [ -e \"\$f\" ] && cp -a \"\$f\" /cuda-libs/
            done
          done
        fi
      done"
  echo "Built llama-server inside $DOCKER_IMAGE and bundled CUDA libs into $CUDA_LIB_DIR"
  exit 0
fi

cmake "${CMAKE_ARGS[@]}"
cmake --build "$LLAMA_BUILD" --target llama-server --parallel "$BUILD_JOBS"

if [ "$BUNDLE_CUDA_LIBS" -eq 1 ]; then
  CUDA_ROOT=""
  if [ -n "$NVCC_BIN" ]; then
    CUDA_ROOT="$(cd "$(dirname "$NVCC_BIN")/.." && pwd)"
  elif [ -d /usr/local/cuda ]; then
    CUDA_ROOT=/usr/local/cuda
  fi
  if [ -n "$CUDA_ROOT" ]; then
    mkdir -p "$CUDA_LIB_DIR"
    for libdir in "$CUDA_ROOT/lib64" "$CUDA_ROOT/targets/x86_64-linux/lib" "$CUDA_ROOT/lib"; do
      if [ -d "$libdir" ]; then
        for pattern in 'libcudart.so.*' 'libcublas.so.*' 'libcublasLt.so.*'; do
          for f in "$libdir"/$pattern; do
            [ -e "$f" ] && cp -a "$f" "$CUDA_LIB_DIR/"
          done
        done
      fi
    done
    echo "Bundled CUDA runtime libraries into $CUDA_LIB_DIR"
  fi
fi

echo "Built llama-server successfully: $LLAMA_BUILD/bin/llama-server"
