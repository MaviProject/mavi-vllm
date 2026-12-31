# NVIDIA RTX 40 系列（Ada Lovelace / SM 8.9）与 RTX 50 系列（Blackwell / SM 12.0）适配指南

`mavi-vllm` 现已统一适配 **NVIDIA RTX 40 系列（SM 8.9）** 与 **NVIDIA RTX 50 系列（SM 12.0）** 显卡架构，同时支持 **`vLLM`** 与 **`llama.cpp`（CUDA）** 两种推理后端，并支持与 `mavi-vision` 等既有服务的无端口冲突共部署。

## 架构与环境要求矩阵

| 系列 | 架构 | Compute Capability | 典型型号与显存 | 最低驱动 | 推荐 CUDA | 建议容量档位 (`MAVI_CAPACITY_TIER`) |
| --- | --- | --- | --- | --- | --- | --- |
| RTX 40 系列 | Ada Lovelace | `8.9` (`sm_89`) | RTX 4060 Ti 16G / 4070 Ti SUPER 16G / 4080 SUPER 16G | `>= 525` | `12.8` / `13.0` | `nvidia-16g` |
| RTX 40 系列 | Ada Lovelace | `8.9` (`sm_89`) | RTX 4090 24G / 4090 D 24G | `>= 525` | `12.8` / `13.0` | `nvidia-24g`（默认） |
| RTX 40 系列 | Ada Lovelace | `8.9` (`sm_89`) | RTX 4080 SUPER 32G | `>= 525` | `12.8` / `13.0` | `nvidia-32g` |
| RTX 40 系列 | Ada Lovelace | `8.9` (`sm_89`) | RTX 4090 48G / RTX 6000 Ada 48G | `>= 525` | `12.8` / `13.0` | `nvidia-48g` |
| RTX 50 系列 | Blackwell | `12.0` (`sm_120`) | RTX 5070 Ti 16G / RTX 5080 16G | `>= 570` | **`>= 12.8`** / `13.0` | `nvidia-16g` |
| RTX 50 系列 | Blackwell | `12.0` (`sm_120`) | RTX 5090 32G / RTX 5090 D 32G | `>= 570` | **`>= 12.8`** / `13.0` | `nvidia-32g` |

> **关键兼容性说明**：
> - RTX 50 系列（`SM 12.0`）必须使用 **NVIDIA 驱动 ≥ 570** 且 **CUDA Toolkit ≥ 12.8**（推荐 CUDA 12.8 或 13.0）。若使用 CUDA ≤ 12.6 编译或在仅含 `sm_120` 核函数的镜像中运行 RTX 40（`sm_89`）显卡，将触发 `no kernel image is available for execution on the device`。
> - 使用 CUDA ≥ 12.8 编译双架构 Fatbin（`CMAKE_CUDA_ARCHITECTURES="89;120"`、`TORCH_CUDA_ARCH_LIST="8.9;12.0+PTX"`）后，同一份构建产物可在所有 RTX 40 与 RTX 50 显卡上原生零 JIT 延迟运行。

## 容量档位对照（1 / 2 / 4 / 8 并发上限）

| 档位 (`MAVI_CAPACITY_TIER`) | 别名 | 1 并发上限 | 2 并发上限 | 4 并发上限 | 8 并发上限 | 默认 KV 标定参考 |
| --- | --- | --- | --- | --- | --- | --- |
| `nvidia-16g` | `rtx40-16g`、`rtx50-16g` | `16384` | `8192` | `4096` | `1024` | `20480` |
| `nvidia-24g`（默认） | `rtx40-24g` | `24576` | `12288` | `6144` | `1024` | `35659` |
| `nvidia-32g` | `rtx40-32g`、`rtx50-32g` | `32768` | `24576` | `12288` | `4096` | `65536` |
| `nvidia-48g` | `rtx40-48g`、`rtx50-48g` | `32768` | `32768` | `16384` | `8192` | `114688` |
| `strix-halo-64g` | — | `32768` | `32768` | `16384` | `8192` | `131072` |

## 快速检测与双架构编译

### 1. 检测目标 GPU 与驱动/CUDA 兼容性

```bash
bash scripts/detect-nvidia-gpu.sh
# 导出为环境变量或 JSON
bash scripts/detect-nvidia-gpu.sh --env
bash scripts/detect-nvidia-gpu.sh --json
```

### 2A. 使用 `llama.cpp`（CUDA）后端（推荐弱网/离线或与 `mavi-vision` 共部署）

```bash
# 编译同时支持 RTX 40 (SM 8.9) 与 RTX 50 (SM 12.0) 的 llama-server，并可选打包 CUDA 运行库
MAVI_INFERENCE_ROOT=/opt/mavi-llm/inference \
  bash scripts/build-llamacpp-cuda.sh --bundle-cuda-libs

# 无冲突安装（与占用 80/8000 端口的 mavi-vision 共存示例）
sudo MAVI_USER=zt \
  MAVI_APP_DIR=/opt/mavi-llm/platform \
  MAVI_INFERENCE_ROOT=/opt/mavi-llm/inference \
  MAVI_MODEL_DIR=/opt/mavi-llm/models/liuxing \
  MAVI_ENGINE_BACKEND=llamacpp \
  MAVI_ADMIN_PORT=20204 \
  MAVI_GATEWAY_PORT=18080 \
  MAVI_UPSTREAM_PORT=18000 \
  bash scripts/install-nvidia-rtx.sh
```

`launch_engine` 在 `MAVI_ENGINE_BACKEND=llamacpp` 模式下会自动识别 `liuxing-UD-Q4_K_M.gguf`、`mmproj-liuxing-BF16.gguf` 与 `mtp-liuxing-Q4_0.gguf`，并自动加载 `<MAVI_INFERENCE_ROOT>/cuda-libs` 至 `LD_LIBRARY_PATH`。在 16G/24G 显存卡上可通过 `MAVI_LLAMA_CACHE_TYPE_K=q8_0`、`MAVI_LLAMA_CACHE_TYPE_V=q8_0` 进一步降低 KV 显存占用。

### 2B. 使用 `vLLM` 后端（标准专用推理机）

```bash
# 编译同时适配 RTX 40 (SM 8.9) 与 RTX 50 (SM 12.0) 的 vllm-gguf-plugin 并打内存补丁
MAVI_INFERENCE_ROOT=/home/mavi/inference \
  bash scripts/build-vllm-gguf-plugin.sh

# 安装服务（自动识别显卡显存档位与 CUDA_HOME）
sudo MAVI_ENGINE_BACKEND=vllm \
  bash scripts/install-nvidia-rtx.sh
```

RTX 40 与 RTX 50 均原生支持 FP8 Tensor Core 与多图输入，可按需通过环境变量启用：
- `MAVI_VLLM_KV_CACHE_DTYPE=fp8`：开启 FP8 KV 缓存以提升长上下文/高并发容量。
- `MAVI_VLLM_ATTENTION_BACKEND=FLASHINFER`：在 Blackwell（SM 12.0）或特定 vLLM 版本上显式指定注意力后端。
- `MAVI_VLLM_ENFORCE_EAGER=0`：在 32G/48G 大显存卡上允许启用 CUDA Graph。
- `MAVI_MAX_IMAGES_PER_PROMPT=3`：配合 `mavi-vision` 等多图二次审核客户端。
- `MAVI_CUDA_VISIBLE_DEVICES=0` / `MAVI_NVIDIA_GPU_INDEX=0`：多卡主机上精确绑定推理与监控 GPU。

## 预演模式（不修改系统配置）

```bash
MAVI_ENGINE_BACKEND=llamacpp MAVI_GATEWAY_PORT=18080 MAVI_UPSTREAM_PORT=18000 \
  bash scripts/install-nvidia-rtx.sh --dry-run
```
