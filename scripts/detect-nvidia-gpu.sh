#!/usr/bin/env bash
set -euo pipefail

# Detect NVIDIA GPU architecture (RTX 40 Ada SM 8.9 / RTX 50 Blackwell SM 12.0),
# VRAM capacity tier, driver/CUDA compatibility, and recommended build targets.

FORMAT="text"
while [ $# -gt 0 ]; do
  case "$1" in
    --env) FORMAT="env" ;;
    --json) FORMAT="json" ;;
    --text) FORMAT="text" ;;
    -h|--help)
      cat <<'EOF'
Usage: detect-nvidia-gpu.sh [--text|--env|--json]

Environment overrides:
  MAVI_NVIDIA_SMI           Path to nvidia-smi (default: nvidia-smi)
  MAVI_NVCC                 Path to nvcc (auto-detected if unset)
  MAVI_NVIDIA_GPU_INDEX     GPU index or UUID to inspect (default: first GPU)
  MAVI_CUDA_VISIBLE_DEVICES Fallback GPU selector if MAVI_NVIDIA_GPU_INDEX is unset
  MAVI_INFERENCE_ROOT       Optional inference root for venv CUDA discovery
  MAVI_PORTABLE_ARCHS       1 (default) builds fatbin for both SM 8.9 + SM 12.0 when CUDA >= 12.8;
                            0 builds only for the detected host GPU architecture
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

NVIDIA_SMI="${MAVI_NVIDIA_SMI:-nvidia-smi}"
PORTABLE="${MAVI_PORTABLE_ARCHS:-1}"
GPU_SELECTOR="${MAVI_NVIDIA_GPU_INDEX:-}"
if [ -z "$GPU_SELECTOR" ] && [ -n "${MAVI_CUDA_VISIBLE_DEVICES:-}" ]; then
  GPU_SELECTOR="${MAVI_CUDA_VISIBLE_DEVICES%%,*}"
fi

if ! command -v "$NVIDIA_SMI" >/dev/null 2>&1 && [ ! -x "$NVIDIA_SMI" ]; then
  echo "ERROR: nvidia-smi not found ($NVIDIA_SMI)" >&2
  exit 1
fi

SMI_ARGS=(
  --query-gpu=index,name,compute_cap,memory.total,driver_version
  --format=csv,noheader,nounits
)
if [ -n "$GPU_SELECTOR" ]; then
  SMI_ARGS+=(--id="$GPU_SELECTOR")
fi

SMI_LINE="$("$NVIDIA_SMI" "${SMI_ARGS[@]}" | head -n 1)"
if [ -z "$SMI_LINE" ]; then
  echo "ERROR: nvidia-smi returned no GPU information" >&2
  exit 1
fi

find_nvcc() {
  if [ -n "${MAVI_NVCC:-}" ]; then
    echo "$MAVI_NVCC"
    return
  fi
  if [ -n "${CUDA_HOME:-}" ] && [ -x "${CUDA_HOME}/bin/nvcc" ]; then
    echo "${CUDA_HOME}/bin/nvcc"
    return
  fi
  if command -v nvcc >/dev/null 2>&1; then
    command -v nvcc
    return
  fi
  if [ -x /usr/local/cuda/bin/nvcc ]; then
    echo /usr/local/cuda/bin/nvcc
    return
  fi
  if [ -n "${MAVI_INFERENCE_ROOT:-}" ]; then
    local found
    found="$(find "${MAVI_INFERENCE_ROOT}/venv-vllm/lib" -maxdepth 5 -path '*/nvidia/cu*/bin/nvcc' 2>/dev/null | sort -r | head -n 1 || true)"
    if [ -n "$found" ] && [ -x "$found" ]; then
      echo "$found"
      return
    fi
  fi
  echo ""
}

NVCC_BIN="$(find_nvcc)"
NVCC_OUTPUT=""
if [ -n "$NVCC_BIN" ] && { command -v "$NVCC_BIN" >/dev/null 2>&1 || [ -x "$NVCC_BIN" ]; }; then
  NVCC_OUTPUT="$("$NVCC_BIN" --version 2>/dev/null || true)"
fi

python3 - "$FORMAT" "$SMI_LINE" "$NVCC_BIN" "$NVCC_OUTPUT" "$PORTABLE" <<'PY'
import json
import re
import shlex
import sys

fmt, smi_line, nvcc_bin, nvcc_out, portable_flag = sys.argv[1:6]
portable = portable_flag != "0"

parts = [p.strip() for p in smi_line.split(",")]
if len(parts) < 5:
    sys.stderr.write(f"ERROR: unexpected nvidia-smi CSV output: {smi_line!r}\n")
    sys.exit(1)

gpu_index, gpu_name, compute_cap, mem_raw, driver_version = parts[:5]
vram_mib = int(float(mem_raw))

cap_match = re.match(r"^(\d+)\.(\d+)$", compute_cap)
cap_major, cap_minor = (int(cap_match.group(1)), int(cap_match.group(2))) if cap_match else (0, 0)
sm_numeric = f"{cap_major}{cap_minor}" if cap_match else ""

if cap_major == 12:
    arch_family = "blackwell"
    arch_label = f"Blackwell (SM {compute_cap})"
    gpu_series = "RTX 50" if "50" in gpu_name else "Blackwell"
    min_driver = 570
    min_cuda = (12, 8)
elif (cap_major, cap_minor) == (8, 9):
    arch_family = "ada"
    arch_label = "Ada Lovelace (SM 8.9)"
    gpu_series = "RTX 40" if "40" in gpu_name else "Ada"
    min_driver = 525
    min_cuda = (11, 8)
elif (cap_major, cap_minor) == (9, 0):
    arch_family = "hopper"
    arch_label = "Hopper (SM 9.0)"
    gpu_series = "Hopper"
    min_driver = 525
    min_cuda = (12, 0)
elif cap_major == 8:
    arch_family = "ampere"
    arch_label = f"Ampere (SM {compute_cap})"
    gpu_series = "RTX 30 / Ampere"
    min_driver = 470
    min_cuda = (11, 1)
else:
    arch_family = "other"
    arch_label = f"CUDA (SM {compute_cap})" if compute_cap else "Unknown"
    gpu_series = "NVIDIA"
    min_driver = 525
    min_cuda = (12, 0)

# VRAM capacity tier
if vram_mib >= 44000:
    capacity_tier = "nvidia-48g"
elif vram_mib >= 28000:
    capacity_tier = "nvidia-32g"
elif vram_mib >= 20000:
    capacity_tier = "nvidia-24g"
else:
    capacity_tier = "nvidia-16g"

# Parse driver major version
drv_match = re.match(r"^(\d+)", driver_version)
drv_major = int(drv_match.group(1)) if drv_match else 0

# Parse CUDA version from nvcc
cuda_match = re.search(r"release\s+(\d+)\.(\d+)", nvcc_out)
cuda_ver = (int(cuda_match.group(1)), int(cuda_match.group(2))) if cuda_match else None
cuda_version_str = f"{cuda_ver[0]}.{cuda_ver[1]}" if cuda_ver else ""

warnings = []
errors = []

if drv_major and drv_major < min_driver:
    errors.append(
        f"NVIDIA driver {driver_version} is below minimum {min_driver}.xx required for {arch_label}."
    )

cuda_supports_sm120 = (cuda_ver is None) or (cuda_ver >= (12, 8))
if cuda_ver is not None and cuda_ver < min_cuda:
    errors.append(
        f"CUDA Toolkit {cuda_version_str} is below minimum {min_cuda[0]}.{min_cuda[1]} required for {arch_label}."
    )

if portable and cuda_supports_sm120:
    cmake_cuda_archs = "89;120"
    torch_cuda_arch_list = "8.9;12.0+PTX"
elif arch_family == "blackwell":
    cmake_cuda_archs = sm_numeric or "120"
    torch_cuda_arch_list = f"{compute_cap}+PTX" if compute_cap else "12.0+PTX"
elif arch_family == "ada":
    cmake_cuda_archs = "89"
    torch_cuda_arch_list = "8.9+PTX"
    if portable and cuda_ver is not None and not cuda_supports_sm120:
        warnings.append(
            f"CUDA {cuda_version_str} < 12.8 cannot compile SM 12.0 (RTX 50); falling back to SM 8.9 only."
        )
else:
    cmake_cuda_archs = sm_numeric or "89"
    torch_cuda_arch_list = f"{compute_cap}+PTX" if compute_cap else "8.9+PTX"

# Recommended KV quantization hints for 16G/24G/32G RTX 40 & 50 (native FP8 & fast Q8_0)
recommended_llama_cache_k = "q8_0" if vram_mib < 28000 else ""
recommended_llama_cache_v = "q8_0" if vram_mib < 28000 else ""
recommended_vllm_kv_dtype = "fp8" if (arch_family in ("ada", "blackwell") and vram_mib < 28000) else ""

compat_ok = 0 if errors else 1

data = {
    "GPU_INDEX": gpu_index,
    "GPU_NAME": gpu_name,
    "GPU_SERIES": gpu_series,
    "GPU_ARCH_FAMILY": arch_family,
    "GPU_ARCH_LABEL": arch_label,
    "GPU_COMPUTE_CAP": compute_cap,
    "GPU_SM": sm_numeric,
    "GPU_VRAM_MIB": vram_mib,
    "GPU_DRIVER": driver_version,
    "NVCC_BIN": nvcc_bin,
    "CUDA_VERSION": cuda_version_str,
    "CAPACITY_TIER": capacity_tier,
    "CMAKE_CUDA_ARCHITECTURES": cmake_cuda_archs,
    "TORCH_CUDA_ARCH_LIST": torch_cuda_arch_list,
    "RECOMMENDED_LLAMA_CACHE_K": recommended_llama_cache_k,
    "RECOMMENDED_LLAMA_CACHE_V": recommended_llama_cache_v,
    "RECOMMENDED_VLLM_KV_DTYPE": recommended_vllm_kv_dtype,
    "CUDA_COMPAT_OK": compat_ok,
    "WARNINGS": warnings,
    "ERRORS": errors,
}

if fmt == "json":
    print(json.dumps(data, ensure_ascii=False, indent=2))
elif fmt == "env":
    for key in (
        "GPU_INDEX",
        "GPU_NAME",
        "GPU_SERIES",
        "GPU_ARCH_FAMILY",
        "GPU_ARCH_LABEL",
        "GPU_COMPUTE_CAP",
        "GPU_SM",
        "GPU_VRAM_MIB",
        "GPU_DRIVER",
        "NVCC_BIN",
        "CUDA_VERSION",
        "CAPACITY_TIER",
        "CMAKE_CUDA_ARCHITECTURES",
        "TORCH_CUDA_ARCH_LIST",
        "RECOMMENDED_LLAMA_CACHE_K",
        "RECOMMENDED_LLAMA_CACHE_V",
        "RECOMMENDED_VLLM_KV_DTYPE",
        "CUDA_COMPAT_OK",
    ):
        print(f"{key}={shlex.quote(str(data[key]))}")
    if warnings:
        print(f"GPU_WARNINGS={shlex.quote(' | '.join(warnings))}")
    if errors:
        print(f"GPU_ERRORS={shlex.quote(' | '.join(errors))}")
else:
    print(f"GPU [{gpu_index}]: {gpu_name}")
    print(f"Architecture: {arch_label} ({gpu_series}, family={arch_family})")
    print(f"VRAM: {vram_mib} MiB ({vram_mib / 1024:.1f} GiB) -> Capacity Tier: {capacity_tier}")
    print(f"Driver: {driver_version} (min required: {min_driver}.xx)")
    print(f"CUDA nvcc: {cuda_version_str or 'not found'}" + (f" ({nvcc_bin})" if nvcc_bin else ""))
    print(f"CMake CUDA Archs: {cmake_cuda_archs}")
    print(f"PyTorch CUDA Arch List: {torch_cuda_arch_list}")
    for w in warnings:
        print(f"WARNING: {w}")
    for e in errors:
        print(f"ERROR: {e}")

if errors:
    sys.exit(2)
PY
