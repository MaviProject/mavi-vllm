# mavi-vllm Project Guide

`mavi-vllm` is a single-host Ubuntu management platform for local LLM/VLM inference (`vLLM` and `llama.cpp`). The backend is written in C++20 using Boost.Asio/Beast, SQLite WAL, and OpenSSL, built via `CMakeLists.txt`. The frontend uses vanilla HTML/CSS/JavaScript. Separate `systemd` units run the management UI/API, the OpenAI-compatible gateway, and the local inference engine (NVIDIA RTX 40/50 CUDA or AMD Strix Halo Vulkan/ROCm). Python venvs handle vLLM and operational scripts, while Node.js runs jsdom UI tests.

## Task Routing

Pick one primary skill based on the behavior you are modifying or delivering, and read only its `SKILL.md` and the source files relevant to the current task. Read additional skills only when changes cross boundaries. Tools supporting skill discovery can index `skills/` by `name` and `description`, or you can open the files directly from the table below.

| Primary Task | Read | Source Entry Points |
| --- | --- | --- |
| Management UI, login, settings form, API key management, playground, logs & CSV | [mavi-console](skills/mavi-console/SKILL.md) | `static/`, `backend/admin.cpp` |
| OpenAI-compatible API, model alias, admission control, thinking policy, SSE & usage stats | [mavi-gateway](skills/mavi-gateway/SKILL.md) | `backend/gateway.cpp`, `backend/http.cpp` |
| Model launch & lifecycle, concurrency/context, KV capacity, GPU metrics, GGUF/MTP | [mavi-inference](skills/mavi-inference/SKILL.md) | `backend/runtime.cpp`, `backend/store.cpp` |
| Writing/selecting tests, regression checks, diagnosing test failures | [mavi-test](skills/mavi-test/SKILL.md) | `tests/`, `CMakeLists.txt`, `package.json` |
| Installation, migration, upgrade, rollback, RTX 40/50 & Strix Halo setup, systemd/firewall/desktop autostart | [mavi-deploy](skills/mavi-deploy/SKILL.md) | `scripts/quick-deploy-rtx.sh`, `scripts/install-nvidia-rtx.sh`, `scripts/install-system.sh`, `OPERATIONS.txt` |

- If settings form edits touch capacity validation or engine reload, also read `mavi-inference`. If playground edits touch SSE, model aliasing, or request policies, also read `mavi-gateway`.
- Consult `mavi-test` to choose verification commands. Only open its live-validation reference when a task requires real-host service verification.

## Service & Data Boundaries

| Default Listen | Entry Point | Responsibility |
| --- | --- | --- |
| `0.0.0.0:20204` (`MAVI_ADMIN_PORT`) | `mavi-backend admin` | Management web UI, `/api/*`, systemd service control, and hardware/metrics monitoring |
| `0.0.0.0:80` (`MAVI_GATEWAY_PORT`, e.g. `18080` in co-deployment) | `mavi-backend gateway` | External `/v1/*`, API key auth, request policy enforcement, and usage logging |
| `127.0.0.1:8000` (`MAVI_UPSTREAM_PORT`, e.g. `18000` in co-deployment) | `mavi-backend engine` → `vllm serve` or `llama-server` | Real model inference plus `/health` and `/metrics` |

The web playground follows `Browser -> /api/playground -> Gateway -> Inference Engine`. `backend/store.cpp` manages shared config, auth data, VRAM capacity tiers/recommendations, and telemetry. `MAVI_PLATFORM_ROOT` determines the application root (defaults to current working directory). `data/` stores the SQLite database, encryption key, and validation artifacts.

## Changes & Verification

- Treat source code, tests, and deployment scripts as the source of truth for current behavior. `README.md` provides a product overview, `docs/NVIDIA_RTX_40_50.md` covers RTX 40 (SM 8.9) and RTX 50 (SM 12.0) quick deployment, `docs/AMD_STRIX_HALO.md` covers AMD Strix Halo (`gfx1151`), and `OPERATIONS.txt` records the original deployment parameters and acceptance snapshot. Live host configuration always takes precedence on deployed machines.
- Preserve same-origin management requests, gateway authentication, and loopback-only binding for the raw inference engine. Check existing callers and existing SQLite schemas whenever changing protocols or persisted data.
- For backend changes, build with CMake and run `ctest --test-dir build --output-on-failure`. For frontend changes, run `npm run test:ui` after `npm ci`. Run live deployment, fault injection, reload, or soak tests only within authorized target hosts and maintenance windows.
- `build/`, `data/`, `backups/`, and `node_modules/` are local artifacts. Protect passwords, full API keys, `secret.key`, user prompts, and images — never write them to logs, test fixtures, or commits.
- Keep `AGENTS.md`, `skills/`, `docs/`, `README.md`, `OPERATIONS.txt`, backend source code, and operational scripts strictly in English. Non-English localized strings belong only to the platform's frontend i18n assets (`static/i18n.js`, language selector labels in `static/index.html`, and i18n tests).
