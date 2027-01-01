---
name: mavi-inference
description: Modify mavi-vllm inference runtime behavior, including systemd lifecycle control, config save/apply, concurrency and context capacity tiers, KV calibration, GPU telemetry, and vLLM / llama.cpp GGUF+MTP launch parameters.
---

# Inference Runtime & Capacity

## From Save to Ready

1. `Admin::settings` in [backend/admin.cpp](../../backend/admin.cpp) validates integer concurrency `1–8`, integer context length, and `Store::capacity(n).max_context`. It compares desired vs. applied concurrency/context and automatically submits a restart when the engine is `running` or `loading` and `apply_restart=true`.
2. `Admin` serializes config and lifecycle operations. `Runtime::control` in [backend/runtime.cpp](../../backend/runtime.cpp) executes `sudo -n systemctl <action> <unit> --no-block`, running `reset-failed` before `start` or `restart`. Boot autostart maps to `enable`/`disable`, independent of start/stop.
3. `launch_engine` reads desired config, persists `applied_config` (`concurrency`, `context_length`, `image_max_pixels`), and replaces the process via `execv` with `vllm serve` or `llama-server`. Readiness is determined by engine `/health`.
4. `Runtime::monitor` combines `/health` and `systemd` state into `running`, `loading`, `stopping`, `error`, or `stopped`. It polls `nvidia-smi` (including `compute_cap` mapped to architecture labels such as `Ada Lovelace (SM 8.9)` and `Blackwell (SM 12.0)`), falls back to AMD DRM `/sys/class/drm` on Strix Halo, reads `/proc` stats, and scrapes `/metrics` (both `vllm:*` and `llamacpp:*` metrics) to update snapshots, SQLite `samples`, and measured KV capacity. Metrics scrape failures do not demote a healthy engine.

## Capacity Tiers & Launch Constraints

- `envelope` in [backend/store.cpp](../../backend/store.cpp) interpolates total token budgets between anchor concurrency levels `1/2/4/8` and divides by concurrency. Capacity tiers are selected via `MAVI_CAPACITY_TIER`:
  - `nvidia-16g` (`rtx40-16g`, `rtx50-16g`): `16384 / 8192 / 4096 / 1024`
  - `nvidia-24g` (default / `rtx40-24g`): `24576 / 12288 / 6144 / 1024`
  - `nvidia-32g` (`rtx40-32g`, `rtx50-32g`): `32768 / 24576 / 12288 / 4096`
  - `nvidia-48g` (`rtx40-48g`, `rtx50-48g`): `32768 / 32768 / 16384 / 8192`
  - `strix-halo-64g`: `32768 / 32768 / 16384 / 8192`
- `profile` tightens bounds using measured or estimated KV capacity (`85% / n` for max, `75% / n` floored to 1024 for recommended, clamped by `[1024, envelope]`). `calibration` holds the latest reading while `capacity_profiles` stores only readings taken at/above tier bounds so small-context runs never overwrite large-context references. When modifying this math, verify `/api/recommendations`, `/api/settings`, and frontend upper-bound hints together.
- `image_max_pixels` scales down with context (`262144` at 1K, capped at `1048576`).
  - **`vLLM` backend**: auto-detects `CUDA_HOME` (`MAVI_CUDA_HOME` → `venv-vllm/lib/python*/site-packages/nvidia/{cu13,cu12}` → `/usr/local/cuda`), supports `MAVI_GPU_MEMORY_UTILIZATION` (default `0.90`), `MAVI_VLLM_KV_CACHE_DTYPE` (e.g., native `fp8` on RTX 40/50), `MAVI_VLLM_ATTENTION_BACKEND`, `MAVI_VLLM_ENFORCE_EAGER`, `MAVI_VLLM_MAX_BATCHED_TOKENS`, `MAVI_MAX_IMAGES_PER_PROMPT`, and `MAVI_ENABLE_MTP`.
  - **`llama.cpp` backend**: auto-detects `liuxing` layout (`liuxing-UD-Q4_K_M.gguf`, `mmproj-liuxing-BF16.gguf`, `mtp-liuxing-Q4_0.gguf`) or generic GGUF directory assets (primary `.gguf`, optional `mmproj*.gguf`, `mtp*.gguf`, and `engram/*.gguf_file`), prepends `<MAVI_INFERENCE_ROOT>/cuda-libs` (CUDA) or `/opt/rocm/lib` (ROCm) to `LD_LIBRARY_PATH`, supports `MAVI_LLAMA_ACCEL=cuda|rocm|vulkan`, `MAVI_LLAMA_CACHE_TYPE_K/V` (e.g., `q8_0`), `MAVI_LLAMA_CACHE_REUSE`, `MAVI_MTP_FILE`, and `CUDA_DEVICE_ORDER=PCI_BUS_ID`.
- Public model alias and thinking toggle apply immediately at the gateway. The raw inference engine binds strictly to `127.0.0.1:${MAVI_UPSTREAM_PORT:-8000}` and authenticates with the shared internal key.

## Verification Scope

- Verify config, health states, GPU architecture parsing, capacity tiers, and launcher arguments with [tests/test_platform.py](../../tests/test_platform.py).
- Cold-start peak memory, GGUF byte equivalence, and loader patches involve [scripts/patch-loader-memory.py](../../scripts/patch-loader-memory.py) and [tests/test_loader_memory.py](../../tests/test_loader_memory.py).
- Consult [mavi-test](../mavi-test/SKILL.md) for live GPU validation and [mavi-deploy](../mavi-deploy/SKILL.md) when modifying units, runtime layouts, or deployment scripts.
