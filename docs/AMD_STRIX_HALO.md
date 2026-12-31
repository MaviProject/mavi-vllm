# AMD Strix Halo (`gfx1151`) + `llama.cpp` Adaptation Guide

While preserving full NVIDIA (`vLLM` and `llama.cpp` CUDA) compatibility, this branch adds native `llama.cpp` Vulkan backend and AMD DRM GPU telemetry support for **AMD Ryzen AI Max+ 395 / Radeon 8060S (`gfx1151`)** 128 GB unified-memory workstations, defaulting to **`Qwen4-35B-A3B` (`UD-Q4_K_XL` + PLE Q8 + `mmproj-BF16`)**.

## Key Changes

1. **AMD DRM / hwmon GPU Telemetry Fallback** (`backend/runtime.cpp`)
   - Keeps `nvidia-smi` as the primary probe; when no NVIDIA GPU is present, scans `/sys/class/drm/card*/device` (`vendor == 0x1002`, or overridden via `MAVI_AMDGPU_DRM_PATH`) to read VRAM total/used, GPU utilization, temperature, and power draw in the same MiB / °C / W units used by the console.
2. **Dual Prometheus Metrics Parsing** (`backend/runtime.cpp`)
   - Parses both `vllm:*` and `llamacpp:*` metrics from `/metrics`, reporting live queue depth, KV cache usage ratio, prompt/generation throughput, and speculative decoding acceptance rate.
3. **`llama-server` Engine Launcher** (`backend/runtime.cpp`)
   - Enabled via `MAVI_ENGINE_BACKEND=llamacpp`; wires `--model`, `--ple ... -ot per_layer_token_embd=CPU` (when applicable), `--mmproj`, `--image-min-tokens`, `--image-max-tokens`, `--parallel`, `--ctx-size`, `--flash-attn on`, `--jinja`, `--metrics`, `--api-key`, and built-in MTP (`--spec-type draft-mtp`).
   - Defaults `GGML_VK_VISIBLE_DEVICES=0` (and supports `MAVI_LLAMA_DEVICE=Vulkan0`) so Vulkan binds to the hardware GPU instead of falling back to CPU `llvmpipe`.
4. **Strix Halo 64G / 96G Unified Memory Tiers & Configurable Engine Unit** (`backend/store.hpp`, `backend/store.cpp`, `backend/runtime.cpp`)
   - `MAVI_CAPACITY_TIER=strix-halo-96g` (default in installer) activates 96 GiB unified GPU memory limits (`65536 / 32768 / 16384 / 8192` tokens across `1 / 2 / 4 / 8` concurrency, `default_kv_tokens=196608`); `strix-halo-64g` remains supported for 64 GiB static VRAM setups.
   - `MAVI_AMDGPU_INCLUDE_GTT=1` reports combined `VRAM + GTT` capacity and usage in the management console so unified-memory Strix Halo systems reflect the full 96 GiB GPU memory pool.
   - `MAVI_ENGINE_UNIT` allows customizing the engine systemd unit name (`mavi-llamacpp.service` in the Strix Halo installer).
5. **Dedicated Installer, 96G Kernel Tuning & Desktop Autostart** (`scripts/install-amd-strix-halo.sh`)
   - Requires no NVIDIA/CUDA stack or `vllm-gguf-plugin`; adds the service user to `render` and `video` groups, installs the three systemd units, and starts inference once verified weights and `llama-server` are present.
   - Automatically configures `/etc/default/grub` (`amdgpu.gttsize`, `ttm.pages_limit`, `ttm.page_pool_size`) so `BIOS VRAM + Linux GTT = 96 GiB` (e.g., `64 GiB VRAM + 32 GiB GTT = 96 GiB`, leaving ~62 GiB host RAM for Qwen4's 20.3 GiB PLE lookup table and Ubuntu without OOM risk). **Note:** avoid setting BIOS UMA statically to 96 GiB when running Qwen4-35B-A3B with PLE Q8_0, because the remaining ~30 GiB host RAM is tight for the 20.3 GiB PLE table plus desktop overhead.
   - Installs `mavi-performance-profile.service` to persist `powerprofilesctl set performance` across reboots, and defaults to `--cache-type-k q8_0 --cache-type-v q8_0` to reduce high-concurrency KV footprint and P95 tail latency.
   - Configures optional GDM3 autologin (`MAVI_ENABLE_AUTOLOGIN=1`), GNOME autostart (`~/.config/autostart/mavi-vllm-platform.desktop`), desktop shortcut, and `/etc/firefox/policies/policies.json` to open `http://127.0.0.1:20204/` automatically on boot.

## Directory Layout (Default User: `meteor`)

- Platform repository: `/home/meteor/mavi-vllm-platform`
- Inference binary: `/home/meteor/inference/llama.cpp/build/bin/llama-server`
- Model directory: `/home/meteor/models/Qwen4-35B-A3B-GGUF`
  - `UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf`
  - `engram/Qwen4-35B-A3B-engram-Q8_0.gguf_file`
  - `mmproj-BF16.gguf`

## Key Environment Variables

| Variable | Default | Description |
| --- | --- | --- |
| `MAVI_ENGINE_BACKEND` | `vllm` (`llamacpp` on AMD) | Selects the inference backend |
| `MAVI_ENGINE_UNIT` | `qwen3.8-vllm.service` (`mavi-llamacpp.service` on AMD) | Inference systemd unit name |
| `MAVI_CAPACITY_TIER` | unset (`strix-halo-64g` on AMD) | VRAM capacity tier |
| `MAVI_LLAMA_SERVER` | `<MAVI_INFERENCE_ROOT>/llama.cpp/build/bin/llama-server` | Path to `llama-server` |
| `MAVI_MODEL_DIR` | `/home/meteor/models/Qwen4-35B-A3B-GGUF` | Model weight directory |
| `MAVI_LLAMA_DEVICE` | unset (`Vulkan0` on AMD) | Explicit hardware device binding (`Vulkan0` or `ROCm0`) |
| `MAVI_LLAMA_ACCEL` | `vulkan` (`rocm` optional) | Selects Vulkan RADV or ROCm HIP (`build-rocm/bin/llama-server`) |
| `MAVI_LLAMA_CACHE_REUSE` | `256` (in AMD installer) | Minimum token prefix length for KV slot cache reuse (`0` to disable) |
| `MAVI_ENABLE_MTP` | `1` | Enables MTP speculative decoding (`0` to disable) |

## Accelerated 3-Stage Image Filtering Pipeline

For high-throughput secondary image filtering, use [scripts/image_filter_pipeline.py](../scripts/image_filter_pipeline.py):

- **Stage 0 (CPU parallel, zero GPU)**: rejects corrupt, undersized, dark/overexposed, flat, blurry (Laplacian variance), and near-duplicate (dHash) images in milliseconds on the idle 16-core Zen 5 CPU.
- **Stage 1 (`512×512` 32px-aligned JPEG Q85)**: screens remaining images concurrently via `/v1/chat/completions` with a fixed system prompt prefix (`--cache-reuse 256`) and ultra-compact JSON output (`{"p":0|1|2,"c":"..."}`).
- **Stage 2 (`1024×1024` JPEG Q90)**: escalates only borderline (`p=2`) images for full-detail review.

```bash
python3 scripts/image_filter_pipeline.py /path/to/images \
  --gateway http://127.0.0.1:80 --api-key "<API_KEY>" \
  --concurrency 4 --output-jsonl /tmp/filter_results.jsonl
```

## Build, Test & Install

```bash
# Isolated build and unit tests
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=ON
cmake --build build --parallel "$(nproc)"
ctest --test-dir build --output-on-failure

# Install on target Ubuntu workstation
sudo bash scripts/install-amd-strix-halo.sh
```
