---
name: mavi-console
description: Develop or modify the mavi-vllm admin web console and management API, covering sessions, CSRF, settings forms, API key management, playground, overview telemetry, logs, and CSV export.
---

# Management Web Console & Admin API

## Code Map

| Behavior | Entry Points & Implementation |
| --- | --- |
| Layout, styles, i18n, and events | [static/index.html](../../static/index.html), [static/styles.css](../../static/styles.css), [static/i18n.js](../../static/i18n.js), [static/app.js](../../static/app.js). `MAVI_I18N` auto-detects browser language (`en`, `zh-CN`, `zh-TW`) with `localStorage` override; `S` holds frontend state; `enter`/`refresh`/`showTab` manage post-login init, polling, and tab routing |
| Login, sessions, password rotation | `login`, `session`, `new_session`, `password` in [backend/admin.cpp](../../backend/admin.cpp) and `password_hash` in [backend/crypto.cpp](../../backend/crypto.cpp) |
| Inference settings | Frontend `loadSettings`, `profileFor`, `renderContext`, `settings-form`; backend `Admin::settings` and `Store::recommendations` |
| API keys | `renderKeys` and modals backed by `/api/keys`, `/api/keys/{kid}/reveal`, etc.; persistence and lookup handled by `Store` |
| Playground | `chat-image`, `chat-form`, and `Admin::playground`. Browser manages multimodal history and SSE; admin forwards to the local gateway using the earliest enabled API key |
| Overview, audit, and export | `renderOverview`, `loadLogs`; backend `Store::usage`, `Runtime::logs`, and `Admin::export_csv` |

## Invariants to Preserve

- The UI is served by `mavi-backend admin`; static assets, management API calls, and CSV downloads use same-origin paths. `app.js` derives the external OpenAI Base URL from the current browser host plus `gateway_port` from `/api/overview` (defaulting to HTTP `80`). Changing the management host/IP may require signing in again.
- Overview badges (`#sidebar-host`, `#sidebar-gpu`, `#sidebar-engine`, `#gpu-device-tag`, `#settings-gpu-badge`) are populated dynamically from `/api/overview` (`hostname`, `engine_backend`, `hardware.gpu_name`, `hardware.compute_cap`, `hardware.gpu_total`) rather than hardcoded GPU strings.
- Standard management JSON bodies (login, settings, keys) are capped at 16 KiB; `/api/playground` keeps the 25 MiB body limit.
- `/api/login` validates `Origin` when provided and rate-limits failed attempts per IP. Admin sessions use an `HttpOnly`/`SameSite=Strict` `mavi_session` cookie with the token digest stored in SQLite. Protected write requests also require `X-CSRF-Token`; changing the password invalidates all existing sessions and returns a fresh CSRF token.
- Key listings return metadata and trailing characters only; full values are returned only on creation or authenticated reveal. SQLite stores the SHA-256 digest and Fernet ciphertext; toggling or deleting a key takes effect immediately on the gateway.
- The settings form reads `max_context` from `/api/recommendations`, autofills recommended values when concurrency changes, and accepts arbitrary integer token counts within range. Reload checks compare against `/api/overview.applied` (falling back to `config` only when missing).
- Playground keeps at most one image per request while preserving text history on image swap. Default output budget is `min(1024, floor(applied_context / 4))`. Dynamic labels and content must remain escaped or assigned via text nodes. `/api/playground` streams with fixed buffers and closes the upstream gateway socket when the client disconnects.

## Verification

When modifying DOM elements, update selectors in `static/index.html` and fixtures in `tests/frontend.cjs` together. When changing admin APIs, verify both browser calls and `tests/test_platform.py`. Consult [mavi-inference](../mavi-inference/SKILL.md) for capacity, reloads, and metrics, [mavi-gateway](../mavi-gateway/SKILL.md) for request policy and SSE, and [mavi-test](../mavi-test/SKILL.md) for test commands.
