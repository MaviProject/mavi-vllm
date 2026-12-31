---
name: mavi-deploy
description: 在 Ubuntu 上安装、全新装机、迁移、升级、品牌化交付、验证或回滚 mavi-vllm，覆盖 venv 与 GGUF/MTP 插件编译、CUDA 13 对齐、systemd、sudoers、桌面壁纸与 Plymouth 开机画面、Firefox 默认自启、随货交付单、SQLite 与密钥备份。
---

# Ubuntu 部署与回滚

## 部署前核对

- [scripts/install-system.sh](../../scripts/install-system.sh) 假定系统用户为 `mavi`，应用位于 `/home/mavi/mavi-vllm-platform`，推理 venv 位于 `/home/mavi/inference/venv-vllm/bin`。面向 **NVIDIA RTX 40（SM 8.9）与 RTX 50（SM 12.0）** 的多显存档位（`nvidia-16g`/`24g`/`32g`/`48g`）、双后端（`vllm` / `llamacpp`）及无端口冲突共部署，优先使用 [scripts/install-nvidia-rtx.sh](../../scripts/install-nvidia-rtx.sh) 与 [docs/NVIDIA_RTX_40_50.md](../../docs/NVIDIA_RTX_40_50.md)。启动器会自动探测 `MAVI_CUDA_HOME`、`venv-vllm/lib/python*/site-packages/nvidia/{cu13,cu12}` 与 `/usr/local/cuda`。
- 目标需有 NVIDIA 驱动、适配的 vLLM/PyTorch/GGUF 插件与插件源码、`nvidia-smi` 和现有 `/etc/systemd/system/qwen3.8-vllm.service`。[backend/runtime.cpp](../../backend/runtime.cpp) 解析模型目录，默认 `/home/mavi/inference/models/liuxing`，包含 GGUF 主权重、视觉投影、MTP 权重和 `hf-config/`。现场可用 `data/production-qa/runtime-manifest.json` 核对版本和文件哈希。
- 升级已有主机时记录当前启用状态与期望/已应用配置；备份应用、unit 与 drop-in、sudoers 和插件。SQLite WAL 下使用 SQLite backup API 备份 `data/platform.sqlite3`，并配套保存 `data/secret.key`。保留 `data/` 权限与服务用户归属。
- 安装前核对端口 `20204/80/8000`、可信网络访问范围、sudoers 和服务命令。安装脚本会改写系统文件、打插件补丁并中断现有模型请求，按任务授权的目标执行。

## 全新主机从零准备

- **大文件与缓存存放规范**：本机（开发/交付控制端）不存放模型权重或大型缓存；GGUF 模型、离线 `hf-config/`、`uv`/PyPI wheel 缓存及大体积交付归档统一存放在外接 `ZHITAI` 硬盘（如 `/Volumes/ZHITAI/`），部署时直接从该硬盘传输至目标主机，避免占用本机磁盘或污染 Git 工作区。

1. **系统与构建依赖**：安装 `build-essential cmake libboost-dev libssl-dev libsqlite3-dev nlohmann-json3-dev python3-venv python3-dev git curl rsync ninja-build`。
2. **模型资产与 `hf-config/`**：
   - 将 GGUF 权重复制并重命名到 `/home/mavi/inference/models/liuxing/`：`Qwen3.8-27B-UD-Q4_K_M.gguf` → `liuxing-UD-Q4_K_M.gguf`、`mmproj-BF16.gguf` → `mmproj-liuxing-BF16.gguf`、`mtp-Qwen3.8-27B-Q4_0.gguf` → `mtp-liuxing-Q4_0.gguf`。
   - 补齐基础模型 `Qwen/Qwen3.8-27B` 的 9 个非权重配置文件到 `/home/mavi/inference/models/liuxing/hf-config/`（`chat_template.jinja`、`config.json`、`generation_config.json`、`merges.txt`、`preprocessor_config.json`、`tokenizer.json`、`tokenizer_config.json`、`video_preprocessor_config.json`、`vocab.json`）。直连 `huggingface.co` 不可达时改用 `https://hf-mirror.com` 搭配 `curl -fsSL -A "Mozilla/5.0"` 下载。
3. **vLLM 与 CUDA 13.0 工具链对齐**：
   - 创建 `/home/mavi/inference/venv-vllm`，国内网络优先用阿里云 PyPI 镜像（`-i https://mirrors.aliyun.com/pypi/simple`）通过 `uv pip install` 安装 `vllm==0.33.0`、`gguf>=0.17.0`、`huggingface_hub>=1.26.0`、`setuptools>=77.0.3,<81.0.0`、`wheel`、`ninja`（避免默认 PyPI 或长连接限速导致大型 CUDA wheel 下载过慢）。
   - `vllm==0.33.0` 配套 `torch` 基于 CUDA 13.0，需将 `nvidia-cuda-nvcc`、`nvidia-cuda-crt`、`nvidia-cuda-cccl`、`nvidia-nvvm` 固定到 `13.0.*`，避免 13.5 编译器与 13.0 头文件或 `ptxas` PTX 版本冲突。
   - 补齐 `nvidia/cu13` 软链接以支持插件编译与 FlashInfer 运行时 JIT 链接：`cu13/lib/libcudart.so -> libcudart.so.13`、`cu13/lib64 -> lib`、`cu13/lib/stubs/libcuda.so -> /usr/lib/x86_64-linux-gnu/libcuda.so.1`。
4. **编译 `vllm-gguf-plugin`（或 `llama.cpp` CUDA）及快速部署工具链**：
   - 新机交付优先使用一键编排入口 `bash scripts/quick-deploy-rtx.sh`（支持 `--preset standalone` 专用机与 `--preset codeploy` 共部署，均支持 `--dry-run` 预演），参考 [docs/NVIDIA_RTX_40_50.md](../../docs/NVIDIA_RTX_40_50.md)。
   - 模型搬移、重命名与 `hf-mirror.com` 补齐 `hf-config/` 并做 GGUF/JSON 校验可直接使用 `bash scripts/prepare-model-assets.sh`。
   - 先执行 `bash scripts/detect-nvidia-gpu.sh` 核对目标显卡计算能力（RTX 40 为 `SM 8.9`，RTX 50 为 `SM 12.0` 且要求驱动 ≥ 570、CUDA ≥ 12.8）及推荐 `MAVI_CAPACITY_TIER`。
   - **vLLM 后端**：克隆 `https://github.com/vllm-project/vllm-gguf-plugin.git` 至 `<MAVI_INFERENCE_ROOT>/src/vllm-gguf-plugin-e454affe0ca23c9dc8754ec3033270cb30622ed5` 并检出 `e454affe0ca23c9dc8754ec3033270cb30622ed5`。使用 `bash scripts/build-vllm-gguf-plugin.sh` 自动补齐 `cu13`/`cu12` 软链接、套用 [scripts/patch-vllm-gguf-compat.py](../../scripts/patch-vllm-gguf-compat.py)（含 `qwen3_5.py` `ImportError` 回退与 `plugin.py` GGUF MTP 修补）、以 `TORCH_CUDA_ARCH_LIST="8.9;12.0+PTX"` 编译并应用 `patch-loader-memory.py`。
   - **llama.cpp CUDA 后端**：使用 `bash scripts/build-llamacpp-cuda.sh --bundle-cuda-libs` 编译双架构 Fatbin（`-DCMAKE_CUDA_ARCHITECTURES="89;120"`）；宿主机无 `nvcc` 时追加 `--docker-image <cuda-12.8-devel-image>` 在容器内编译并自动提取 `cuda-libs/`。
   - 部署后统一用 `MAVI_API_KEY=... bash scripts/verify-deployment.sh` 完成健康、401 鉴权、文本、SSE TTFT 与视觉 JSON 端到端验收。
   - 兼容修补详情（已自动化至 `scripts/patch-vllm-gguf-compat.py`）：
     - `vllm_gguf_plugin/weights_adapter/qwen3_5.py`：`Qwen3_5Config`/`Qwen3_5MoeConfig` 增加 `try/except ImportError` 回退至 `transformers.models.qwen3_5*.configuration_qwen3_5*`。
     - `vllm_gguf_plugin/plugin.py`：`create_speculative_config` 在 `configured_model is None` 且主模型为 GGUF 时，先暂存并将 `target_model_config.model_weights` 置为 `None`，调用原方法让 MTP 从 `hf-config/` 解析配置，最后在 `finally` 恢复 `target_model_config.model_weights` 并回填 `config.draft_model_config.model_weights`。

## 安装或更新

1. 全新主机尚无旧 `/etc/systemd/system/qwen3.8-vllm.service` 时，先创建占位文件 `backups/qwen3.8-vllm.original.service` 防止备份步骤触发 `set -e` 退出。核对代码与资产后，在应用目录执行 `sudo MAVI_BACKEND_BUILD_JOBS=$(nproc) bash scripts/install-system.sh`。脚本先构建 Release 二进制并检查结果，再调用 [scripts/patch-loader-memory.py](../../scripts/patch-loader-memory.py) 修改匹配版本的插件、安装二进制及桌面入口、更新 sudoers 和三个 unit，最后重载 systemd 并启停服务。已有部署时保留推理的启用和启停状态。
2. 三个 unit 共用 `/usr/local/bin/mavi-vllm-backend`。管理模式 `admin` 监听 `20204` 并使用受限 sudoers。网关模式 `gateway` 通过 `CAP_NET_BIND_SERVICE` 监听 `80`。推理模式 `engine` 将进程替换为监听 `127.0.0.1:8000` 的 vLLM。推理失败后等待 15 秒，10 分钟最多启动 3 次。
3. 普通更新按影响面重启对应服务。修改共享存储时检查三个模式。并发、上下文和启动器参数在引擎重载时应用。更新 unit 后需要 `systemctl daemon-reload`。桌面入口 [scripts/open-platform.sh](../../scripts/open-platform.sh) 使用回环 URL。

## 品牌化桌面、开机画面与随货交付

- **桌面壁纸与开机画面（Plymouth）**：
  - 将 1920×1080 产品宣传图和 256×256 图标安装至 `/usr/local/share/mavi-vllm/{wallpaper,icon}.png`。
  - 在 `mavi` 的 DBus 会话中用 `gsettings` 设置 `org.gnome.desktop.background`（`picture-uri`、`picture-uri-dark`、`picture-options='zoom'`）与 `org.gnome.desktop.screensaver`。
  - 在 `/usr/share/plymouth/themes/mavi-vllm/` 部署 `ModuleName=script` 主题与 `splash.png`，通过 `update-alternatives --install/--set default.plymouth` 切换后执行 `update-initramfs -u`（确认 `/etc/default/grub` 含 `quiet splash`）。
- **开机浏览器默认打开与桌面快捷方式**：
  - 保留 `/home/mavi/.config/autostart/mavi-vllm-platform.desktop`（`X-GNOME-Autostart-enabled=true`），并同步创建 `/home/mavi/桌面/mavi-vllm-platform.desktop`（`chmod +x` 且 `gio set ... metadata::trusted true`）。
  - 写入 `/etc/firefox/policies/policies.json`（Ubuntu 24.04 Snap Firefox 原生支持），将 `Homepage.URL`、`StartPage: "homepage"`、`OverrideFirstRunPage` 设为 `http://127.0.0.1:20204/` 并开启 `DontCheckDefaultBrowser: true`，消除首次欢迎页干扰。
  - 执行 `bash scripts/test-desktop-startup.sh` 在真实 GNOME 会话中验证 Firefox 拉起与三大服务自启状态。
- **随货交付快捷手册（A4 单页打印 PDF）**：
  - 仅在受控本地目录（如被 `.gitignore` 忽略的 `data/`）与目标机桌面生成，包含三步开机指南、DHCP 网络说明（附 `hostname -I`）、实机硬件与 KV 实测容量，以及经内存读取写入 PDF 的默认 `sk-...`（严禁将完整 API Key 写入日志、测试夹具或 Git 提交）。

## 验证与恢复

- `systemctl status mavi-vllm-platform mavi-vllm-gateway qwen3.8-vllm --no-pager` 和对应 `journalctl -u` 检查状态与启动日志。用 `ss -lnt` 核对监听，结合防火墙确认仅从预期网段访问管理与网关。安装脚本在 UFW 已启用时只添加管理端口规则，API 端口依赖目标主机的既有配置；若暴露至公网，应在 80 端口前增加 HTTPS 反向代理（关闭 SSE 缓冲）并限制 `20204` 仅内网访问。
- 分别检查 `http://127.0.0.1:20204/api/health`、`http://127.0.0.1/health` 与 `http://127.0.0.1:8000/health`，并从外部主机用真实 API Key 验证 `/v1/models` 及非流式/流式 SSE `/v1/chat/completions`（以及无 Key 返回 `401`）。首次初始化的管理凭据在 `data/bootstrap-credentials.json`，通过受控渠道获取。现场验收见 [mavi-test](../mavi-test/SKILL.md)。
- 恢复时按变更范围还原应用、二进制、插件、unit/drop-in 和 sudoers。`backups/qwen3.8-vllm.original.service` 是首次安装前的引擎 unit，更新回滚用对应版本备份。Python 版回滚需要恢复该版本源码和 unit，SQLite 表、密码摘要与 Fernet 格式可继续使用。需要恢复数据时停用写入进程，再成对还原数据库和密钥及权限。校验 sudoers、重载 systemd、恢复服务与启用状态，并复跑健康和 API 检查。
- `apply-address-update.sh`、`apply-stability.sh`、`fix-control.sh` 和 `set-default-admin.sh` 是针对现场状态的专项脚本。先读其变更内容再选择。安装参数及历史现场说明见 [OPERATIONS.txt](../../OPERATIONS.txt)。
