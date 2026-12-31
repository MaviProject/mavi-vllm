---
name: mavi-inference
description: 修改 mavi-vllm 推理运行逻辑，包括 systemctl 启停、保存与应用配置、并发/上下文容量、KV 校准、GPU 指标、vLLM 启动参数和 GGUF/MTP 加载。
---

# 推理运行与容量

## 从保存到就绪

1. [backend/admin.cpp](../../backend/admin.cpp) 的 `Admin::settings` 校验整数并发 `1–8`、整数上下文及 `Store::capacity(n)` 的 `max_context`。比较期望配置与已应用的并发、上下文。模型在 `running` 或 `loading` 且 `apply_restart=true` 时自动提交重启。
2. `Admin` 串行化配置和控制操作，[backend/runtime.cpp](../../backend/runtime.cpp) 的 `Runtime::control` 执行 `sudo -n systemctl … --no-block`。启动或重启前重置失败计数。开机加载对应 `enable` 或 `disable`，启动和停止是独立动作。
3. `launch_engine` 读期望配置，写 `applied_config`（并发、上下文、图像像素上限），再用 `execv` 将进程替换为 vLLM。就绪以引擎 `/health` 为准。
4. `Runtime::monitor` 结合 `/health` 与 systemd 状态产出 `running`、`loading`、`stopping`、`error` 或 `stopped`。采样来自 `nvidia-smi`、Linux `/proc` 和 vLLM `/metrics`，更新运行快照、SQLite `samples` 及容量实测。指标请求失败可以发生在引擎仍健康时。

## 容量与运行约束

- [backend/store.cpp](../../backend/store.cpp) 的 `envelope` 在 `1/2/4/8` 档的总 token 预算间插值，再除以并发数。默认档位（`nvidia-24g`）上限为 `24576/12288/6144/1024`，并支持通过 `MAVI_CAPACITY_TIER` 切换 `nvidia-16g`（`16384/8192/4096/1024`）、`nvidia-32g`（`32768/24576/12288/4096`）、`nvidia-48g`（`32768/32768/16384/8192`）与 `strix-halo-64g`（`32768/32768/16384/8192`），适配 RTX 40/50 不同显存规格。
- `profile` 用 KV 实测或估算收紧上限，按 `85% / 并发` 计算上限，按 `75% / 并发` 计算建议值并向下取整到 1024 token，最后受档位和最小上下文约束。`calibration` 保存当前测量，`capacity_profiles` 保留达到档位边界的测量，避免小上下文实测覆盖大上下文参考。改算法时一起核对 `/api/recommendations`、`/api/settings` 及前端上限提示。
- `image_max_pixels` 按上下文缩放上限，`1K` 时为 `262144`，全局最多 `1048576`。`vLLM` 后端支持 `MAVI_CUDA_HOME`（自动探测 `cu13`/`cu12`/`/usr/local/cuda`）、`MAVI_GPU_MEMORY_UTILIZATION`、`MAVI_VLLM_KV_CACHE_DTYPE`（如 RTX 40/50 原生 `fp8`）、`MAVI_VLLM_ATTENTION_BACKEND`、`MAVI_VLLM_ENFORCE_EAGER` 与 `MAVI_MAX_IMAGES_PER_PROMPT`；`llama.cpp` 后端支持自动识别 `liuxing` 目录结构、`cuda-libs` 加载、KV 量化（`MAVI_LLAMA_CACHE_TYPE_K/V`）与 `--spec-draft-model`。
- 公开模型名和思考开关由网关即时应用。内部名称由 `store.hpp` 定义，模型目录由 `launch_engine` 解析。默认推理只监听 `127.0.0.1:${MAVI_UPSTREAM_PORT:-8000}`，通过共享的内部 Key 与网关对接。`Runtime::monitor` 同时采集 `nvidia-smi` 的 `compute_cap` 并映射为架构标签（如 `Ada Lovelace (SM 8.9)`、`Blackwell (SM 12.0)`）。

## 验证范围

- 配置、健康状态和启动参数先用 [tests/test_platform.py](../../tests/test_platform.py) 验证，测试使用临时数据库、本地模拟引擎及 systemctl 替身。
- 冷启动峰值、GGUF 字节一致性或实测容量涉及 [scripts/patch-loader-memory.py](../../scripts/patch-loader-memory.py) 与 [tests/test_loader_memory.py](../../tests/test_loader_memory.py)。补丁针对固定 GGUF 插件源码，融合分片在 CPU 暂存并最终物化到目标设备。
- 真实 GPU 验证按 [mavi-test](../mavi-test/SKILL.md) 选择。改 unit、运行环境或模型资产布局时，补读 [mavi-deploy](../mavi-deploy/SKILL.md)。
