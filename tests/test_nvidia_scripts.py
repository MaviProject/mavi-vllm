"""Unit tests for NVIDIA RTX 40 (SM 8.9) & RTX 50 (SM 12.0) detection, build, and install scripts."""
from __future__ import annotations
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"


def make_mock_script(directory: Path, name: str, body: str) -> Path:
    path = directory / name
    path.write_text(f"#!/usr/bin/env bash\n{body}\n", encoding="utf-8")
    path.chmod(0o755)
    return path


class NvidiaRtxScriptsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)

    def _mock_tools(self, smi_line: str, cuda_version: str | None = "12.8"):
        smi = make_mock_script(self.tmp, "nvidia-smi", f"printf '%s\\n' '{smi_line}'")
        env = {**os.environ, "MAVI_NVIDIA_SMI": str(smi)}
        if cuda_version is not None:
            nvcc = make_mock_script(
                self.tmp,
                "nvcc",
                f"printf 'nvcc: NVIDIA (R) Cuda compiler driver\\nCuda compilation tools, release {cuda_version}, V{cuda_version}.0\\n'",
            )
            env["MAVI_NVCC"] = str(nvcc)
        else:
            env["MAVI_NVCC"] = str(self.tmp / "missing-nvcc")
        return env

    def test_detect_rtx_4080_super_32g_portable_cuda128(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 4080 SUPER, 8.9, 32760, 595.99.02", "12.8")
        res = subprocess.run(
            ["bash", str(SCRIPTS / "detect-nvidia-gpu.sh"), "--json"],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        data = json.loads(res.stdout)
        self.assertEqual(data["GPU_ARCH_FAMILY"], "ada")
        self.assertEqual(data["GPU_COMPUTE_CAP"], "8.9")
        self.assertEqual(data["CAPACITY_TIER"], "nvidia-32g")
        self.assertEqual(data["CMAKE_CUDA_ARCHITECTURES"], "89;120")
        self.assertEqual(data["TORCH_CUDA_ARCH_LIST"], "8.9;12.0+PTX")
        self.assertEqual(data["CUDA_COMPAT_OK"], 1)

    def test_detect_rtx_5090_32g_blackwell_cuda130(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 5090, 12.0, 32607, 575.51.03", "13.0")
        res = subprocess.run(
            ["bash", str(SCRIPTS / "detect-nvidia-gpu.sh"), "--json"],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        data = json.loads(res.stdout)
        self.assertEqual(data["GPU_ARCH_FAMILY"], "blackwell")
        self.assertEqual(data["GPU_ARCH_LABEL"], "Blackwell (SM 12.0)")
        self.assertEqual(data["GPU_SERIES"], "RTX 50")
        self.assertEqual(data["CAPACITY_TIER"], "nvidia-32g")
        self.assertEqual(data["CMAKE_CUDA_ARCHITECTURES"], "89;120")
        self.assertEqual(data["TORCH_CUDA_ARCH_LIST"], "8.9;12.0+PTX")
        self.assertEqual(data["CUDA_COMPAT_OK"], 1)

    def test_detect_rtx_5080_16g_recommends_kv_quant(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 5080, 12.0, 16303, 572.16", "12.8")
        res = subprocess.run(
            ["bash", str(SCRIPTS / "detect-nvidia-gpu.sh"), "--json"],
            env={**env, "MAVI_PORTABLE_ARCHS": "0"},
            check=True,
            capture_output=True,
            text=True,
        )
        data = json.loads(res.stdout)
        self.assertEqual(data["CAPACITY_TIER"], "nvidia-16g")
        self.assertEqual(data["CMAKE_CUDA_ARCHITECTURES"], "120")
        self.assertEqual(data["TORCH_CUDA_ARCH_LIST"], "12.0+PTX")
        self.assertEqual(data["RECOMMENDED_LLAMA_CACHE_K"], "q8_0")
        self.assertEqual(data["RECOMMENDED_VLLM_KV_DTYPE"], "fp8")

    def test_detect_rtx_4090_with_old_cuda124_falls_back_to_sm89(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 4090, 8.9, 24564, 550.90.07", "12.4")
        res = subprocess.run(
            ["bash", str(SCRIPTS / "detect-nvidia-gpu.sh"), "--json"],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        data = json.loads(res.stdout)
        self.assertEqual(data["CAPACITY_TIER"], "nvidia-24g")
        self.assertEqual(data["CMAKE_CUDA_ARCHITECTURES"], "89")
        self.assertEqual(data["TORCH_CUDA_ARCH_LIST"], "8.9+PTX")
        self.assertEqual(data["CUDA_COMPAT_OK"], 1)
        self.assertTrue(data["WARNINGS"])

    def test_detect_rtx_5090_rejects_old_cuda_and_driver(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 5090, 12.0, 32607, 550.90.07", "12.4")
        res = subprocess.run(
            ["bash", str(SCRIPTS / "detect-nvidia-gpu.sh"), "--json"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 2)
        data = json.loads(res.stdout)
        self.assertEqual(data["CUDA_COMPAT_OK"], 0)
        self.assertEqual(len(data["ERRORS"]), 2)

    def test_build_llamacpp_cuda_dry_run_and_version_guard(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 5090, 12.0, 32607, 575.51.03", "12.8")
        res = subprocess.run(
            ["bash", str(SCRIPTS / "build-llamacpp-cuda.sh"), "--dry-run", "--bundle-cuda-libs"],
            env={**env, "MAVI_INFERENCE_ROOT": str(self.tmp / "inf")},
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("-DGGML_CUDA=ON", res.stdout)
        self.assertIn("-DGGML_CUDA_FA_ALL_QUANTS=ON", res.stdout)
        self.assertIn("-DCMAKE_CUDA_ARCHITECTURES=89;120", res.stdout)

        # Guard: explicitly requesting SM 120 on CUDA 12.4 must fail fast
        old_env = self._mock_tools("0, NVIDIA GeForce RTX 4090, 8.9, 24564, 550.90.07", "12.4")
        fail = subprocess.run(
            ["bash", str(SCRIPTS / "build-llamacpp-cuda.sh"), "--dry-run"],
            env={**old_env, "MAVI_CUDA_ARCHS": "89;120"},
            capture_output=True,
            text=True,
        )
        self.assertEqual(fail.returncode, 2)
        self.assertIn("requires CUDA Toolkit >= 12.8", fail.stderr)

    def test_build_vllm_gguf_plugin_dry_run(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 5090, 12.0, 32607, 575.51.03", "13.0")
        inf = self.tmp / "inf"
        cu13 = inf / "venv-vllm/lib/python3.12/site-packages/nvidia/cu13"
        cu13.mkdir(parents=True)
        res = subprocess.run(
            ["bash", str(SCRIPTS / "build-vllm-gguf-plugin.sh"), "--dry-run"],
            env={**env, "MAVI_INFERENCE_ROOT": str(inf)},
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn(f"CUDA_HOME:             {cu13}", res.stdout)
        self.assertIn("TORCH_CUDA_ARCH_LIST:  8.9;12.0+PTX", res.stdout)

    def test_install_nvidia_rtx_dry_run_codeploy_and_vllm(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 4080 SUPER, 8.9, 32760, 595.99.02", "12.8")
        res = subprocess.run(
            ["bash", str(SCRIPTS / "install-nvidia-rtx.sh"), "--dry-run"],
            env={
                **env,
                "MAVI_USER": "mavi",
                "MAVI_APP_DIR": "/opt/mavi-llm/platform",
                "MAVI_INFERENCE_ROOT": "/opt/mavi-llm/inference",
                "MAVI_MODEL_DIR": "/opt/mavi-llm/models/liuxing",
                "MAVI_ENGINE_BACKEND": "llamacpp",
                "MAVI_GATEWAY_PORT": "18080",
                "MAVI_UPSTREAM_PORT": "18000",
                "MAVI_LLAMA_CACHE_TYPE_K": "q8_0",
            },
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("Capacity tier:     nvidia-32g", res.stdout)
        self.assertIn("Desktop autostart: 0", res.stdout)
        self.assertIn("Environment=MAVI_ENGINE_BACKEND=llamacpp", res.stdout)
        self.assertIn("Environment=MAVI_LLAMA_ACCEL=cuda", res.stdout)
        self.assertIn("Environment=MAVI_LLAMA_CACHE_TYPE_K=q8_0", res.stdout)
        self.assertNotIn("CAP_NET_BIND_SERVICE", res.stdout)

        # Dedicated RTX 5090 vLLM deployment on port 80
        env50 = self._mock_tools("0, NVIDIA GeForce RTX 5090, 12.0, 32607, 575.51.03", "13.0")
        res50 = subprocess.run(
            ["bash", str(SCRIPTS / "install-nvidia-rtx.sh"), "--dry-run"],
            env={
                **env50,
                "MAVI_ENGINE_BACKEND": "vllm",
                "MAVI_VLLM_KV_CACHE_DTYPE": "fp8",
                "MAVI_VLLM_ATTENTION_BACKEND": "FLASHINFER",
            },
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("Blackwell (SM 12.0)", res50.stdout)
        self.assertIn("Capacity tier:     nvidia-32g", res50.stdout)
        self.assertIn("Desktop autostart: 1", res50.stdout)
        self.assertIn("AmbientCapabilities=CAP_NET_BIND_SERVICE", res50.stdout)
        self.assertIn("Environment=MAVI_VLLM_KV_CACHE_DTYPE=fp8", res50.stdout)
        self.assertIn("Environment=MAVI_VLLM_ATTENTION_BACKEND=FLASHINFER", res50.stdout)

    def test_install_nvidia_rtx_presets(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 5090, 12.0, 32607, 575.51.03", "12.8")
        res = subprocess.run(
            ["bash", str(SCRIPTS / "install-nvidia-rtx.sh"), "--preset", "codeploy", "--dry-run"],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("Backend:           llamacpp", res.stdout)
        self.assertIn("Ports:             admin=20204, gateway=18080, upstream=18000", res.stdout)
        self.assertIn("Engine unit:       mavi-vllm-engine.service", res.stdout)
        self.assertIn("Desktop autostart: 0", res.stdout)

    def test_build_llamacpp_cuda_docker_image_dry_run(self):
        env = self._mock_tools("0, NVIDIA GeForce RTX 4080 SUPER, 8.9, 32760, 595.99.02", "12.8")
        res = subprocess.run(
            [
                "bash",
                str(SCRIPTS / "build-llamacpp-cuda.sh"),
                "--docker-image",
                "nvidia/cuda:12.8.1-devel-ubuntu24.04",
                "--dry-run",
            ],
            env={**env, "MAVI_INFERENCE_ROOT": str(self.tmp / "inf")},
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("Docker CUDA image: nvidia/cuda:12.8.1-devel-ubuntu24.04", res.stdout)
        self.assertIn("Bundle CUDA libs:  1", res.stdout)
        self.assertIn("CUDA Archs:        89;120", res.stdout)

    def test_prepare_model_assets_normalize_and_validate(self):
        src = self.tmp / "desktop_qwen"
        (src / "hf-config").mkdir(parents=True)
        (src / "Qwen3.8-27B-UD-Q4_K_M.gguf").write_bytes(b"GGUF\x03\x00\x00\x00main")
        (src / "mmproj-BF16.gguf").write_bytes(b"GGUF\x03\x00\x00\x00mmproj")
        (src / "mtp-Qwen3.8-27B-Q4_0.gguf").write_bytes(b"GGUF\x03\x00\x00\x00mtp")
        for jf in (
            "config.json",
            "generation_config.json",
            "preprocessor_config.json",
            "tokenizer.json",
            "tokenizer_config.json",
            "video_preprocessor_config.json",
            "vocab.json",
        ):
            (src / "hf-config" / jf).write_text("{}", encoding="utf-8")
        (src / "hf-config/chat_template.jinja").write_text("{{ messages }}", encoding="utf-8")
        (src / "hf-config/merges.txt").write_text("#version: 0.2\n", encoding="utf-8")

        dst = self.tmp / "opt_models/liuxing"
        res = subprocess.run(
            ["bash", str(SCRIPTS / "prepare-model-assets.sh"), "--src", str(src), "--dest", str(dst), "--move"],
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("Model assets validated successfully.", res.stdout)
        self.assertTrue((dst / "liuxing-UD-Q4_K_M.gguf").is_file())
        self.assertTrue((dst / "mmproj-liuxing-BF16.gguf").is_file())
        self.assertTrue((dst / "mtp-liuxing-Q4_0.gguf").is_file())
        self.assertFalse((src / "Qwen3.8-27B-UD-Q4_K_M.gguf").exists())

        # Corrupt GGUF magic must fail validation
        bad = self.tmp / "bad_src"
        bad.mkdir()
        (bad / "liuxing-UD-Q4_K_M.gguf").write_bytes(b"NOT_GGUF")
        fail = subprocess.run(
            ["bash", str(SCRIPTS / "prepare-model-assets.sh"), "--src", str(bad), "--dest", str(self.tmp / "bad_dst"), "--skip-hf-config"],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(fail.returncode, 0)
        self.assertIn("invalid GGUF magic", fail.stderr)

    def test_patch_vllm_gguf_compat_idempotent(self):
        plugin = self.tmp / "plugin"
        pkg = plugin / "vllm_gguf_plugin"
        (pkg / "weights_adapter").mkdir(parents=True)
        qwen = pkg / "weights_adapter/qwen3_5.py"
        qwen.write_text("from transformers import Qwen3_5Config, Qwen3_5MoeConfig\n", encoding="utf-8")
        plug = pkg / "plugin.py"
        plug.write_text(
            "def f():\n"
            "    if True:\n"
            "        if configured_model is None and is_gguf_target:\n"
            "            config = original_create_speculative_config(\n"
            "                target_model_config=target_model_config,\n"
            "                *args,\n"
            "                **kwargs,\n"
            "            )\n",
            encoding="utf-8",
        )
        env = {**os.environ, "MAVI_VLLM_GGUF_PLUGIN_DIR": str(plugin)}
        first = subprocess.run(["python3", str(SCRIPTS / "patch-vllm-gguf-compat.py")], env=env, check=True, capture_output=True, text=True)
        self.assertIn("Installed qwen3_5 transformers 5.x import fallback", first.stdout)
        self.assertIn("Installed vLLM 0.33.0 GGUF MTP speculative config patch", first.stdout)
        self.assertIn("except ImportError:", qwen.read_text(encoding="utf-8"))
        self.assertIn("saved_weights", plug.read_text(encoding="utf-8"))
        # Running a second time must be idempotent
        second = subprocess.run(["python3", str(SCRIPTS / "patch-vllm-gguf-compat.py")], env=env, check=True, capture_output=True, text=True)
        self.assertIn("already installed", second.stdout)

    def test_quick_deploy_rtx_dry_run_codeploy_and_standalone(self):
        src = self.tmp / "model_src"
        src.mkdir()
        (src / "Qwen3.8-27B-UD-Q4_K_M.gguf").write_bytes(b"GGUF\x03\x00\x00\x00")
        env40 = self._mock_tools("0, NVIDIA GeForce RTX 4080 SUPER, 8.9, 32760, 595.99.02", "12.8")
        res = subprocess.run(
            [
                "bash",
                str(SCRIPTS / "quick-deploy-rtx.sh"),
                "--preset",
                "codeploy",
                "--model-src",
                str(src),
                "--move-models",
                "--docker-cuda-image",
                "nvidia/cuda:12.8.1-devel-ubuntu24.04",
                "--dry-run",
            ],
            env={**env40, "MAVI_USER": "mavi"},
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("Preset:         codeploy", res.stdout)
        self.assertIn("Backend:        llamacpp", res.stdout)
        self.assertIn("Capacity tier:     nvidia-32g", res.stdout)
        self.assertIn("Docker CUDA image: nvidia/cuda:12.8.1-devel-ubuntu24.04", res.stdout)
        self.assertIn("[dry-run] move:", res.stdout)

        # Standalone RTX 5080 16G auto-enables FP8 KV cache for vLLM
        env50 = self._mock_tools("0, NVIDIA GeForce RTX 5080, 12.0, 16303, 575.51.03", "13.0")
        res50 = subprocess.run(
            ["bash", str(SCRIPTS / "quick-deploy-rtx.sh"), "--preset", "standalone", "--dry-run"],
            env=env50,
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("Auto-enabled vLLM KV cache dtype (fp8) for nvidia-16g", res50.stdout)
        self.assertIn("Environment=MAVI_VLLM_KV_CACHE_DTYPE=fp8", res50.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
