# AMD Strix Halo (`gfx1151`) + `llama.cpp` 适配说明

本分支（`amd-strix-halo-llamacpp`）在保持原有 NVIDIA + vLLM 兼容性的前提下，为 **AMD Ryzen AI Max+ 395 / Radeon 8060S (`gfx1151`)** 128 GB 统一内存工作站新增原生 `llama.cpp` 推理后端与 AMD DRM GPU 监控适配，默认面向 **`Qwen4-35B-A3B`（UD-Q4_K_XL + PLE Q8 + mmproj-BF16）**。

## 核心改动

1. **AMD DRM / hwmon GPU 监控回退**（`backend/runtime.cpp`）
   - 保留 `nvidia-smi` 优先逻辑；当目标机无 NVIDIA GPU 时，自动扫描 `/sys/class/drm/card*/device`（`vendor == 0x1002`，或通过 `MAVI_AMDGPU_DRM_PATH` 指定），读取 VRAM 总量/已用、GPU 利用率、温度及功耗，换算为与管理界面一致的 MiB / °C / W 单位。
2. **双指标解析**（`backend/runtime.cpp`）
   - 同时解析 `vllm:*` 與 `llamacpp:*` Prometheus 指标（`/metrics`），支持实时队列数、KV 缓存占用率、输入/输出吞吐与投机解码接受率展示。
3. **`llama-server` 引擎启动器**（`backend/runtime.cpp`）
   - 通过 `MAVI_ENGINE_BACKEND=llamacpp` 启用，自动拼接 `--model`、`--ple ... -ot per_layer_token_embd=CPU`、`--mmproj`、`--image-min-tokens`、`--image-max-tokens`、`--parallel`、`--ctx-size`、`--flash-attn on`、`--jinja`、`--metrics`、`--api-key` 与内建 MTP（`--spec-type draft-mtp`）。
   - 默认设置 `GGML_VK_VISIBLE_DEVICES=0`（并支持 `MAVI_LLAMA_DEVICE=Vulkan0`），避免 Vulkan 误回退到 CPU `llvmpipe`。
4. **Strix Halo 64G 容量档位与可配置服务单元**（`backend/store.hpp`、`backend/store.cpp`）
   - `MAVI_CAPACITY_TIER=strix-halo-64g` 启用 64 GiB 显存档位上限（1/2/4/8 并发对应 `32768 / 32768 / 16384 / 8192` token 上下文）。
   - `MAVI_ENGINE_UNIT` 支持自定义推理 systemd 单元名（本分支部署脚本使用 `mavi-llamacpp.service`）。
5. **专用部署脚本与开机自动打开默认浏览器**（`scripts/install-amd-strix-halo.sh`）
   - 无需 NVIDIA/CUDA 或 `vllm-gguf-plugin`，自动将运行用户加入 `render`、`video` 组，安装三个 systemd 服务并在模型权重校驗完成后拉起推理服务。
   - 自动配置 GDM3 桌面自动登录（`MAVI_ENABLE_AUTOLOGIN=1`，默认开启）、GNOME 开机自启（`~/.config/autostart/mavi-vllm-platform.desktop`）、桌面快捷方式及 `/etc/firefox/policies/policies.json`，开机后自动打开默认浏览器访问 `http://127.0.0.1:20204/`。

## 目录布局（默认 `meteor` 用户）

- 管理平台代码：`/home/meteor/mavi-vllm-platform`
- 推理引擎构建：`/home/meteor/inference/llama.cpp/build/bin/llama-server`
- 模型权重目录：`/home/meteor/models/Qwen4-35B-A3B-GGUF`
  - `UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf`
  - `engram/Qwen4-35B-A3B-engram-Q8_0.gguf_file`
  - `mmproj-BF16.gguf`

## 常用环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `MAVI_ENGINE_BACKEND` | `vllm`（AMD 部署设为 `llamacpp`） | 选择推理后端 |
| `MAVI_ENGINE_UNIT` | `qwen3.8-vllm.service`（AMD 部署设为 `mavi-llamacpp.service`） | 推理 systemd 服务名 |
| `MAVI_CAPACITY_TIER` | 未设置（AMD 部署设为 `strix-halo-64g`） | 显存容量档位 |
| `MAVI_LLAMA_SERVER` | `<MAVI_INFERENCE_ROOT>/llama.cpp/build/bin/llama-server` | `llama-server` 路径 |
| `MAVI_MODEL_DIR` | `/home/meteor/models/Qwen4-35B-A3B-GGUF` | 模型目录 |
| `MAVI_LLAMA_DEVICE` | 空（AMD 部署设为 `Vulkan0`） | 显式绑定硬件 GPU |
| `MAVI_ENABLE_MTP` | `1` | 启用内建 MTP 投机解码（设 `0` 可关闭） |

## 构建、测试与部署

```bash
# 隔离构建与单元测试
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=ON
cmake --build build --parallel "$(nproc)"
ctest --test-dir build --output-on-failure

# 安装到目标 Ubuntu 主机
sudo bash scripts/install-amd-strix-halo.sh
```
