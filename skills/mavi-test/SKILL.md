---
name: mavi-test
description: Write or select tests for mavi-vllm, run local regression checks, and diagnose failures across mock backend, NVIDIA RTX 40/50 scripts, jsdom frontend, GGUF loader, and Ubuntu live validation.
---

# Testing & Regression Verification

Run commands from the repository root. Prefer isolated tests matching your change scope before invoking live-service validation.

| Change Scope | Command | Coverage & Dependencies |
| --- | --- | --- |
| Admin API, SQLite, gateway, launcher, telemetry, or RTX 40/50 scripts | Build then run `ctest --test-dir build --output-on-failure` | Runs `tests/test_platform.py` (Python 3 `unittest` against compiled C++ backend, loopback mock engine, and stub `systemctl` in temp dirs) and `tests/test_nvidia_scripts.py` (mock RTX 40/50 detection, build, model prep, compat patch, and quick-deploy dry-runs). Legacy Fernet interop additionally needs Python `cryptography` |
| NVIDIA RTX 40/50 scripts only | `python3 tests/test_nvidia_scripts.py` | Zero GPU or network required; exercises `detect-nvidia-gpu.sh`, `prepare-model-assets.sh`, `patch-vllm-gguf-compat.py`, `build-llamacpp-cuda.sh`, `build-vllm-gguf-plugin.sh`, `install-nvidia-rtx.sh`, and `quick-deploy-rtx.sh` |
| DOM, settings UI, dynamic GPU badges, address/port adaptation, playground | `npm run test:ui` (after `npm ci`) | [tests/frontend.cjs](../../tests/frontend.cjs) using `jsdom` and mocked `fetch`. Set `MAVI_TEST_PAGE_URL` to test alternate console origins |
| GGUF loader memory patch | `/home/mavi/inference/venv-vllm/bin/python tests/test_loader_memory.py` | Requires PyTorch, vLLM, and the patched plugin. Verifies byte-exact quantized tensors, embedding slicing/padding, and single/multi fused shard materialization |
| Post-deploy smoke verification | `MAVI_API_KEY='<key>' bash scripts/verify-deployment.sh` | Verifies admin/gateway/engine health, `401` enforcement, `/v1/models`, non-stream text, SSE TTFT, and multimodal PNG + `json_object` output against a live (or mock) instance |

## Targeting Regressions

- `PlatformTests` in [tests/test_platform.py](../../tests/test_platform.py) covers auth, settings/rollback, VRAM capacity tiers (`nvidia-16g/24g/32g/48g`, `strix-halo-64g`), RTX 40/50 `nvidia-smi` architecture parsing, `vllm`/`llamacpp` launchers, gateway policies, SSE, admission control, and disconnect cleanup. Narrow execution with e.g. `python3 tests/test_platform.py PlatformTests.test_nvidia_rtx40_rtx50_monitoring_tiers_and_launchers`. Defaults to `build/mavi-backend` (override with `MAVI_BACKEND_BINARY`).
- Validate boundary conditions by behavior: legal/illegal inputs, persisted reload state, upstream request bodies, disconnect cleanup (upstream close + admission slot release + DB record), and real DOM mutations.
- Backend tests isolate state via temporary `MAVI_PLATFORM_ROOT`, loopback bindings, and ephemeral ports. Live validation scripts share the `tests/` directory — select by file explicitly.

## When Live Service Validation Is Required

Only when the task explicitly requires real services, real GPUs, or operational acceptance, read [Ubuntu Live Validation](references/live-validation.md) and choose the matching script. Record exact commands, target environment, results, and missing dependencies, and report mock, jsdom, real-browser, and real-inference coverage separately.
