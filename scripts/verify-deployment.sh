#!/usr/bin/env bash
set -euo pipefail

# End-to-end smoke verification for a deployed mavi-vllm instance on RTX 40 / RTX 50.
# Verifies health endpoints, 401 auth enforcement, /v1/models, non-stream text,
# SSE streaming (TTFT), and vision + JSON structured output without logging any API keys.

ADMIN_PORT="${MAVI_ADMIN_PORT:-20204}"
GATEWAY_PORT="${MAVI_GATEWAY_PORT:-80}"
UPSTREAM_PORT="${MAVI_UPSTREAM_PORT:-8000}"
HOST="${MAVI_VERIFY_HOST:-127.0.0.1}"
WAIT_SEC="${MAVI_VERIFY_WAIT_SEC:-120}"
SKIP_VISION=0
MODEL_OVERRIDE="${MAVI_VERIFY_MODEL:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOST="$2"; shift ;;
    --admin-port) ADMIN_PORT="$2"; shift ;;
    --gateway-port) GATEWAY_PORT="$2"; shift ;;
    --upstream-port) UPSTREAM_PORT="$2"; shift ;;
    --model) MODEL_OVERRIDE="$2"; shift ;;
    --wait-sec) WAIT_SEC="$2"; shift ;;
    --skip-vision) SKIP_VISION=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: MAVI_API_KEY=<key> bash scripts/verify-deployment.sh [options]

Options:
  --host <ip>           Target host (default: 127.0.0.1)
  --admin-port <port>   Management UI port (default: 20204)
  --gateway-port <port> Gateway port (default: 80; use 18080 for codeploy)
  --upstream-port <p>   Engine port (default: 8000; use 18000 for codeploy)
  --model <name>        Model name override (default: auto from /v1/models)
  --wait-sec <sec>      Max seconds to wait for engine /health (default: 120)
  --skip-vision         Skip multimodal PNG + JSON structured output check

Environment:
  MAVI_API_KEY          API key for authenticated OpenAI gateway checks (never printed)
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

python3 - "$HOST" "$ADMIN_PORT" "$GATEWAY_PORT" "$UPSTREAM_PORT" "$WAIT_SEC" "$SKIP_VISION" "$MODEL_OVERRIDE" <<'PY'
import base64
import http.client
import json
import os
import struct
import subprocess
import sys
import time
import zlib

host = sys.argv[1]
admin_port = int(sys.argv[2])
gateway_port = int(sys.argv[3])
upstream_port = int(sys.argv[4])
wait_sec = int(sys.argv[5])
skip_vision = sys.argv[6] == "1"
model_override = sys.argv[7]
api_key = os.environ.get("MAVI_API_KEY", "").strip()


def req(port, method, path, body=None, headers=None, timeout=60):
    hdrs = dict(headers or {})
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
    conn = http.client.HTTPConnection(host, port, timeout=timeout)
    t0 = time.monotonic()
    try:
        conn.request(method, path, data, hdrs)
        resp = conn.getresponse()
        raw = resp.read()
        ms = (time.monotonic() - t0) * 1000.0
        return resp.status, raw, dict(resp.getheaders()), ms
    finally:
        conn.close()


def make_test_png_b64() -> str:
    # Minimal valid 8x8 RGB PNG (red/blue split) generated with stdlib only
    w, h = 8, 8
    rows = bytearray()
    for y in range(h):
        rows.append(0)
        for x in range(w):
            rows.extend((220, 40, 40) if x < 4 else (40, 80, 220))
    def chunk(tag: bytes, payload: bytes) -> bytes:
        return struct.pack("!I", len(payload)) + tag + payload + struct.pack("!I", zlib.crc32(tag + payload) & 0xFFFFFFFF)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack("!IIBBBBB", w, h, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(bytes(rows)))
        + chunk(b"IEND", b"")
    )
    return "data:image/png;base64," + base64.b64encode(png).decode("ascii")


print("=== mavi-vllm Deployment Verification ===")

# 1. Admin health
status, raw, _, ms = req(admin_port, "GET", "/api/health", timeout=5)
assert status == 200, f"Admin /api/health failed: HTTP {status}"
print(f"[PASS] Admin /api/health (:{admin_port}) -> HTTP 200 ({ms:.0f} ms)")

# 2. Gateway health
status, raw, _, ms = req(gateway_port, "GET", "/health", timeout=5)
assert status == 200, f"Gateway /health failed: HTTP {status}"
print(f"[PASS] Gateway /health (:{gateway_port}) -> HTTP 200 ({ms:.0f} ms)")

# 3. Engine health (wait for cold start if loading)
if host in ("127.0.0.1", "localhost"):
    deadline = time.monotonic() + max(1, wait_sec)
    engine_ok = False
    while time.monotonic() <= deadline:
        try:
            st, _, _, ems = req(upstream_port, "GET", "/health", timeout=3)
            if st == 200:
                print(f"[PASS] Engine /health (127.0.0.1:{upstream_port}) -> HTTP 200 ({ems:.0f} ms)")
                engine_ok = True
                break
        except OSError:
            pass
        time.sleep(1.0)
    if not engine_ok:
        sys.stderr.write(f"[FAIL] Engine /health (127.0.0.1:{upstream_port}) did not become ready within {wait_sec}s\n")
        sys.exit(1)

# 4. Unauthenticated gateway rejection
status, _, _, _ = req(gateway_port, "GET", "/v1/models", timeout=5)
assert status == 401, f"Expected HTTP 401 for unauthenticated /v1/models, got {status}"
print("[PASS] Gateway auth enforcement (/v1/models without key -> HTTP 401)")

if not api_key:
    print("[SKIP] Set MAVI_API_KEY=<key> to run authenticated text, SSE, and vision checks.")
    sys.exit(0)

auth = {"Authorization": f"Bearer {api_key}"}

# 5. Authenticated /v1/models
status, raw, _, ms = req(gateway_port, "GET", "/v1/models", headers=auth, timeout=10)
assert status == 200, f"Authenticated /v1/models failed: HTTP {status}"
models_data = json.loads(raw)
model_name = model_override or models_data["data"][0]["id"]
print(f"[PASS] /v1/models -> model={model_name} ({ms:.0f} ms)")

# 6. Non-stream text inference
status, raw, _, ms = req(
    gateway_port,
    "POST",
    "/v1/chat/completions",
    body={
        "model": model_name,
        "messages": [{"role": "user", "content": "Reply with exactly OK."}],
        "max_tokens": 16,
        "temperature": 0,
    },
    headers=auth,
    timeout=60,
)
assert status == 200, f"Non-stream text failed: HTTP {status} {raw[:200]!r}"
reply = json.loads(raw)
content = reply["choices"][0]["message"].get("content", "").strip()
assert content, "Empty completion content"
print(f"[PASS] Non-stream text -> {ms:.0f} ms (tokens={reply.get('usage', {})})")

# 7. Streaming SSE inference + TTFT
conn = http.client.HTTPConnection(host, gateway_port, timeout=60)
t0 = time.monotonic()
ttft_ms = None
chunks = 0
done_seen = False
try:
    payload = json.dumps({
        "model": model_name,
        "messages": [{"role": "user", "content": "Count 1 2 3."}],
        "max_tokens": 24,
        "temperature": 0,
        "stream": True,
    }).encode("utf-8")
    conn.request("POST", "/v1/chat/completions", payload, {**auth, "Content-Type": "application/json"})
    resp = conn.getresponse()
    assert resp.status == 200, f"SSE stream failed: HTTP {resp.status}"
    for raw_line in resp:
        line = raw_line.decode("utf-8", errors="replace").strip()
        if not line.startswith("data:"):
            continue
        item = line[5:].strip()
        if item == "[DONE]":
            done_seen = True
            break
        if ttft_ms is None:
            ttft_ms = (time.monotonic() - t0) * 1000.0
        chunks += 1
finally:
    conn.close()
total_sse_ms = (time.monotonic() - t0) * 1000.0
assert done_seen and chunks > 0, f"SSE stream incomplete (chunks={chunks}, done={done_seen})"
print(f"[PASS] SSE streaming -> TTFT={ttft_ms:.0f} ms, total={total_sse_ms:.0f} ms, chunks={chunks}")

# 8. Vision + JSON structured output check
if not skip_vision:
    status, raw, _, ms = req(
        gateway_port,
        "POST",
        "/v1/chat/completions",
        body={
            "model": model_name,
            "messages": [
                {
                    "role": "user",
                    "content": [
                        {"type": "text", "text": 'Return JSON {"ok": true, "has_image": true} describing this test image.'},
                        {"type": "image_url", "image_url": {"url": make_test_png_b64()}},
                    ],
                }
            ],
            "response_format": {"type": "json_object"},
            "max_tokens": 64,
            "temperature": 0,
        },
        headers=auth,
        timeout=90,
    )
    assert status == 200, f"Vision JSON check failed: HTTP {status} {raw[:200]!r}"
    vreply = json.loads(raw)
    vtext = vreply["choices"][0]["message"].get("content", "").strip()
    parsed = json.loads(vtext)
    assert isinstance(parsed, dict), f"Expected JSON object from vision check, got {type(parsed)}"
    print(f"[PASS] Vision + json_object -> {ms:.0f} ms")

# 9. Optional GPU snapshot
try:
    out = subprocess.check_output(
        ["nvidia-smi", "--query-gpu=name,compute_cap,memory.used,memory.total", "--format=csv,noheader"],
        text=True,
        stderr=subprocess.DEVNULL,
    ).strip()
    if out:
        print(f"[INFO] GPU: {out.splitlines()[0]}")
except Exception:
    pass

print("ALL CHECKS PASSED.")
PY
