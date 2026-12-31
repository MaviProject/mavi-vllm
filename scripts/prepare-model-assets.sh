#!/usr/bin/env bash
set -euo pipefail

# Prepare and validate GGUF model assets and hf-config/ files for mavi-vllm
# on NVIDIA RTX 40 / RTX 50 hosts.
#
# - Normalizes raw Qwen3.8-27B GGUF filenames to liuxing-* names (copy or move).
# - Downloads missing hf-config/ files with automatic hf-mirror.com fallback.
# - Validates GGUF headers and JSON config integrity.

MODE="copy"
SRC_DIR=""
DEST_DIR="${MAVI_MODEL_DIR:-/opt/mavi-llm/models/liuxing}"
HF_REPO="${MAVI_HF_CONFIG_REPO:-Qwen/Qwen3.8-27B}"
HF_MIRROR="${MAVI_HF_ENDPOINT:-https://hf-mirror.com}"
SKIP_HF_CONFIG=0
DRY_RUN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --src) SRC_DIR="$2"; shift ;;
    --dest) DEST_DIR="$2"; shift ;;
    --move) MODE="move" ;;
    --copy) MODE="copy" ;;
    --hf-repo) HF_REPO="$2"; shift ;;
    --hf-mirror) HF_MIRROR="$2"; shift ;;
    --skip-hf-config) SKIP_HF_CONFIG=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: prepare-model-assets.sh --src <source-dir> [--dest <model-dir>] [--copy|--move] [--skip-hf-config] [--dry-run]

Examples:
  # Copy from external ZHITAI disk to NVMe model directory and fetch hf-config/
  bash scripts/prepare-model-assets.sh --src /Volumes/ZHITAI/qwen3-8-27b --dest /opt/mavi-llm/models/liuxing

  # Move from desktop folder on target Ubuntu host (frees desktop space immediately)
  bash scripts/prepare-model-assets.sh --src "$HOME/桌面/qwen3-8-27b" --dest /opt/mavi-llm/models/liuxing --move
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

HF_FILES=(
  chat_template.jinja
  config.json
  generation_config.json
  merges.txt
  preprocessor_config.json
  tokenizer.json
  tokenizer_config.json
  video_preprocessor_config.json
  vocab.json
)

find_candidate() {
  local dir="$1"
  shift
  for name in "$@"; do
    if [ -f "$dir/$name" ]; then
      echo "$dir/$name"
      return 0
    fi
  done
  return 1
}

transfer_file() {
  local src="$1"
  local dst="$2"
  if [ "$src" = "$dst" ]; then
    echo "  [ok] already in place: $dst"
    return
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  [dry-run] $MODE: $src -> $dst"
    return
  fi
  if [ "$MODE" = "move" ]; then
    mv -f "$src" "$dst"
    echo "  [moved] $src -> $dst"
  else
    if command -v rsync >/dev/null 2>&1; then
      rsync -ah --progress "$src" "$dst"
    else
      cp -f "$src" "$dst"
    fi
    echo "  [copied] $src -> $dst"
  fi
}

echo "=== Model Asset Preparation ==="
echo "Source dir:  ${SRC_DIR:-<in-place validation>}"
echo "Target dir:  $DEST_DIR"
echo "Mode:        $MODE"
echo "HF mirror:   $HF_MIRROR ($HF_REPO)"

if [ "$DRY_RUN" -eq 0 ]; then
  mkdir -p "$DEST_DIR/hf-config"
fi

if [ -n "$SRC_DIR" ]; then
  if [ ! -d "$SRC_DIR" ]; then
    echo "ERROR: Source directory not found: $SRC_DIR" >&2
    exit 1
  fi

  main_src="$(find_candidate "$SRC_DIR" \
    "liuxing-UD-Q4_K_M.gguf" \
    "Qwen3.8-27B-UD-Q4_K_M.gguf" \
    || find "$SRC_DIR" -maxdepth 1 -type f -name '*.gguf' ! -name '*mmproj*' ! -name '*mtp*' | head -n 1 || true)"
  if [ -z "$main_src" ]; then
    echo "ERROR: Main GGUF weight file not found in $SRC_DIR" >&2
    exit 1
  fi
  transfer_file "$main_src" "$DEST_DIR/liuxing-UD-Q4_K_M.gguf"

  mmproj_src="$(find_candidate "$SRC_DIR" \
    "mmproj-liuxing-BF16.gguf" \
    "mmproj-BF16.gguf" \
    || find "$SRC_DIR" -maxdepth 1 -type f -name '*mmproj*.gguf' | head -n 1 || true)"
  if [ -n "$mmproj_src" ]; then
    transfer_file "$mmproj_src" "$DEST_DIR/mmproj-liuxing-BF16.gguf"
  else
    echo "  [warn] mmproj GGUF not found in $SRC_DIR (vision input will be unavailable)"
  fi

  mtp_src="$(find_candidate "$SRC_DIR" \
    "mtp-liuxing-Q4_0.gguf" \
    "mtp-Qwen3.8-27B-Q4_0.gguf" \
    || find "$SRC_DIR" -maxdepth 1 -type f -name '*mtp*.gguf' | head -n 1 || true)"
  if [ -n "$mtp_src" ]; then
    transfer_file "$mtp_src" "$DEST_DIR/mtp-liuxing-Q4_0.gguf"
  else
    echo "  [warn] MTP draft GGUF not found in $SRC_DIR (MTP speculative decoding optional)"
  fi

  if [ -d "$SRC_DIR/hf-config" ]; then
    for f in "${HF_FILES[@]}"; do
      if [ -f "$SRC_DIR/hf-config/$f" ]; then
        transfer_file "$SRC_DIR/hf-config/$f" "$DEST_DIR/hf-config/$f"
      fi
    done
  fi
fi

if [ "$SKIP_HF_CONFIG" -eq 0 ]; then
  for f in "${HF_FILES[@]}"; do
    target="$DEST_DIR/hf-config/$f"
    if [ -s "$target" ]; then
      echo "  [ok] hf-config/$f present"
      continue
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
      echo "  [dry-run] download: $HF_MIRROR/$HF_REPO/resolve/main/$f -> $target"
      continue
    fi
    downloaded=0
    for base in "$HF_MIRROR" "https://huggingface.co"; do
      url="$base/$HF_REPO/resolve/main/$f"
      tmp="${target}.tmp"
      if curl -fsSL --retry 3 --connect-timeout 15 -A "Mozilla/5.0" "$url" -o "$tmp" && [ -s "$tmp" ]; then
        mv -f "$tmp" "$target"
        echo "  [downloaded] hf-config/$f (from $base)"
        downloaded=1
        break
      fi
      rm -f "$tmp"
    done
    if [ "$downloaded" -eq 0 ]; then
      echo "ERROR: Failed to download hf-config/$f from $HF_MIRROR and huggingface.co" >&2
      exit 1
    fi
  done
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo "Dry-run complete."
  exit 0
fi

# Validate GGUF magic bytes ("GGUF") and JSON syntax of hf-config files
python3 - "$DEST_DIR" "$SKIP_HF_CONFIG" <<'PY'
import json
import pathlib
import sys

dest = pathlib.Path(sys.argv[1])
skip_hf = sys.argv[2] == "1"

main_gguf = dest / "liuxing-UD-Q4_K_M.gguf"
if not main_gguf.is_file():
    sys.stderr.write(f"ERROR: missing main GGUF: {main_gguf}\n")
    sys.exit(1)

for name in ("liuxing-UD-Q4_K_M.gguf", "mmproj-liuxing-BF16.gguf", "mtp-liuxing-Q4_0.gguf"):
    p = dest / name
    if p.is_file():
        magic = p.read_bytes()[:4]
        if magic != b"GGUF":
            sys.stderr.write(f"ERROR: invalid GGUF magic in {p}: {magic!r}\n")
            sys.exit(1)

if not skip_hf:
    hf_dir = dest / "hf-config"
    for name in ("config.json", "generation_config.json", "preprocessor_config.json",
                 "tokenizer.json", "tokenizer_config.json", "video_preprocessor_config.json", "vocab.json"):
        p = hf_dir / name
        if not p.is_file() or p.stat().st_size == 0:
            sys.stderr.write(f"ERROR: missing hf-config file: {p}\n")
            sys.exit(1)
        try:
            json.loads(p.read_text(encoding="utf-8"))
        except Exception as exc:
            sys.stderr.write(f"ERROR: invalid JSON in {p}: {exc}\n")
            sys.exit(1)
    for name in ("chat_template.jinja", "merges.txt"):
        p = hf_dir / name
        if not p.is_file() or p.stat().st_size == 0:
            sys.stderr.write(f"ERROR: missing hf-config file: {p}\n")
            sys.exit(1)

print("Model assets validated successfully.")
PY
