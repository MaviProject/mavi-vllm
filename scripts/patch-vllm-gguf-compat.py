"""Apply idempotent vLLM 0.33.0 / transformers 5.x compatibility patches to vllm-gguf-plugin."""
from pathlib import Path
import os
import shutil
import sys


def patch_qwen3_5(package: Path) -> None:
    target = package / "weights_adapter/qwen3_5.py"
    if not target.is_file():
        print(f"Skip qwen3_5 patch (not present: {target})")
        return
    text = target.read_text(encoding="utf-8")
    marker = "from transformers.models.qwen3_5.configuration_qwen3_5 import"
    if marker in text:
        print("vllm-gguf-plugin qwen3_5 transformers 5.x fallback already installed")
        return
    old = "from transformers import Qwen3_5Config, Qwen3_5MoeConfig"
    new = (
        "try:\n"
        "    from transformers import Qwen3_5Config, Qwen3_5MoeConfig\n"
        "except ImportError:\n"
        "    from transformers.models.qwen3_5.configuration_qwen3_5 import Qwen3_5Config\n"
        "    from transformers.models.qwen3_5_moe.configuration_qwen3_5_moe import Qwen3_5MoeConfig"
    )
    if old not in text:
        print(f"Skip qwen3_5 patch (pattern not found in {target})")
        return
    shutil.copy2(target, target.with_suffix(".py.pre-compat"))
    target.write_text(text.replace(old, new, 1), encoding="utf-8")
    print("Installed qwen3_5 transformers 5.x import fallback")


def patch_speculative_mtp(package: Path) -> None:
    target = package / "plugin.py"
    if not target.is_file():
        print(f"Skip plugin.py patch (not present: {target})")
        return
    text = target.read_text(encoding="utf-8")
    marker = "# mavi-compat: preserve target GGUF model_weights during MTP hf-config resolution"
    if marker in text:
        print("vllm-gguf-plugin speculative MTP patch already installed")
        return
    old = """        if configured_model is None and is_gguf_target:
            config = original_create_speculative_config(
                target_model_config=target_model_config,
                *args,
                **kwargs,
            )"""
    new = f"""        if configured_model is None and is_gguf_target:
            {marker}
            saved_weights = getattr(target_model_config, "model_weights", None)
            if saved_weights is not None:
                target_model_config.model_weights = None
            try:
                config = original_create_speculative_config(
                    target_model_config=target_model_config,
                    *args,
                    **kwargs,
                )
            finally:
                if saved_weights is not None:
                    target_model_config.model_weights = saved_weights
            if (
                saved_weights is not None
                and config is not None
                and getattr(config, "draft_model_config", None) is not None
                and getattr(config.draft_model_config, "model_weights", None) is None
            ):
                config.draft_model_config.model_weights = saved_weights"""
    if old not in text:
        print(f"Skip plugin.py MTP patch (pattern not found in {target})")
        return
    shutil.copy2(target, target.with_suffix(".py.pre-compat"))
    target.write_text(text.replace(old, new, 1), encoding="utf-8")
    print("Installed vLLM 0.33.0 GGUF MTP speculative config patch")


def main() -> int:
    inference_root = Path(os.environ.get("MAVI_INFERENCE_ROOT", "/home/mavi/inference"))
    plugin_dir = Path(
        os.environ.get(
            "MAVI_VLLM_GGUF_PLUGIN_DIR",
            str(inference_root / "src/vllm-gguf-plugin-e454affe0ca23c9dc8754ec3033270cb30622ed5"),
        )
    )
    package = plugin_dir / "vllm_gguf_plugin"
    if not package.is_dir():
        sys.stderr.write(f"ERROR: vllm_gguf_plugin package not found at {package}\n")
        return 1
    patch_qwen3_5(package)
    patch_speculative_mtp(package)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
