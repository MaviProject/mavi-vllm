#!/usr/bin/env python3
"""Unit tests for the 3-stage CPU+VLM image filtering pipeline."""

import pathlib
import sys
import tempfile
import unittest

from PIL import Image, ImageDraw, ImageFilter

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "scripts"))
import image_filter_pipeline as ifp


class ImageFilterPipelineTests(unittest.TestCase):
    def test_align_32_and_compact_verdict_parsing(self):
        self.assertEqual(ifp.compute_aligned_size(1920, 1080, 512), (512, 288))
        self.assertEqual(ifp.compute_aligned_size(1000, 1000, 1024), (992, 992))
        self.assertEqual(ifp.parse_compact_verdict('{"p":1,"c":"ok"}', True), (1, "ok"))
        self.assertEqual(ifp.parse_compact_verdict('```json\n{"p": 2, "c": "detail"}\n```', True), (2, "detail"))
        self.assertEqual(ifp.parse_compact_verdict('{"p": 2, "c": "detail"}', False), (1, "detail"))
        self.assertEqual(ifp.parse_compact_verdict('{"p":0,"c":"blur"}', False), (0, "blur"))

    def test_three_stage_funnel_filters_cpu_and_escalates_borderline(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            # 1. Dark image -> rejected at Stage 0
            dark = root / "01_dark.jpg"
            Image.new("RGB", (600, 600), (5, 5, 5)).save(dark)

            # 2. Blurry image -> rejected at Stage 0
            blur = root / "02_blur.jpg"
            im = Image.new("RGB", (600, 600), (100, 120, 140))
            ImageDraw.Draw(im).rectangle([100, 100, 500, 500], fill=(220, 180, 60))
            im.filter(ImageFilter.GaussianBlur(radius=12)).save(blur)

            # 3. Sharp image -> passes Stage 0, screened at Stage 1
            sharp1 = root / "03_sharp.jpg"
            im1 = Image.new("RGB", (1024, 1024), (90, 110, 130))
            d1 = ImageDraw.Draw(im1)
            for k in range(30):
                d1.rectangle([k * 30, (k * 47) % 900, k * 30 + 60, (k * 47) % 900 + 60],
                             outline=(255, 255, 255), width=3, fill=(200, (k * 40) % 255, 80))
            im1.save(sharp1, quality=95)

            # 4. Near-duplicate of sharp1 -> rejected at Stage 0 dedup
            dup1 = root / "04_dup.jpg"
            im1.save(dup1, quality=90)

            # 5. Borderline sharp image -> Stage 1 returns p=2, escalates to Stage 2
            sharp2 = root / "05_borderline.jpg"
            im2 = Image.new("RGB", (1024, 1024), (160, 80, 60))
            d2 = ImageDraw.Draw(im2)
            for k in range(30):
                d2.ellipse([k * 28, (k * 53) % 880, k * 28 + 70, (k * 53) % 880 + 70],
                           outline=(10, 10, 10), width=4, fill=(40, 210, (k * 30) % 255))
            im2.save(sharp2, quality=95)

            calls = []

            def fake_vlm(gateway_url, api_key, model, system_prompt, data_url, max_tokens=24, **kwargs):
                calls.append((system_prompt, len(data_url)))
                if system_prompt == ifp.STAGE1_SYSTEM_PROMPT:
                    if len([c for c in calls if c[0] == ifp.STAGE1_SYSTEM_PROMPT]) == 1:
                        return '{"p":1,"c":"ok"}', 120.0, {"prompt_tokens": 320, "completion_tokens": 8}
                    return '{"p":2,"c":"detail"}', 130.0, {"prompt_tokens": 320, "completion_tokens": 10}
                return '{"p":0,"c":"defect"}', 240.0, {"prompt_tokens": 1080, "completion_tokens": 10}

            verdicts, summary = ifp.run_pipeline(
                [str(dark), str(blur), str(sharp1), str(dup1), str(sharp2)],
                gateway_url="http://127.0.0.1:80",
                api_key="sk-test",
                gpu_concurrency=1,
                vlm_caller=fake_vlm,
            )
            by_name = {pathlib.Path(v.path).name: v for v in verdicts}
            self.assertEqual((by_name["01_dark.jpg"].passed, by_name["01_dark.jpg"].stage), (False, "stage0_cpu"))
            self.assertEqual((by_name["02_blur.jpg"].passed, by_name["02_blur.jpg"].stage), (False, "stage0_cpu"))
            self.assertEqual((by_name["03_sharp.jpg"].passed, by_name["03_sharp.jpg"].stage), (True, "stage1_512"))
            self.assertEqual((by_name["04_dup.jpg"].passed, by_name["04_dup.jpg"].stage), (False, "stage0_dedup"))
            self.assertEqual((by_name["05_borderline.jpg"].passed, by_name["05_borderline.jpg"].stage), (False, "stage2_1024"))
            self.assertEqual(summary["stage0_cpu_rejected"], 2)
            self.assertEqual(summary["stage0_dedup_rejected"], 1)
            self.assertEqual(summary["stage1_gpu_screened"], 2)
            self.assertEqual(summary["stage2_gpu_escalated"], 1)
            self.assertAlmostEqual(summary["gpu_calls_saved_pct"], 60.0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
