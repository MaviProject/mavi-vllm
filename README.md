# mavi-vllm Management Platform

`mavi-vllm` is a single-host Ubuntu management platform for local LLM/VLM inference supporting **NVIDIA RTX 40 Series (Ada Lovelace / SM 8.9)**, **NVIDIA RTX 50 Series (Blackwell / SM 12.0)**, and **AMD Strix Halo (`gfx1151`)** across both **`vLLM`** and **`llama.cpp`** backends. Administrators can start/stop the model, tune VRAM-aware concurrency and context settings, test text and image inference in the browser, and issue per-client API keys. Clients connect through a standard OpenAI-compatible API.

![Overview dashboard showing model status, GPU VRAM usage, and lifecycle controls](docs/images/overview.jpg)

Screenshots are from an earlier reference deployment. Model names, endpoints, GPU badges, and metrics reflect the live host at runtime.

## Features & Console

| Section | Capabilities |
| --- | --- |
| Overview | Start, stop, or restart inference. Stopping inference releases GPU VRAM while keeping the management console online. Dynamically displays GPU model, compute capability (`SM 8.9` / `SM 12.0` / `gfx1151`), VRAM usage, and active backend (`vLLM` / `llama.cpp`). |
| Inference Settings | Configure external model alias, concurrency (`1–8`), context length, thinking policy, and boot autostart. Changing concurrency autofills recommended context length based on VRAM tier and measured KV capacity. |
| Playground | Send text or single-image prompts directly from the browser with streaming responses and token usage. Supports vision understanding and MTP acceleration. |
| API Access | Create multiple independent API keys, track per-key call counts, and disable or revoke keys immediately. |
| Observability & Security | View request counts, success rate, throughput, latency, P95, TTFT, MTP acceptance, and engine logs; export CSV; rotate the admin password. |

### Inference Settings

Pick a quick concurrency preset or enter any integer concurrency `1–8`, then set context length within the host's capacity bound. Updating concurrency or context while running reloads the inference engine.

![Inference settings showing custom concurrency/context, capacity recommendations, and autostart toggle](docs/images/inference-settings.jpg)

### Playground

Once the engine is ready, send text prompts or attach an image to verify multimodal inference and streaming output.

![Playground showing model response and image attachment control](docs/images/playground.jpg)

### API Key Management

Create isolated credentials per client or application. Leave the custom value blank to auto-generate a secure key.

![Add API Key dialog with key name and optional custom value](docs/images/add-api-key.jpg)

## Endpoints & Usage

| Purpose | Address |
| --- | --- |
| LAN Management Console | `http://<Ubuntu-IP>:20204/` |
| Local Management Console | `http://127.0.0.1:20204/` |
| OpenAI-Compatible API Base URL | `http://<Ubuntu-IP>/v1` (or `http://<Ubuntu-IP>:18080/v1` in co-deployment mode) |

Replace `<Ubuntu-IP>` with your server's IP address. After signing in, copy the Base URL and an enabled API key from **API Access**, and use the model alias shown on **Overview** (defaults to `liuxing`).

The example below assumes `MAVI_API_KEY` is exported in your shell:

```bash
MAVI_BASE_URL='http://<Ubuntu-IP>/v1'

curl "$MAVI_BASE_URL/chat/completions" \
  -H "Authorization: Bearer $MAVI_API_KEY" \
  -H 'Content-Type: application/json' \
  --data '{"model":"liuxing","messages":[{"role":"user","content":"Hello, please introduce yourself."}]}'
```

Restrict HTTP deployments to trusted networks and change the default `admin` password under **Account Security** after first login.

## Deployment & Operations

The management console, API gateway, and engine launcher share a single C++20 binary (`mavi-vllm-backend`) run as three independent `systemd` services.

### Build & Isolated Tests

```bash
sudo apt install build-essential cmake libboost-dev libssl-dev libsqlite3-dev nlohmann-json3-dev
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel 2
ctest --test-dir build --output-on-failure
```

Backend tests launch local C++ processes against loopback mock engines in temporary directories. Installing `python3-cryptography` additionally verifies bidirectional compatibility with legacy SQLite Fernet keys.

### Quick Deployment & Guides

- [RTX 40 / RTX 50 Quick Deployment Guide](docs/NVIDIA_RTX_40_50.md): Driver/CUDA matrix for Ada Lovelace (`SM 8.9`) and Blackwell (`SM 12.0`), VRAM capacity tiers (`16G/24G/32G/48G`), dual-arch `vLLM`/`llama.cpp` builds, conflict-free co-deployment (`--preset codeploy`), one-command deployment ([`scripts/quick-deploy-rtx.sh`](scripts/quick-deploy-rtx.sh)), and E2E verification ([`scripts/verify-deployment.sh`](scripts/verify-deployment.sh)).
- [AMD Strix Halo Guide](docs/AMD_STRIX_HALO.md): `gfx1151` unified-memory `llama.cpp` Vulkan deployment ([`scripts/install-amd-strix-halo.sh`](scripts/install-amd-strix-halo.sh)).
- [Operations Reference](OPERATIONS.txt): Original reference host parameters, model paths, validation artifacts, and production boundaries.
- [Legacy Single-Host Installer](scripts/install-system.sh): Default 24 GB single-host vLLM systemd setup.
- [`backend/`](backend/): Management API, OpenAI gateway, SQLite store, and engine launcher; [`static/`](static/): Management web UI.
- [`tests/`](tests/): Backend, NVIDIA script, frontend (`npm run test:ui`), and live validation suites.
