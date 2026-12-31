# NVIDIA RTX 40 系列（Ada Lovelace / SM 8.9）與 RTX 50 系列（Blackwell / SM 12.0）快速部署指南

`mavi-vllm` 統一適配 **NVIDIA RTX 40 系列（SM 8.9）** 與 **NVIDIA RTX 50 系列（SM 12.0）** 顯卡架構，同時支援 **`vLLM`** 與 **`llama.cpp`（CUDA）** 雙推理後端，並沉澱了實機部署與除錯經驗為一鍵快速部署工具鏈。

## 1. 架構與環境要求矩陣

| 系列 | 架構 | Compute Capability | 典型型號與顯存 | 最低驅動 | 推薦 CUDA | 自動容量檔位 (`MAVI_CAPACITY_TIER`) |
| --- | --- | --- | --- | --- | --- | --- |
| RTX 40 系列 | Ada Lovelace | `8.9` (`sm_89`) | RTX 4060 Ti 16G / 4070 Ti SUPER 16G / 4080 SUPER 16G | `>= 525` | `12.8` / `13.0` | `nvidia-16g` |
| RTX 40 系列 | Ada Lovelace | `8.9` (`sm_89`) | RTX 4090 24G / 4090 D 24G | `>= 525` | `12.8` / `13.0` | `nvidia-24g`（預設） |
| RTX 40 系列 | Ada Lovelace | `8.9` (`sm_89`) | RTX 4080 SUPER 32G | `>= 525` | `12.8` / `13.0` | `nvidia-32g` |
| RTX 40 系列 | Ada Lovelace | `8.9` (`sm_89`) | RTX 4090 48G / RTX 6000 Ada 48G | `>= 525` | `12.8` / `13.0` | `nvidia-48g` |
| RTX 50 系列 | Blackwell | `12.0` (`sm_120`) | RTX 5070 Ti 16G / RTX 5080 16G | `>= 570` | **`>= 12.8`** / `13.0` | `nvidia-16g` |
| RTX 50 系列 | Blackwell | `12.0` (`sm_120`) | RTX 5090 32G / RTX 5090 D 32G | `>= 570` | **`>= 12.8`** / `13.0` | `nvidia-32g` |

> **關鍵相容性說明（來自實機避坑經驗）**：
> - RTX 50 系列（`SM 12.0`）**必須使用 NVIDIA 驅動 ≥ 570 且 CUDA Toolkit ≥ 12.8**（推薦 CUDA 12.8 或 13.0）。若在僅含 `sm_120` 核函數的環境中更換為 RTX 40（`sm_89`）顯卡，或用 CUDA ≤ 12.6 編譯 `sm_120`，都會觸發 `no kernel image is available for execution on the device`。
> - 採用雙架構 Fatbin 編譯（`CMAKE_CUDA_ARCHITECTURES="89;120"`、`TORCH_CUDA_ARCH_LIST="8.9;12.0+PTX"`），同一份二進位可在所有 RTX 40 與 RTX 50 顯卡零 JIT 延遲原生執行。
> - 模型權重請一律放置於 **NVMe SSD**（如 `/opt/mavi-llm/models/liuxing` 或 `/home/mavi/inference/models/liuxing`），避開機械硬碟（例如 `/media/*/DataDisk`），可將冷啟動時間壓縮至 ~8 秒（`llama.cpp`）。

## 2. 容量檔位對照（1 / 2 / 4 / 8 併發上限）

| 檔位 (`MAVI_CAPACITY_TIER`) | 別名 | 1 併發上限 | 2 併發上限 | 4 併發上限 | 8 併發上限 | 預設 KV 標定參考 |
| --- | --- | --- | --- | --- | --- | --- |
| `nvidia-16g` | `rtx40-16g`、`rtx50-16g` | `16384` | `8192` | `4096` | `1024` | `20480` |
| `nvidia-24g`（預設） | `rtx40-24g` | `24576` | `12288` | `6144` | `1024` | `35659` |
| `nvidia-32g` | `rtx40-32g`、`rtx50-32g` | `32768` | `24576` | `12288` | `4096` | `65536` |
| `nvidia-48g` | `rtx40-48g`、`rtx50-48g` | `32768` | `32768` | `16384` | `8192` | `114688` |
| `strix-halo-64g` | — | `32768` | `32768` | `16384` | `8192` | `131072` |

## 3. 一鍵快速部署（`quick-deploy-rtx.sh`）

所有部署前可先加 `--dry-run` 預演，不會修改任何系統檔案。

### 場景 A：與 `mavi-vision` 共部署（弱網 / 現場環境首選 `codeploy` + `llama.cpp` CUDA）

特點：
- 自動使用不衝突連接埠（管理 `20204`、Gateway `18080`、Engine `18000`），不碰 `mavi-vision` 佔用的 `80/8000`、GDM 與 Firefox 策略。
- 內建連接埠預檢，若目標埠被其他程序佔用立即中止提示。
- 宿主機無 `nvcc` 時，透過 `--docker-cuda-image` 直接在 CUDA 12.8+ 容器內編譯 `89;120` 雙架構 `llama-server`，並自動提取 `libcudart`/`libcublas` 到 `<MAVI_INFERENCE_ROOT>/cuda-libs/`。

```bash
# 1) 預演檢查 GPU 架構、驅動/CUDA 版本與產生的 systemd 單元
MAVI_USER=zt bash scripts/quick-deploy-rtx.sh \
  --preset codeploy \
  --model-src "$HOME/桌面/qwen3-8-27b" \
  --move-models \
  --docker-cuda-image nvidia/cuda:12.8.1-devel-ubuntu24.04 \
  --dry-run

# 2) 正式執行一鍵部署（模型搬移 + 補齊 hf-config + 雙架構編譯 + 安裝啟用服務）
sudo MAVI_USER=zt bash scripts/quick-deploy-rtx.sh \
  --preset codeploy \
  --install-apt \
  --model-src "/home/zt/桌面/qwen3-8-27b" \
  --move-models \
  --docker-cuda-image nvidia/cuda:12.8.1-devel-ubuntu24.04
```

> 若宿主機已有本地 CUDA 12.8+ 鏡像（例如開發容器 `mavi-vision-dev:x86-fast`），直接傳給 `--docker-cuda-image` 即可零下載離線編譯；若宿主機已安裝本機 `nvcc >= 12.8`，省略 `--docker-cuda-image` 即可。

### 場景 B：專用 RTX 40 / RTX 50 推理機（`standalone` + `vLLM`）

特點：
- 預設連接埠 `20204/80/8000`，自動設定桌面開機自啟。
- `build-vllm-gguf-plugin.sh` 自動補齊 `cu13`/`cu12` 軟連結（支援 FlashInfer JIT）、套用 `vLLM 0.33.0` / `transformers 5.x` + MTP 相容修補（`patch-vllm-gguf-compat.py`）、以 `TORCH_CUDA_ARCH_LIST="8.9;12.0+PTX"` 編譯並套用顯存載入補丁（`patch-loader-memory.py`）。

```bash
# 1) 預演確認
bash scripts/quick-deploy-rtx.sh \
  --preset standalone \
  --model-src /Volumes/ZHITAI/qwen3-8-27b \
  --dry-run

# 2) 正式執行（前提：已準備好 venv-vllm 與 vllm-gguf-plugin 源碼目錄）
sudo bash scripts/quick-deploy-rtx.sh \
  --preset standalone \
  --install-apt \
  --model-src /path/to/qwen3-8-27b
```

## 4. 部署後一鍵端到端驗收（`verify-deployment.sh`）

驗收腳本不輸出任何 API Key，一次驗證：管理健康、Gateway 健康、Engine 冷啟動就緒、無 Key 返回 `401`、`/v1/models`、非串流文本、SSE 首字延遲（TTFT）、視覺 PNG + `json_object` 結構化輸出與 GPU 顯存佔用。

```bash
# codeploy 模式驗收（standalone 模式將 18080/18000 改為 80/8000）
MAVI_API_KEY='<your-api-key>' bash scripts/verify-deployment.sh \
  --admin-port 20204 \
  --gateway-port 18080 \
  --upstream-port 18000
```

## 5. 各模組腳本與進階調優環境變數

| 腳本 | 用途 |
| --- | --- |
| `scripts/detect-nvidia-gpu.sh` | 偵測 RTX 40/50 計算能力、顯存檔位與驅動/CUDA 相容性（支援 `--text` / `--env` / `--json`） |
| `scripts/prepare-model-assets.sh` | 規範化 GGUF 檔名至 `liuxing-*`，經 `hf-mirror.com` 補齊 9 個 `hf-config/` 並校驗 GGUF 魔數與 JSON 完整性 |
| `scripts/build-llamacpp-cuda.sh` | 編譯雙架構（`89;120`）`llama-server`，支援 `--docker-image` 與 `--bundle-cuda-libs` |
| `scripts/build-vllm-gguf-plugin.sh` | 自動補 CUDA 軟連結、套用 `patch-vllm-gguf-compat.py`、編譯雙架構插件並套用 `patch-loader-memory.py` |
| `scripts/install-nvidia-rtx.sh` | 編譯 `mavi-backend`、連接埠防衝突預檢、安裝 sudoers 與三個 systemd 服務 |
| `scripts/quick-deploy-rtx.sh` | 串聯以上全部步驟的一鍵快速部署入口 |
| `scripts/verify-deployment.sh` | 部署後全鏈路煙霧測試（健康、鑑權、文本、SSE、視覺 JSON） |

常用進階調優變數：
- `MAVI_LLAMA_CACHE_TYPE_K=q8_0` / `MAVI_LLAMA_CACHE_TYPE_V=q8_0`：16G/24G 顯卡大幅降低 `llama.cpp` KV 顯存佔用（16G 顯卡在 `quick-deploy-rtx.sh` 中預設自動啟用）。
- `MAVI_VLLM_KV_CACHE_DTYPE=fp8`：RTX 40 / RTX 50 原生 FP8 KV 快取。
- `MAVI_VLLM_ATTENTION_BACKEND=FLASHINFER`：Blackwell（SM 12.0）或特定 vLLM 版本顯式指定注意力後端。
- `MAVI_VLLM_ENFORCE_EAGER=0`：32G/48G 大顯存卡啟用 CUDA Graph。
- `MAVI_MAX_IMAGES_PER_PROMPT=3`：配合 `mavi-vision` 二次過濾多圖複核（最多 3 張圖）。
- `MAVI_CUDA_VISIBLE_DEVICES=0` / `MAVI_NVIDIA_GPU_INDEX=0`：多卡主機精確綁定推理與監控 GPU。

## 6. 串接 `mavi-vision` 二次過濾注意事項（共部署場景）

若部署於運行 `mavi-vision` 的現場主機（`codeploy` 模式）：
1. 在 `mavi-vllm` 管理介面建立專用 API Key（例如命名 `mavi-vision-secondary-filter`）。
2. 先備份 `mavi-vision` 原有 `aiReview*` 設定，再透過 `POST http://127.0.0.1:8000/api/settings` 熱更新（免重啟 `mavi-vision` 容器）：
   - `aiReviewEnabled=true`、`aiReviewProvider=openai`
   - `aiReviewApiUrl=http://127.0.0.1:18080/v1`、`aiReviewModel=liuxing`、`aiReviewApiKey=<專用 Key>`
3. 呼叫 `POST http://127.0.0.1:8000/api/ai-review/test` 確認 `ok: true` 即完成無縫切換。
