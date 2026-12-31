---
name: mavi-gateway
description: Modify the mavi-vllm OpenAI-compatible gateway, including Bearer/API key authentication, model aliasing, request validation and admission control, thinking policy, SSE streaming, disconnect cleanup, and usage tracking.
---

# OpenAI-Compatible Gateway

## Request Path

1. `Gateway::handle` in [backend/gateway.cpp](../../backend/gateway.cpp) extracts `Authorization: Bearer` or `X-API-Key` and checks enabled state via `Store::lookup_key` in [backend/store.cpp](../../backend/store.cpp). `/v1/models` returns the public alias and applied `max_model_len`.
2. POST is accepted on `/v1/chat/completions`, `/v1/completions`, and `/v1/responses`. In-process `Admission` caps active + queued requests at `min(16, applied_concurrency + 6)`, returning `429` with `Retry-After: 3` when saturated.
3. `Connection::read_body` in [backend/http.cpp](../../backend/http.cpp) limits request bodies and chunked uploads to 25 MiB and 30 s, returning `413` or `408` on limit violations. Payloads must be JSON objects and `model` must match the configured public alias.
4. `enforce_policy` validates candidate count, output token caps, and template fields, then rewrites `model` to the internal engine alias. `Upstream` calls the loopback inference engine with the shared internal key, and `rename_model` restores the public alias in JSON, SSE, and nested Responses payloads.

## Policy & Stream Lifecycle

- Only a single candidate per request is allowed; `n > 1`, `best_of > 1`, beam search, and batched raw completion prompts are rejected. Explicit output token limits are capped at `min(4096, applied_context)`. Client-supplied chat templates or continuation control parameters are rejected.
- When `thinking_enabled=false`, the gateway overrides `chat_template_kwargs.enable_thinking=false` and sets `reasoning_effort="none"` (Chat Completions) or `reasoning={"effort":"none"}` (Responses). Raw `/v1/completions` returns `400` in this mode. Alias and thinking policy read current `config`; capacity bounds prefer `applied_config`.
- For non-Responses SSE streams, the gateway enables `stream_options.include_usage=true` upstream for accounting and strips appended usage-only frames if the client did not request usage. Handles `[DONE]`, `response.completed`, upstream errors/truncation, client disconnects, and TTFT on the first substantive delta.
- `Connection::watch_disconnect` covers both waiting for upstream headers and streaming body reads. Scope guards guarantee upstream closure, admission slot release, and single-write `RequestLog` recording. SSE frames are forwarded one event at a time to bound memory under slow clients.
- `Store::record` persists HTTP status, outcome, latency, TTFT, token counts, and key metadata without storing prompts, images, or full keys. Admission counters and SQLite access run on a single Asio event loop.

## Verification

Use the loopback mock engine in [tests/test_platform.py](../../tests/test_platform.py) to cover payload validation, policies, aliasing, overload, SSE accounting, and early disconnect cleanup. When changing SSE output format, also verify playground parsing in `static/app.js`. See [mavi-test](../mavi-test/SKILL.md) for live protocol checks.
