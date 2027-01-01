# AMD Strix Halo (`gfx1151`) + `llama.cpp` Adaptation Guide

While preserving full NVIDIA (`vLLM` and `llama.cpp` CUDA) compatibility, this branch adds native `llama.cpp` (Vulkan RADV and ROCm HIP) backend and AMD DRM GPU telemetry support for **AMD Strix Halo (`gfx1151` / RDNA 3.5)** unified-memory workstations.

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
   - Automatically configures `/etc/default/grub` (`amdgpu.gttsize`, `ttm.pages_limit`, `ttm.page_pool_size`) so `BIOS VRAM + Linux GTT = 96 GiB` (e.g., `64 GiB VRAM + 32 GiB GTT = 96 GiB`, leaving ~62 GiB host RAM for the OS and optional CPU-mapped embedding/PLE tables without OOM risk). **Note:** avoid setting BIOS UMA statically to 96 GiB when using large CPU-mapped embedding/PLE tables, as the remaining ~30 GiB host RAM can be tight for desktop and runtime overhead.
   - Installs `mavi-performance-profile.service` to persist `powerprofilesctl set performance` across reboots, masks desktop sleep/suspend targets (`MAVI_DISABLE_SLEEP=1`), and defaults to `--cache-type-k q8_0 --cache-type-v q8_0` to reduce high-concurrency KV footprint and P95 tail latency.
   - Configures optional GDM3 autologin (`MAVI_ENABLE_AUTOLOGIN=1`), GNOME autostart (`~/.config/autostart/mavi-vllm-platform.desktop`), desktop shortcut, and `/etc/firefox/policies/policies.json` to open `http://127.0.0.1:20204/` automatically on boot.

## Directory Layout (Default User: `${MAVI_USER:-${SUDO_USER:-mavi}}`)

- Platform repository: `~/mavi-vllm-platform`
- Inference binary: `~/inference/llama.cpp/build[-rocm]/bin/llama-server`
- Model directory: `~/inference/models/liuxing` (override via `MAVI_MODEL_DIR`; automatically discovers primary `.gguf`, optional `mmproj*.gguf`, `mtp*.gguf`, and `engram/*.gguf_file` assets)

## Key Environment Variables

| Variable | Default | Description |
| --- | --- | --- |
| `MAVI_ENGINE_BACKEND` | `vllm` (`llamacpp` on AMD) | Selects the inference backend |
| `MAVI_ENGINE_UNIT` | `qwen3.8-vllm.service` (`mavi-llamacpp.service` on AMD) | Inference systemd unit name |
| `MAVI_CAPACITY_TIER` | unset (`strix-halo-96g` on AMD) | VRAM / unified GPU memory capacity tier |
| `MAVI_LLAMA_SERVER` | `<MAVI_INFERENCE_ROOT>/llama.cpp/build[-rocm]/bin/llama-server` | Path to `llama-server` (auto-prefers ROCm when built) |
| `MAVI_MODEL_DIR` | `<MAVI_INFERENCE_ROOT>/models/liuxing` | Model weight directory |
| `MAVI_LLAMA_DEVICE` | unset (`ROCm0` / `Vulkan0` on AMD) | Explicit hardware device binding |
| `MAVI_LLAMA_ACCEL` | auto (`rocm` if built, else `vulkan`) | Selects ROCm HIP or Vulkan RADV backend |
| `MAVI_LLAMA_CACHE_REUSE` | `256` (in AMD installer) | Minimum token prefix length for KV slot cache reuse (`0` to disable) |
| `MAVI_ENABLE_MTP` | `1` | Enables MTP speculative decoding (`0` to disable) |

## Build, Test & Install

```bash
# Optional: build ROCm 7.2.4 HIP + rocWMMA llama-server for gfx1151
sudo bash scripts/build-llamacpp-rocm.sh

# Isolated build and unit tests
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=ON
cmake --build build --parallel "$(nproc)"
ctest --test-dir build --output-on-failure

# Install on target Ubuntu workstation
sudo bash scripts/install-amd-strix-halo.sh
```
