#!/usr/bin/env bash
set -euo pipefail

# Build llama.cpp (llama-server) with AMD ROCm HIP + rocWMMA FlashAttention
# for AMD Strix Halo (RDNA 3.5, gfx1151).
# Uses aria2c multi-connection acceleration to populate /var/cache/apt/archives
# before apt-get installs the minimal userspace ROCm HIP toolchain (no amdgpu-dkms).

ROCM_VERSION="${MAVI_ROCM_VERSION:-7.2.4}"
INFERENCE_ROOT="${MAVI_INFERENCE_ROOT:-/home/${SUDO_USER:-mavi}/inference}"
LLAMA_SRC="${MAVI_LLAMA_SRC:-$INFERENCE_ROOT/llama.cpp}"
LLAMA_BUILD="${MAVI_LLAMA_BUILD:-$LLAMA_SRC/build-rocm}"
AMDGPU_TARGETS="${MAVI_AMDGPU_TARGETS:-gfx1151}"
BUILD_JOBS="${MAVI_BUILD_JOBS:-$(nproc)}"
INSTALL_TOOLCHAIN="${MAVI_INSTALL_ROCM_TOOLCHAIN:-1}"
DRY_RUN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --skip-install) INSTALL_TOOLCHAIN=0 ;;
    -h|--help)
      cat <<'EOF'
Usage: build-llamacpp-rocm.sh [--dry-run] [--skip-install]

Environment variables:
  MAVI_ROCM_VERSION           ROCm apt version (default: 7.2.4)
  MAVI_INFERENCE_ROOT         Inference root (default: /home/${SUDO_USER:-mavi}/inference)
  MAVI_LLAMA_SRC              llama.cpp source dir (default: $MAVI_INFERENCE_ROOT/llama.cpp)
  MAVI_LLAMA_BUILD            CMake build dir (default: $MAVI_LLAMA_SRC/build-rocm)
  MAVI_AMDGPU_TARGETS         ROCm target arch (default: gfx1151)
  MAVI_BUILD_JOBS             Parallel ninja jobs (default: nproc)
  MAVI_INSTALL_ROCM_TOOLCHAIN 1 (default) installs minimal ROCm HIP userspace packages
EOF
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

echo "=== llama.cpp ROCm HIP Build Plan ==="
echo "ROCm version:   $ROCM_VERSION"
echo "Source dir:     $LLAMA_SRC"
echo "Build dir:      $LLAMA_BUILD"
echo "Target arch:    $AMDGPU_TARGETS"
echo "Parallel jobs:  $BUILD_JOBS"

if [ "$DRY_RUN" -eq 1 ]; then
  exit 0
fi

PKGS=(hip-dev rocm-device-libs rocblas-dev hipblas-dev rocwmma-dev rocm-cmake rocminfo)

if [ "$INSTALL_TOOLCHAIN" -eq 1 ] && [ ! -x /opt/rocm/lib/llvm/bin/clang++ ]; then
  if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Installing ROCm userspace packages requires root (run with sudo)." >&2
    exit 1
  fi
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -f /etc/apt/keyrings/rocm.gpg ]; then
    curl -fsSL https://repo.radeon.com/rocm/rocm.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/rocm.gpg
    chmod 0644 /etc/apt/keyrings/rocm.gpg
  fi
  cat > /etc/apt/sources.list.d/rocm.list <<REPO
deb [arch=amd64 signed-by=/etc/apt/keyrings/rocm.gpg] https://repo.radeon.com/rocm/apt/${ROCM_VERSION} noble main
REPO
  cat > /etc/apt/preferences.d/rocm-pin-600 <<PIN
Package: *
Pin: release o=repo.radeon.com
Pin-Priority: 600
PIN
  apt-get update -qq

  if command -v aria2c >/dev/null 2>&1; then
    echo "Pre-fetching ROCm .deb packages with aria2c (16 connections)..."
    urilist="$(mktemp)"
    apt-get --print-uris -y --no-install-recommends install "${PKGS[@]}" 2>/dev/null \
      | awk "/^'http/{gsub(/\x27/,\"\",\$1); print \$1 \"\n  out=\" \$2}" > "$urilist"
    if [ -s "$urilist" ]; then
      aria2c -c -x 16 -s 16 -j 4 -k 2M --file-allocation=none \
        --dir=/var/cache/apt/archives -i "$urilist"
    fi
    rm -f "$urilist"
  fi
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${PKGS[@]}"
fi

export PATH="/opt/rocm/bin:/opt/rocm/llvm/bin:$PATH"
export ROCM_PATH=/opt/rocm
export HIP_PATH=/opt/rocm
export HIPCXX=/opt/rocm/lib/llvm/bin/clang++

/opt/rocm/bin/rocminfo | grep -E "Name:|Marketing Name:|gfx1151" | head -n 12 || true

rm -rf "$LLAMA_BUILD"
cmake -S "$LLAMA_SRC" -B "$LLAMA_BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DGGML_HIP=ON \
  -DAMDGPU_TARGETS="$AMDGPU_TARGETS" \
  -DGGML_HIP_ROCWMMA_FATTN=ON \
  -DCMAKE_HIP_FLAGS="--rocm-path=/opt/rocm" \
  -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_EXAMPLES=OFF \
  -DLLAMA_BUILD_UI=OFF \
  -DLLAMA_USE_PREBUILT_UI=OFF \
  -DLLAMA_BUILD_APP=OFF

cmake --build "$LLAMA_BUILD" --target llama-server --parallel "$BUILD_JOBS"
echo "ROCM_BUILD_SUCCESS: $LLAMA_BUILD/bin/llama-server"
"$LLAMA_BUILD/bin/llama-server" --list-devices || true
