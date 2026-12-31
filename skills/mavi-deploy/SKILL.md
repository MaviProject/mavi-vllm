---
name: mavi-deploy
description: Install, bootstrap, migrate, upgrade, brand, verify, or roll back mavi-vllm on Ubuntu across NVIDIA RTX 40 (SM 8.9), RTX 50 (SM 12.0), and AMD Strix Halo (gfx1151), covering dual-arch CUDA llama.cpp / vLLM GGUF+MTP builds, conflict-free co-deployment, systemd, sudoers, desktop autostart, and SQLite+key backup.
---

# Ubuntu Deployment & Rollback

## Pre-Deployment Checklist

- For **NVIDIA RTX 40 (`SM 8.9`) & RTX 50 (`SM 12.0`)** hosts (supporting `nvidia-16g/24g/32g/48g` tiers, both `vllm` and `llamacpp` CUDA backends, and conflict-free co-deployment alongside services like `mavi-vision`), use [scripts/quick-deploy-rtx.sh](../../scripts/quick-deploy-rtx.sh) / [scripts/install-nvidia-rtx.sh](../../scripts/install-nvidia-rtx.sh) and follow [docs/NVIDIA_RTX_40_50.md](../../docs/NVIDIA_RTX_40_50.md).
- For **AMD Strix Halo (`gfx1151`)** workstations, use [scripts/install-amd-strix-halo.sh](../../scripts/install-amd-strix-halo.sh) and follow [docs/AMD_STRIX_HALO.md](../../docs/AMD_STRIX_HALO.md).
- Legacy [scripts/install-system.sh](../../scripts/install-system.sh) assumes user `mavi`, app root `/home/mavi/mavi-vllm-platform`, venv `/home/mavi/inference/venv-vllm/bin`, and unit `qwen3.8-vllm.service`. C++ build dependencies are listed in [README.md](../../README.md).
- [backend/runtime.cpp](../../backend/runtime.cpp) automatically resolves `CUDA_HOME` (`MAVI_CUDA_HOME` → `venv-vllm/lib/python*/site-packages/nvidia/{cu13,cu12}` → `/usr/local/cuda`) and model directories (`MAVI_MODEL_DIR`, defaulting to `<MAVI_INFERENCE_ROOT>/models/liuxing`). Place model weights on NVMe SSD rather than HDD mounts.
- When upgrading an existing host, record current unit enable/active state and desired/applied config; back up app files, systemd units/drop-ins, sudoers, and plugin sources. Under SQLite WAL, back up `data/platform.sqlite3` via the SQLite backup API together with `data/secret.key`, preserving `data/` ownership and permissions.
- Check target ports (`20204/80/8000` for standalone, or `20204/18080/18000` via `--preset codeploy` when co-deployed with `mavi-vision`), trusted LAN exposure, sudoers, and service commands before modifying system state.

## Fresh-Host Setup (RTX 40 / RTX 50)

- **Large artifact & cache storage rule**: Do not store model weights or multi-GB caches on the local control workstation; keep GGUF weights, offline `hf-config/`, `uv`/PyPI wheel caches, and large delivery archives on external storage (e.g., `/Volumes/ZHITAI/`) and transfer directly to target hosts.

1. **System & build dependencies**:
   - Install `build-essential cmake libboost-dev libssl-dev libsqlite3-dev nlohmann-json3-dev python3-venv python3-dev git curl rsync ninja-build` (or pass `--install-apt` to `quick-deploy-rtx.sh`).
2. **GPU & driver/CUDA preflight**:
   - Run `bash scripts/detect-nvidia-gpu.sh` to verify compute capability (RTX 40 = `SM 8.9`, driver ≥ 525; RTX 50 = `SM 12.0`, driver ≥ 570 and CUDA ≥ 12.8) and recommended `MAVI_CAPACITY_TIER`.
3. **Model assets & `hf-config/`**:
   - Run `bash scripts/prepare-model-assets.sh --src <source-dir> --dest <model-dir> [--copy|--move]` to normalize `Qwen3.8-27B-UD-Q4_K_M.gguf` → `liuxing-UD-Q4_K_M.gguf`, `mmproj-BF16.gguf` → `mmproj-liuxing-BF16.gguf`, `mtp-Qwen3.8-27B-Q4_0.gguf` → `mtp-liuxing-Q4_0.gguf`, download all 9 `hf-config/` files (with automatic `https://hf-mirror.com` fallback), and validate GGUF magic bytes and JSON integrity.
4. **Build inference backend (choose `llama.cpp` CUDA or `vLLM`)**:
   - **One-command path**: `sudo bash scripts/quick-deploy-rtx.sh --preset <standalone|codeploy> [--dry-run]`.
   - **`llama.cpp` CUDA (recommended for low-bandwidth/offline sites or co-deployment with `mavi-vision`)**:
     - Run `bash scripts/build-llamacpp-cuda.sh --bundle-cuda-libs` to compile a portable dual-arch (`-DCMAKE_CUDA_ARCHITECTURES="89;120"`) `llama-server`. If the host has no local `nvcc`, pass `--docker-image <cuda-12.8+-devel-image>` to build inside a container and extract `libcudart`/`libcublas` into `<MAVI_INFERENCE_ROOT>/cuda-libs/`.
   - **`vLLM` (dedicated inference appliance)**:
     - Create `<MAVI_INFERENCE_ROOT>/venv-vllm` and install `vllm==0.33.0`, `gguf>=0.17.0`, `huggingface_hub>=1.26.0`, `setuptools>=77.0.3,<81.0.0`, `wheel`, `ninja` (using `-i https://mirrors.aliyun.com/pypi/simple` where needed) with `nvidia-cuda-nvcc/crt/cccl/nvvm` pinned to `13.0.*` to match `torch` CUDA 13.0 headers and `ptxas`.
     - Clone `https://github.com/vllm-project/vllm-gguf-plugin.git` at commit `e454affe0ca23c9dc8754ec3033270cb30622ed5` into `<MAVI_INFERENCE_ROOT>/src/vllm-gguf-plugin-e454affe0ca23c9dc8754ec3033270cb30622ed5`.
     - Run `bash scripts/build-vllm-gguf-plugin.sh`, which automatically sets up `cu13`/`cu12` symlinks (`libcudart.so`, `lib64`, `stubs/libcuda.so`), applies [scripts/patch-vllm-gguf-compat.py](../../scripts/patch-vllm-gguf-compat.py) (`qwen3_5.py` `ImportError` fallback for `transformers 5.x` and `plugin.py` GGUF MTP `create_speculative_config` fix), builds with `TORCH_CUDA_ARCH_LIST="8.9;12.0+PTX"` (or `MAVI_PORTABLE_ARCHS=0` for host-only), and applies [scripts/patch-loader-memory.py](../../scripts/patch-loader-memory.py).

## Installing or Upgrading Services

1. Preview first with `bash scripts/install-nvidia-rtx.sh --preset <standalone|codeploy> --dry-run`, then execute as root. For legacy hosts using `scripts/install-system.sh`, create a placeholder `backups/qwen3.8-vllm.original.service` if no prior unit exists.
2. All three units share `/usr/local/bin/mavi-vllm-backend`:
   - `mavi-vllm-platform.service` (`admin`, port `20204`) with scoped sudoers for engine lifecycle control.
   - `mavi-vllm-gateway.service` (`gateway`, port `80` with `CAP_NET_BIND_SERVICE`, or `18080` in `codeploy` without extra caps).
   - Engine unit (`qwen3.8-vllm.service` / `mavi-vllm-engine.service` / `mavi-llamacpp.service`, bound to `127.0.0.1:8000` or `18000`) with `Restart=on-failure`, `RestartSec=15`, `StartLimitBurst=3` per `600s`.
3. Restart only affected units on routine updates; run `systemctl daemon-reload` after unit changes. Desktop launcher [scripts/open-platform.sh](../../scripts/open-platform.sh) always targets the loopback URL.

## Appliance Branding, Boot Splash & Handover

- **Wallpaper & Plymouth boot splash**: Install 1920x1080 wallpaper and 256x256 icon under `/usr/local/share/mavi-vllm/`, configure `org.gnome.desktop.background` and `screensaver` via `gsettings` in the user's DBus session, and install a `/usr/share/plymouth/themes/mavi-vllm/` script theme followed by `update-alternatives` and `update-initramfs -u`.
- **Browser autostart**: Keep `~/.config/autostart/mavi-vllm-platform.desktop`, sync desktop shortcut (`chmod +x` + `gio set ... metadata::trusted true`), configure `/etc/firefox/policies/policies.json` (`Homepage.URL` and `OverrideFirstRunPage` set to `http://127.0.0.1:20204/`, `DontCheckDefaultBrowser: true`), and validate with `bash scripts/test-desktop-startup.sh`. Never modify GDM or Firefox policies in `codeploy` mode.
- **Handover sheet**: Generate only inside git-ignored `data/` or on the target desktop; never commit or log full API keys.

## Verification & Rollback

- Check units and ports with `systemctl status ... --no-pager`, `journalctl -u ...`, and `ss -lnt`. Front port `80` with an HTTPS reverse proxy (SSE buffering disabled) and restrict `20204` to trusted networks if exposed externally.
- Run `MAVI_API_KEY='<key>' bash scripts/verify-deployment.sh [--gateway-port 18080 --upstream-port 18000]` to verify `/api/health`, gateway `/health`, engine `/health`, unauthenticated `401`, `/v1/models`, non-stream text, SSE TTFT, and vision + `json_object` output. Initial admin credentials live in `data/bootstrap-credentials.json`. See [mavi-test](../mavi-test/SKILL.md) for extended live acceptance.
- To roll back, restore the affected binary, plugin sources, systemd units/drop-ins, and sudoers; stop writers before restoring paired `data/platform.sqlite3` + `data/secret.key` with original permissions, validate sudoers (`visudo -cf`), reload systemd, and re-run `verify-deployment.sh`.
- Read `apply-address-update.sh`, `apply-stability.sh`, `fix-control.sh`, and `set-default-admin.sh` before running them; they target specific historical field states documented in [OPERATIONS.txt](../../OPERATIONS.txt).
