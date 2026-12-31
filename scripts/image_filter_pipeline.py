#!/usr/bin/env python3
"""High-throughput 3-stage secondary image filtering pipeline for mavi-vllm.

Architecture (designed for AMD Strix Halo 16C Zen 5 + Radeon 8060S + Qwen4-35B-A3B):
  Stage 0 (CPU parallel, ~5-15 ms/img, 0 GPU):
    - Decode validation & minimum dimension check
    - Exposure check (too dark / overexposed)
    - Flat / low-contrast image rejection
    - Blur detection via 3x3 Laplacian variance (NumPy vectorized)
    - Perceptual dHash near-duplicate deduplication
  Stage 1 (GPU fast screening, 512x512 32px-aligned JPEG Q85, 4-way concurrent):
    - Fixed system prompt prefix (reuses KV cache via --cache-reuse)
    - Ultra-compact JSON verdict {"p": 0|1|2, "c": "<short_code>"}
      p=1 -> pass, p=0 -> reject, p=2 -> uncertain (escalate to Stage 2)
  Stage 2 (GPU fine review, 1024x1024 32px-aligned JPEG Q90):
    - Only uncertain/borderline images from Stage 1 are re-evaluated at full detail
    - Final binary JSON verdict {"p": 0|1, "c": "<short_code>"}
"""

from __future__ import annotations

import argparse
import base64
import concurrent.futures
import dataclasses
import io
import json
import os
import pathlib
import re
import time
import urllib.error
import urllib.request
from typing import Any, Callable, Iterable, Sequence

from PIL import Image, ImageDraw, ImageFilter

try:
    import numpy as np
except ImportError:  # pragma: no cover - fallback when numpy is absent
    np = None  # type: ignore[assignment]


SUPPORTED_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".bmp"}

# Fixed system prompts (kept identical across all requests for KV prefix reuse)
STAGE1_SYSTEM_PROMPT = (
    "You are a strict secondary image quality reviewer. Judge whether the image is sharp, "
    "has an intact main subject, and is free of severe occlusion, blur, distortion, or irrelevant content. "
    "Output strictly one compact JSON line and nothing else: "
    '{"p":1,"c":"ok"} for clearly acceptable; '
    '{"p":0,"c":"blur|dark|cut|noise|irrelevant"} for clearly rejected; '
    '{"p":2,"c":"detail"} for borderline cases requiring higher-resolution review.'
)

STAGE2_SYSTEM_PROMPT = (
    "You are a strict final high-resolution image quality reviewer. Carefully inspect fine sharpness, "
    "text/subject completeness, and visual defects. "
    "Output strictly one compact JSON line and nothing else: "
    '{"p":1,"c":"ok"} to accept; '
    '{"p":0,"c":"blur|cut|defect|irrelevant"} to reject.'
)


@dataclasses.dataclass
class FilterThresholds:
    min_side: int = 160
    min_luma: float = 18.0
    max_luma: float = 242.0
    min_contrast_std: float = 10.0
    min_laplacian_var: float = 45.0
    dhash_max_hamming: int = 4
    stage1_max_edge: int = 512
    stage2_max_edge: int = 1024
    stage1_jpeg_quality: int = 85
    stage2_jpeg_quality: int = 90


@dataclasses.dataclass
class ImageVerdict:
    path: str
    passed: bool
    stage: str
    code: str
    cpu_ms: float = 0.0
    gpu_ms: float = 0.0
    metrics: dict[str, Any] = dataclasses.field(default_factory=dict)


def align_32(value: int, minimum: int = 64) -> int:
    aligned = max(minimum, (value // 32) * 32)
    return aligned


def compute_aligned_size(width: int, height: int, max_edge: int) -> tuple[int, int]:
    """Scale preserving aspect ratio so long edge <= max_edge and both sides are multiples of 32."""
    if width <= 0 or height <= 0:
        return (align_32(max_edge), align_32(max_edge))
    scale = min(1.0, max_edge / float(max(width, height)))
    new_w = align_32(int(round(width * scale)))
    new_h = align_32(int(round(height * scale)))
    return new_w, new_h


def compute_dhash(gray_img: Image.Image, hash_size: int = 8) -> int:
    """Compute 64-bit difference hash (dHash) on a grayscale Pillow image."""
    resized = gray_img.resize((hash_size + 1, hash_size), Image.Resampling.BILINEAR)
    pixels = list(resized.getdata())
    bits = 0
    for row in range(hash_size):
        offset = row * (hash_size + 1)
        for col in range(hash_size):
            bits = (bits << 1) | (1 if pixels[offset + col] > pixels[offset + col + 1] else 0)
    return bits


def hamming_distance(a: int, b: int) -> int:
    return bin(a ^ b).count("1")


def laplacian_variance(gray_img: Image.Image) -> float:
    """Compute focus score (3x3 Laplacian variance) on <=512px grayscale image."""
    w, h = gray_img.size
    if max(w, h) > 512:
        scale = 512.0 / max(w, h)
        gray_img = gray_img.resize((max(16, int(w * scale)), max(16, int(h * scale))), Image.Resampling.BILINEAR)
    if np is not None:
        arr = np.asarray(gray_img, dtype=np.float32)
        if arr.shape[0] < 3 or arr.shape[1] < 3:
            return 0.0
        lap = (
            arr[:-2, 1:-1] + arr[2:, 1:-1] + arr[1:-1, :-2] + arr[1:-1, 2:]
            - 4.0 * arr[1:-1, 1:-1]
        )
        return float(np.var(lap))
    # Pure Pillow fallback when numpy is unavailable
    edges = gray_img.filter(ImageFilter.Kernel((3, 3), [0, 1, 0, 1, -4, 1, 0, 1, 0], scale=1, offset=128))
    vals = [p - 128.0 for p in edges.getdata()]
    if not vals:
        return 0.0
    mean = sum(vals) / len(vals)
    return sum((v - mean) ** 2 for v in vals) / len(vals)


def encode_jpeg_data_url(img: Image.Image, max_edge: int, quality: int) -> tuple[str, tuple[int, int]]:
    rgb = img.convert("RGB")
    target = compute_aligned_size(rgb.width, rgb.height, max_edge)
    if target != rgb.size:
        rgb = rgb.resize(target, Image.Resampling.LANCZOS)
    buf = io.BytesIO()
    rgb.save(buf, format="JPEG", quality=quality, optimize=False)
    b64 = base64.b64encode(buf.getvalue()).decode("ascii")
    return f"data:image/jpeg;base64,{b64}", target


def cpu_prefilter_one(path: str, cfg: FilterThresholds) -> dict[str, Any]:
    """Run Stage 0 quality metrics and pre-encode Stage 1 JPEG on CPU."""
    t0 = time.perf_counter()
    try:
        with Image.open(path) as raw:
            raw.load()
            w, h = raw.size
            if min(w, h) < cfg.min_side:
                return {
                    "path": path,
                    "reject": "too_small",
                    "cpu_ms": round((time.perf_counter() - t0) * 1000.0, 2),
                    "metrics": {"width": w, "height": h},
                }
            gray = raw.convert("L")
            if np is not None:
                arr = np.asarray(gray, dtype=np.float32)
                luma = float(arr.mean())
                std = float(arr.std())
            else:
                vals = list(gray.getdata())
                luma = sum(vals) / len(vals)
                std = (sum((v - luma) ** 2 for v in vals) / len(vals)) ** 0.5

            dhash = compute_dhash(gray)
            metrics: dict[str, Any] = {
                "width": w,
                "height": h,
                "luma": round(luma, 1),
                "contrast_std": round(std, 1),
            }
            if luma < cfg.min_luma:
                return {"path": path, "reject": "too_dark", "dhash": dhash,
                        "cpu_ms": round((time.perf_counter() - t0) * 1000.0, 2), "metrics": metrics}
            if luma > cfg.max_luma:
                return {"path": path, "reject": "overexposed", "dhash": dhash,
                        "cpu_ms": round((time.perf_counter() - t0) * 1000.0, 2), "metrics": metrics}
            if std < cfg.min_contrast_std:
                return {"path": path, "reject": "low_contrast", "dhash": dhash,
                        "cpu_ms": round((time.perf_counter() - t0) * 1000.0, 2), "metrics": metrics}

            lap_var = laplacian_variance(gray)
            metrics["laplacian_var"] = round(lap_var, 1)
            if lap_var < cfg.min_laplacian_var:
                return {"path": path, "reject": "blur_cpu", "dhash": dhash,
                        "cpu_ms": round((time.perf_counter() - t0) * 1000.0, 2), "metrics": metrics}

            stage1_url, s1_size = encode_jpeg_data_url(raw, cfg.stage1_max_edge, cfg.stage1_jpeg_quality)
            metrics["stage1_size"] = f"{s1_size[0]}x{s1_size[1]}"
            return {
                "path": path,
                "reject": None,
                "dhash": dhash,
                "stage1_url": stage1_url,
                "cpu_ms": round((time.perf_counter() - t0) * 1000.0, 2),
                "metrics": metrics,
            }
    except Exception as exc:
        return {
            "path": path,
            "reject": "corrupt",
            "cpu_ms": round((time.perf_counter() - t0) * 1000.0, 2),
            "metrics": {"error": str(exc)[:120]},
        }


def parse_compact_verdict(content: str, allow_uncertain: bool) -> tuple[int, str]:
    """Parse {"p": 0|1|2, "c": "..."} robustly even if wrapped in code fences."""
    text = (content or "").strip()
    m = re.search(r"\{[^{}]*\}", text, flags=re.S)
    if m:
        try:
            obj = json.loads(m.group(0))
            raw_p = obj.get("p", obj.get("pass"))
            code = str(obj.get("c", obj.get("reason", "ok")) or "ok")[:24]
            if isinstance(raw_p, bool):
                p = 1 if raw_p else 0
            elif isinstance(raw_p, (int, float)):
                p = int(raw_p)
            else:
                p = 1 if str(raw_p).lower() in ("1", "true", "pass", "ok") else 0
            if p == 2 and not allow_uncertain:
                p = 1
            if p not in (0, 1, 2):
                p = 2 if allow_uncertain else 0
            return p, code
        except Exception:
            pass
    lower = text.lower()
    if '"p":1' in lower or '"p": 1' in lower or '"pass":true' in lower or '"pass": true' in lower:
        return 1, "ok"
    if '"p":0' in lower or '"p": 0' in lower or '"pass":false' in lower or '"pass": false' in lower:
        return 0, "reject"
    return (2 if allow_uncertain else 0), "parse_fallback"


def call_gateway_vlm(
    gateway_url: str,
    api_key: str,
    model: str,
    system_prompt: str,
    data_url: str,
    user_prompt: str = "Review this image according to the rules.",
    max_tokens: int = 24,
    timeout_s: float = 60.0,
) -> tuple[str, float, dict[str, Any]]:
    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": system_prompt},
            {
                "role": "user",
                "content": [
                    {"type": "text", "text": user_prompt},
                    {"type": "image_url", "image_url": {"url": data_url}},
                ],
            },
        ],
        "max_tokens": max_tokens,
        "temperature": 0.0,
        "reasoning_effort": "none",
        "chat_template_kwargs": {"enable_thinking": False},
    }
    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = urllib.request.Request(
        f"{gateway_url.rstrip('/')}/v1/chat/completions",
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers=headers,
    )
    t0 = time.perf_counter()
    with urllib.request.urlopen(req, timeout=timeout_s) as resp:
        body = json.loads(resp.read().decode("utf-8"))
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    content = body["choices"][0]["message"].get("content") or ""
    return content, elapsed_ms, body.get("usage", {})


def run_pipeline(
    image_paths: Sequence[str],
    gateway_url: str,
    api_key: str,
    model: str = "liuxing",
    thresholds: FilterThresholds | None = None,
    cpu_workers: int | None = None,
    gpu_concurrency: int = 4,
    stage1_prompt: str = STAGE1_SYSTEM_PROMPT,
    stage2_prompt: str = STAGE2_SYSTEM_PROMPT,
    vlm_caller: Callable[..., tuple[str, float, dict[str, Any]]] = call_gateway_vlm,
) -> tuple[list[ImageVerdict], dict[str, Any]]:
    cfg = thresholds or FilterThresholds()
    cpu_workers = cpu_workers or max(2, min(16, (os.cpu_count() or 4)))
    t_total = time.perf_counter()

    # Stage 0: parallel CPU pre-filtering + Stage 1 JPEG encoding
    t_s0 = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=cpu_workers) as pool:
        s0_items = list(pool.map(lambda p: cpu_prefilter_one(p, cfg), image_paths))

    verdicts: dict[str, ImageVerdict] = {}
    seen_hashes: list[int] = []
    stage1_queue: list[dict[str, Any]] = []
    cpu_rejected = 0
    dedup_rejected = 0

    for item in s0_items:
        p = item["path"]
        if item["reject"] is not None:
            cpu_rejected += 1
            verdicts[p] = ImageVerdict(
                path=p, passed=False, stage="stage0_cpu", code=item["reject"],
                cpu_ms=item["cpu_ms"], metrics=item["metrics"],
            )
            continue
        dh = item["dhash"]
        is_dup = any(hamming_distance(dh, prev) <= cfg.dhash_max_hamming for prev in seen_hashes)
        if is_dup:
            dedup_rejected += 1
            verdicts[p] = ImageVerdict(
                path=p, passed=False, stage="stage0_dedup", code="near_duplicate",
                cpu_ms=item["cpu_ms"], metrics=item["metrics"],
            )
            continue
        seen_hashes.append(dh)
        stage1_queue.append(item)
    stage0_wall_s = time.perf_counter() - t_s0

    # Stage 1: fast 512x512 GPU screening
    t_s1 = time.perf_counter()
    stage2_queue: list[dict[str, Any]] = []

    def run_s1(item: dict[str, Any]) -> tuple[dict[str, Any], int, str, float, dict[str, Any]]:
        content, ms, usage = vlm_caller(
            gateway_url=gateway_url,
            api_key=api_key,
            model=model,
            system_prompt=stage1_prompt,
            data_url=item["stage1_url"],
            max_tokens=24,
        )
        p_code, reason = parse_compact_verdict(content, allow_uncertain=True)
        return item, p_code, reason, ms, usage

    if stage1_queue:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, gpu_concurrency)) as pool:
            for item, p_code, reason, ms, usage in pool.map(run_s1, stage1_queue):
                item["s1_ms"] = round(ms, 1)
                item["metrics"]["s1_prompt_tokens"] = usage.get("prompt_tokens", 0)
                item["metrics"]["s1_completion_tokens"] = usage.get("completion_tokens", 0)
                if p_code == 2:
                    stage2_queue.append(item)
                else:
                    verdicts[item["path"]] = ImageVerdict(
                        path=item["path"], passed=(p_code == 1), stage="stage1_512",
                        code=reason, cpu_ms=item["cpu_ms"], gpu_ms=round(ms, 1),
                        metrics=item["metrics"],
                    )
    stage1_wall_s = time.perf_counter() - t_s1

    # Stage 2: 1024x1024 fine review for uncertain borderline items only
    t_s2 = time.perf_counter()

    def run_s2(item: dict[str, Any]) -> tuple[dict[str, Any], int, str, float, dict[str, Any]]:
        with Image.open(item["path"]) as raw:
            s2_url, s2_size = encode_jpeg_data_url(raw, cfg.stage2_max_edge, cfg.stage2_jpeg_quality)
        item["metrics"]["stage2_size"] = f"{s2_size[0]}x{s2_size[1]}"
        content, ms, usage = vlm_caller(
            gateway_url=gateway_url,
            api_key=api_key,
            model=model,
            system_prompt=stage2_prompt,
            data_url=s2_url,
            max_tokens=24,
        )
        p_code, reason = parse_compact_verdict(content, allow_uncertain=False)
        return item, p_code, reason, ms, usage

    if stage2_queue:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, min(gpu_concurrency, len(stage2_queue)))) as pool:
            for item, p_code, reason, ms, usage in pool.map(run_s2, stage2_queue):
                item["metrics"]["s2_prompt_tokens"] = usage.get("prompt_tokens", 0)
                item["metrics"]["s2_completion_tokens"] = usage.get("completion_tokens", 0)
                verdicts[item["path"]] = ImageVerdict(
                    path=item["path"], passed=(p_code == 1), stage="stage2_1024",
                    code=reason, cpu_ms=item["cpu_ms"],
                    gpu_ms=round(item.get("s1_ms", 0.0) + ms, 1),
                    metrics=item["metrics"],
                )
    stage2_wall_s = time.perf_counter() - t_s2
    total_wall_s = time.perf_counter() - t_total

    ordered = [verdicts[p] for p in image_paths]
    total_n = len(ordered)
    summary = {
        "total_images": total_n,
        "passed": sum(1 for v in ordered if v.passed),
        "rejected": sum(1 for v in ordered if not v.passed),
        "stage0_cpu_rejected": cpu_rejected,
        "stage0_dedup_rejected": dedup_rejected,
        "stage1_gpu_screened": len(stage1_queue),
        "stage2_gpu_escalated": len(stage2_queue),
        "gpu_calls_saved_pct": round((cpu_rejected + dedup_rejected) / total_n * 100.0, 1) if total_n else 0.0,
        "stage0_wall_s": round(stage0_wall_s, 3),
        "stage1_wall_s": round(stage1_wall_s, 3),
        "stage2_wall_s": round(stage2_wall_s, 3),
        "total_wall_s": round(total_wall_s, 3),
        "effective_img_per_min": round(total_n / total_wall_s * 60.0, 1) if total_wall_s > 0 else 0.0,
        "effective_ms_per_img": round(total_wall_s / total_n * 1000.0, 1) if total_n else 0.0,
    }
    return ordered, summary


def collect_images(paths: Iterable[str]) -> list[str]:
    found: list[str] = []
    for raw in paths:
        p = pathlib.Path(raw)
        if p.is_dir():
            for child in sorted(p.rglob("*")):
                if child.is_file() and child.suffix.lower() in SUPPORTED_EXTS:
                    found.append(str(child))
        elif p.is_file():
            found.append(str(p))
    return found


def generate_synthetic_dataset(out_dir: pathlib.Path, count: int = 40, seed: int | None = None) -> list[str]:
    """Generate realistic mixed uncached dataset: 15% dark/flat, 20% blurry, 15% near-dup, 50% sharp."""
    if seed is None:
        seed = int(time.time() * 1000) % 100000
    out_dir.mkdir(parents=True, exist_ok=True)
    paths: list[str] = []
    base_sharp_path: pathlib.Path | None = None

    for i in range(count):
        p = out_dir / f"img_{seed}_{i:03d}.jpg"
        bucket = i % 20
        if bucket in (0, 1, 2):  # 15% dark/overexposed/flat
            color = (6, 6, 8) if bucket == 0 else ((250, 250, 250) if bucket == 1 else (128, 128, 128))
            im = Image.new("RGB", (1024, 1024), color)
        elif bucket in (3, 4, 5, 6):  # 20% blurry
            im = Image.new("RGB", (1024, 1024), (40 + (i * 3 + seed) % 120, 80, 140))
            d = ImageDraw.Draw(im)
            d.rectangle([180, 180, 820, 820], fill=(220, 150, 60))
            im = im.filter(ImageFilter.GaussianBlur(radius=14))
        elif bucket in (7, 8, 9) and base_sharp_path is not None:  # 15% near-duplicate
            with Image.open(base_sharp_path) as src:
                im = src.copy()
                d = ImageDraw.Draw(im)
                d.point((10 + i, 10 + i), fill=(255, 0, 0))
        else:  # 50% sharp varied unique scenes
            im = Image.new("RGB", (1024, 1024),
                           ((i * 37 + seed) % 180 + 35, (i * 61 + seed * 3) % 160 + 45, (i * 89 + seed * 7) % 160 + 45))
            d = ImageDraw.Draw(im)
            for k in range(28):
                x0 = (i * 53 + k * 97 + seed) % 900
                y0 = (i * 71 + k * 83 + seed * 5) % 900
                d.rectangle([x0, y0, x0 + 80, y0 + 60], outline=(255, 255, 255), width=3,
                            fill=((k * 43 + i * 17 + seed) % 255, (k * 79 + seed) % 255, (i * 29 + 120) % 255))
            d.line([(50, 50), (960, 960)], fill=(15, 15, 15), width=4)
            d.line([(960, 50), (50, 960)], fill=(240, 240, 20), width=4)
            if base_sharp_path is None:
                base_sharp_path = p
        im.save(p, format="JPEG", quality=92)
        paths.append(str(p))
    return paths


def main() -> None:
    parser = argparse.ArgumentParser(description="3-stage accelerated secondary image filter for mavi-vllm")
    parser.add_argument("inputs", nargs="*", help="Image files or directories to filter")
    parser.add_argument("--gateway", default=os.environ.get("MAVI_GATEWAY_URL", "http://127.0.0.1:80"))
    parser.add_argument("--api-key", default=os.environ.get("MAVI_API_KEY", ""))
    parser.add_argument("--model", default=os.environ.get("MAVI_MODEL", "liuxing"))
    parser.add_argument("--concurrency", type=int, default=4, help="GPU parallel requests (recommended 2 or 4)")
    parser.add_argument("--cpu-workers", type=int, default=0, help="CPU pre-filter worker count (0=auto)")
    parser.add_argument("--stage1-edge", type=int, default=512, help="Stage 1 max edge (32px aligned)")
    parser.add_argument("--stage2-edge", type=int, default=1024, help="Stage 2 fine-review max edge")
    parser.add_argument("--min-blur", type=float, default=45.0, help="Min Laplacian variance (higher = stricter)")
    parser.add_argument("--output-jsonl", default="", help="Optional path to write per-image JSONL verdicts")
    parser.add_argument("--benchmark", type=int, default=0, help="Generate N synthetic mixed images and benchmark")
    args = parser.parse_args()

    cfg = FilterThresholds(
        stage1_max_edge=args.stage1_edge,
        stage2_max_edge=args.stage2_edge,
        min_laplacian_var=args.min_blur,
    )
    if args.benchmark > 0:
        tmp_dir = pathlib.Path(f"/tmp/mavi_filter_bench_{int(time.time())}")
        images = generate_synthetic_dataset(tmp_dir, count=args.benchmark)
    else:
        images = collect_images(args.inputs)
        if not images:
            parser.error("No input images found. Provide files/directories or use --benchmark N.")

    verdicts, summary = run_pipeline(
        image_paths=images,
        gateway_url=args.gateway,
        api_key=args.api_key,
        model=args.model,
        thresholds=cfg,
        cpu_workers=args.cpu_workers or None,
        gpu_concurrency=args.concurrency,
    )
    if args.output_jsonl:
        with open(args.output_jsonl, "w", encoding="utf-8") as out:
            for v in verdicts:
                out.write(json.dumps(dataclasses.asdict(v), ensure_ascii=False) + "\n")
    print(json.dumps(summary, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
