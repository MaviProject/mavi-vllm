# NVIDIA RTX 40 Series (Ada Lovelace / SM 8.9) & RTX 50 Series (Blackwell / SM 12.0) Quick Deployment Guide

`mavi-vllm` natively supports both **NVIDIA RTX 40 Series (`SM 8.9`)** and **NVIDIA RTX 50 Series (`SM 12.0`)** GPUs across **`vLLM`** and **`llama.cpp` (CUDA)** inference backends, providing a one-command rapid deployment toolchain distilled from field deployments and debugging.

## 1. Architecture & Compatibility Matrix

| Series | Architecture | Compute Capability | Typical GPUs & VRAM | Min Driver | Recommended CUDA | Auto Capacity Tier (`MAVI_CAPACITY_TIER`) |
| --- | --- | --- | --- | --- | --- | --- |
| RTX 40 Series | Ada Lovelace | `8.9` (`sm_89`) | RTX 4060 Ti 16G / 4070 Ti SUPER 16G / 4080 SUPER 16G | `>= 525` | `12.8` / `13.0` | `nvidia-16g` |
| RTX 40 Series | Ada Lovelace | `8.9` (`sm_89`) | RTX 4090 24G / 4090 D 24G | `>= 525` | `12.8` / `13.0` | `nvidia-24g` (default) |
| RTX 40 Series | Ada Lovelace | `8.9` (`sm_89`) | RTX 4080 SUPER 32G | `>= 525` | `12.8` / `13.0` | `nvidia-32g` |
| RTX 40 Series | Ada Lovelace | `8.9` (`sm_89`) | RTX 4090 48G / RTX 6000 Ada 48G | `>= 525` | `12.8` / `13.0` | `nvidia-48g` |
| RTX 50 Series | Blackwell | `12.0` (`sm_120`) | RTX 5070 Ti 16G / RTX 5080 16G | `>= 570` | **`>= 12.8`** / `13.0` | `nvidia-16g` |
| RTX 50 Series | Blackwell | `12.0` (`sm_120`) | RTX 5090 32G / RTX 5090 D 32G | `>= 570` | **`>= 12.8`** / `13.0` | `nvidia-32g` |

> **Key Compatibility Notes (from Field Experience)**:
> - RTX 50 Series (`SM 12.0`) **requires NVIDIA Driver >= 570 and CUDA Toolkit >= 12.8** (CUDA 12.8 or 13.0 recommended). Running `sm_120`-only binaries on an RTX 40 (`sm_89`) GPU, or compiling for `sm_120` with CUDA <= 12.6, fails with `no kernel image is available for execution on the device`.
> - Building dual-architecture fatbins (`CMAKE_CUDA_ARCHITECTURES="89;120"`, `TORCH_CUDA_ARCH_LIST="8.9;12.0+PTX"`) produces a single binary that runs natively with zero JIT overhead on every RTX 40 and RTX 50 GPU.
> - Always place model weights on an **NVMe SSD** (e.g., `/opt/mavi-llm/models/liuxing` or `/home/mavi/inference/models/liuxing`) rather than HDD mounts (e.g., `/media/*/DataDisk`) to achieve ~8 s cold starts with `llama.cpp`.

## 2. VRAM Capacity Tiers (1 / 2 / 4 / 8 Concurrency Limits)

| Tier (`MAVI_CAPACITY_TIER`) | Aliases | 1-Way Max | 2-Way Max | 4-Way Max | 8-Way Max | Default KV Calibration |
| --- | --- | --- | --- | --- | --- | --- |
| `nvidia-16g` | `rtx40-16g`, `rtx50-16g` | `16384` | `8192` | `4096` | `1024` | `20480` |
| `nvidia-24g` (default) | `rtx40-24g` | `24576` | `12288` | `6144` | `1024` | `35659` |
| `nvidia-32g` | `rtx40-32g`, `rtx50-32g` | `32768` | `24576` | `12288` | `4096` | `65536` |
| `nvidia-48g` | `rtx40-48g`, `rtx50-48g` | `32768` | `32768` | `16384` | `8192` | `114688` |
| `strix-halo-64g` | — | `32768` | `32768` | `16384` | `8192` | `131072` |

## 3. One-Command Quick Deployment (`quick-deploy-rtx.sh`)

Pass `--dry-run` first on any host to inspect the detected GPU plan and generated systemd units without modifying the system.

### Scenario A: Co-Deployment Alongside `mavi-vision` (Low-Bandwidth / Field Hosts — `codeploy` + `llama.cpp` CUDA)

Highlights:
- Uses conflict-free ports (`admin=20204`, `gateway=18080`, `engine=18000`) and leaves existing port `80/8000` services, GDM, and Firefox policies untouched.
- Includes a port-occupancy preflight check (`ss`) so installation aborts safely if a target port is owned by another service.
- When the host has no local `nvcc`, `--docker-cuda-image` builds a dual-arch (`89;120`) `llama-server` inside a CUDA 12.8+ container and extracts `libcudart`/`libcublas` into `<MAVI_INFERENCE_ROOT>/cuda-libs/`.

```bash
# 1) Dry-run: verify GPU architecture, driver/CUDA versions, and generated systemd units
MAVI_USER=zt bash scripts/quick-deploy-rtx.sh \
  --preset codeploy \
  --model-src "$HOME/Desktop/qwen3-8-27b" \
  --move-models \
  --docker-cuda-image nvidia/cuda:12.8.1-devel-ubuntu24.04 \
  --dry-run

# 2) Execute full deployment (model normalization + hf-config + dual-arch build + service install)
sudo MAVI_USER=zt bash scripts/quick-deploy-rtx.sh \
  --preset codeploy \
  --install-apt \
  --model-src "/home/zt/Desktop/qwen3-8-27b" \
  --move-models \
  --docker-cuda-image nvidia/cuda:12.8.1-devel-ubuntu24.04
```

> If the host already has a local CUDA 12.8+ container image (such as a local `mavi-vision-dev:x86-fast` build image), pass it to `--docker-cuda-image` for completely offline compilation. If the host already has `nvcc >= 12.8` installed natively, omit `--docker-cuda-image`.

### Scenario B: Dedicated RTX 40 / RTX 50 Appliance (`standalone` + `vLLM`)

Highlights:
- Uses standard ports (`20204/80/8000`) and configures GNOME desktop autostart.
- `build-vllm-gguf-plugin.sh` automatically creates `cu13`/`cu12` symlinks (for FlashInfer JIT), applies `vLLM 0.33.0` / `transformers 5.x` + MTP compatibility patches (`patch-vllm-gguf-compat.py`), builds with `TORCH_CUDA_ARCH_LIST="8.9;12.0+PTX"`, and applies the GGUF loader memory patch (`patch-loader-memory.py`).

```bash
# 1) Dry-run preview
bash scripts/quick-deploy-rtx.sh \
  --preset standalone \
  --model-src /Volumes/ZHITAI/qwen3-8-27b \
  --dry-run

# 2) Execute deployment (assumes venv-vllm and vllm-gguf-plugin source directory are present)
sudo bash scripts/quick-deploy-rtx.sh \
  --preset standalone \
  --install-apt \
  --model-src /path/to/qwen3-8-27b
```

## 4. Post-Deploy End-to-End Verification (`verify-deployment.sh`)

Runs a complete smoke check without printing any API key: admin/gateway/engine `/health`, unauthenticated `401` enforcement, `/v1/models`, non-stream text latency, SSE streaming TTFT, multimodal PNG + `json_object` structured output, and GPU VRAM telemetry.

```bash
# Co-deployment verification (use --gateway-port 80 --upstream-port 8000 for standalone)
MAVI_API_KEY='<your-api-key>' bash scripts/verify-deployment.sh \
  --admin-port 20204 \
  --gateway-port 18080 \
  --upstream-port 18000
```

## 5. Toolchain Scripts & Tuning Environment Variables

| Script | Responsibility |
| --- | --- |
| `scripts/detect-nvidia-gpu.sh` | Detects RTX 40/50 compute capability, VRAM tier, and driver/CUDA compatibility (`--text`, `--env`, `--json`) |
| `scripts/prepare-model-assets.sh` | Normalizes GGUF filenames to `liuxing-*`, downloads missing `hf-config/` files with `hf-mirror.com` fallback, and validates GGUF magic bytes + JSON syntax |
| `scripts/build-llamacpp-cuda.sh` | Compiles dual-arch (`89;120`) `llama-server` natively or inside `--docker-image`, with `--bundle-cuda-libs` |
| `scripts/build-vllm-gguf-plugin.sh` | Creates CUDA symlinks, applies `patch-vllm-gguf-compat.py`, compiles for `8.9;12.0+PTX`, and applies `patch-loader-memory.py` |
| `scripts/install-nvidia-rtx.sh` | Builds `mavi-backend`, runs port-conflict preflight, and installs sudoers + systemd units (`--preset standalone\|codeploy`) |
| `scripts/quick-deploy-rtx.sh` | Single-entry orchestrator tying all steps together |
| `scripts/verify-deployment.sh` | Post-deploy E2E smoke test (health, auth, text, SSE TTFT, vision JSON) |

Useful tuning variables:
- `MAVI_LLAMA_CACHE_TYPE_K=q8_0` / `MAVI_LLAMA_CACHE_TYPE_V=q8_0`: Quantizes `llama.cpp` KV cache to reduce VRAM usage on 16G/24G GPUs (auto-enabled on 16G cards by `quick-deploy-rtx.sh`).
- `MAVI_VLLM_KV_CACHE_DTYPE=fp8`: Enables native FP8 KV cache on RTX 40 (SM 8.9) and RTX 50 (SM 12.0).
- `MAVI_VLLM_ATTENTION_BACKEND=FLASHINFER`: Explicitly selects the attention backend on Blackwell (SM 12.0) or specific vLLM builds.
- `MAVI_VLLM_ENFORCE_EAGER=0`: Enables CUDA Graphs on high-VRAM (32G/48G) cards.
- `MAVI_MAX_IMAGES_PER_PROMPT=3`: Allows multi-image prompts (e.g., `mavi-vision` 3-image secondary filtering).
- `MAVI_CUDA_VISIBLE_DEVICES=0` / `MAVI_NVIDIA_GPU_INDEX=0`: Pins both inference and telemetry to a specific GPU on multi-GPU systems.

## 6. Wiring `mavi-vision` Secondary Filtering (Co-Deployment)

When co-deployed alongside `mavi-vision` (`codeploy` preset):
1. Create a dedicated API key in the `mavi-vllm` console (e.g., `mavi-vision-secondary-filter`).
2. Back up `mavi-vision`'s existing `aiReview*` settings, then hot-reload via `POST http://127.0.0.1:8000/api/settings` (no container restart required):
   - `aiReviewEnabled=true`, `aiReviewProvider=openai`
   - `aiReviewApiUrl=http://127.0.0.1:18080/v1`, `aiReviewModel=liuxing`, `aiReviewApiKey=<dedicated key>`
3. Call `POST http://127.0.0.1:8000/api/ai-review/test` and confirm `ok: true`.
