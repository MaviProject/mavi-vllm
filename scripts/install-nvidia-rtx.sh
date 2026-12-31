#!/usr/bin/env bash
set -euo pipefail

# Unified installer for NVIDIA RTX 40 Series (Ada Lovelace, SM 8.9) and
# RTX 50 Series (Blackwell, SM 12.0) hosts.
# Supports both vLLM and llama.cpp (CUDA) backends and conflict-free co-deployment.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=0
PRESET="${MAVI_DEPLOY_PRESET:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --preset) PRESET="$2"; shift ;;
    -h|--help)
      cat <<'EOF'
Usage: install-nvidia-rtx.sh [--preset standalone|codeploy] [--dry-run]

Presets:
  standalone   Dedicated GPU appliance: vLLM backend, ports 20204/80/8000, desktop autostart on
  codeploy     Co-deployment alongside existing services (e.g. mavi-vision on 80/8000):
               llama.cpp CUDA backend, ports 20204/18080/18000, unit mavi-vllm-engine.service,
               desktop autostart off (does not alter GDM/Firefox)

Environment variables:
  MAVI_USER                    System user running services (default: mavi)
  MAVI_APP_DIR                 Platform repo directory (default: ~$MAVI_USER/mavi-vllm-platform)
  MAVI_INFERENCE_ROOT          Inference root (default: ~$MAVI_USER/inference)
  MAVI_MODEL_DIR               Model directory (default: $MAVI_INFERENCE_ROOT/models/liuxing)
  MAVI_ENGINE_BACKEND          vllm (default) or llamacpp
  MAVI_ENGINE_UNIT             Engine systemd unit (default: qwen3.8-vllm.service for vllm,
                               mavi-vllm-engine.service for llamacpp)
  MAVI_CAPACITY_TIER           Override capacity tier (nvidia-16g|nvidia-24g|nvidia-32g|nvidia-48g);
                               auto-detected from GPU VRAM when unset
  MAVI_ADMIN_PORT              Management UI port (default: 20204)
  MAVI_GATEWAY_PORT            OpenAI API gateway port (default: 80; use e.g. 18080 for co-deployment)
  MAVI_UPSTREAM_PORT           Local inference port (default: 8000; use e.g. 18000 for co-deployment)
  MAVI_GPU_MEMORY_UTILIZATION  vLLM GPU memory budget (default: 0.90)
  MAVI_CUDA_VISIBLE_DEVICES    Optional GPU index/UUID pinning
  MAVI_VLLM_KV_CACHE_DTYPE     Optional vLLM KV cache dtype (e.g. fp8 on RTX 40/50)
  MAVI_VLLM_ATTENTION_BACKEND  Optional vLLM attention backend (e.g. FLASHINFER)
  MAVI_LLAMA_CACHE_TYPE_K      Optional llama.cpp K cache quant (e.g. q8_0)
  MAVI_LLAMA_CACHE_TYPE_V      Optional llama.cpp V cache quant (e.g. q8_0)
  MAVI_MAX_IMAGES_PER_PROMPT   Max images per prompt for vLLM (default: 1)
  MAVI_CONFIGURE_DESKTOP       1 to install desktop autostart; default 1 when gateway_port==80 else 0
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

if [ "$DRY_RUN" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
  echo "Please run as root (e.g. sudo bash scripts/install-nvidia-rtx.sh)" >&2
  exit 1
fi

if [ "$PRESET" = "codeploy" ]; then
  : "${MAVI_ENGINE_BACKEND:=llamacpp}"
  : "${MAVI_ENGINE_UNIT:=mavi-vllm-engine.service}"
  : "${MAVI_GATEWAY_PORT:=18080}"
  : "${MAVI_UPSTREAM_PORT:=18000}"
  : "${MAVI_CONFIGURE_DESKTOP:=0}"
elif [ "$PRESET" = "standalone" ]; then
  : "${MAVI_ENGINE_BACKEND:=vllm}"
  : "${MAVI_ENGINE_UNIT:=qwen3.8-vllm.service}"
  : "${MAVI_GATEWAY_PORT:=80}"
  : "${MAVI_UPSTREAM_PORT:=8000}"
  : "${MAVI_CONFIGURE_DESKTOP:=1}"
elif [ -n "$PRESET" ]; then
  echo "ERROR: Unknown --preset '$PRESET' (expected 'standalone' or 'codeploy')" >&2
  exit 2
fi

user="${MAVI_USER:-mavi}"
home_dir="$(eval echo "~$user" 2>/dev/null || echo "/home/$user")"
app="${MAVI_APP_DIR:-$home_dir/mavi-vllm-platform}"
inference="${MAVI_INFERENCE_ROOT:-$home_dir/inference}"
model_dir="${MAVI_MODEL_DIR:-$inference/models/liuxing}"
backend="${MAVI_ENGINE_BACKEND:-vllm}"
if [ "$backend" != "vllm" ] && [ "$backend" != "llamacpp" ]; then
  echo "ERROR: MAVI_ENGINE_BACKEND must be 'vllm' or 'llamacpp' (got '$backend')" >&2
  exit 2
fi

default_unit="qwen3.8-vllm.service"
[ "$backend" = "llamacpp" ] && default_unit="mavi-vllm-engine.service"
engine="${MAVI_ENGINE_UNIT:-$default_unit}"
binary=/usr/local/bin/mavi-vllm-backend

admin_port="${MAVI_ADMIN_PORT:-20204}"
gateway_port="${MAVI_GATEWAY_PORT:-80}"
upstream_port="${MAVI_UPSTREAM_PORT:-8000}"
gpu_util="${MAVI_GPU_MEMORY_UTILIZATION:-0.90}"
max_images="${MAVI_MAX_IMAGES_PER_PROMPT:-1}"

if [ -n "${MAVI_CONFIGURE_DESKTOP:-}" ]; then
  configure_desktop="$MAVI_CONFIGURE_DESKTOP"
elif [ "$gateway_port" = "80" ]; then
  configure_desktop=1
else
  configure_desktop=0
fi

# Auto-detect NVIDIA RTX 40 / RTX 50 GPU architecture and VRAM capacity tier
GPU_NAME="Unknown NVIDIA GPU"
GPU_ARCH_LABEL="NVIDIA CUDA"
CAPACITY_TIER="${MAVI_CAPACITY_TIER:-}"
DETECT_ENV=""
if DETECT_ENV="$(MAVI_INFERENCE_ROOT="$inference" "$SCRIPT_DIR/detect-nvidia-gpu.sh" --env)"; then
  eval "$DETECT_ENV"
  [ -n "${MAVI_CAPACITY_TIER:-}" ] && CAPACITY_TIER="$MAVI_CAPACITY_TIER"
else
  detect_rc=$?
  if [ "$detect_rc" -eq 2 ]; then
    echo "ERROR: GPU driver/CUDA compatibility check failed. Run scripts/detect-nvidia-gpu.sh for details." >&2
    exit 2
  fi
  [ -z "$CAPACITY_TIER" ] && CAPACITY_TIER="nvidia-24g"
fi

gateway_caps=""
if [ "$gateway_port" -lt 1024 ]; then
  gateway_caps=$'AmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE'
fi

extra_common_env=""
if [ -n "${MAVI_CUDA_VISIBLE_DEVICES:-}" ]; then
  extra_common_env+="Environment=MAVI_CUDA_VISIBLE_DEVICES=${MAVI_CUDA_VISIBLE_DEVICES}"$'\n'
fi

extra_engine_env=""
if [ "$backend" = "llamacpp" ]; then
  extra_engine_env+="Environment=MAVI_LLAMA_ACCEL=cuda"$'\n'
  if [ -n "${MAVI_LLAMA_SERVER:-}" ]; then
    extra_engine_env+="Environment=MAVI_LLAMA_SERVER=${MAVI_LLAMA_SERVER}"$'\n'
  fi
  if [ -n "${MAVI_LLAMA_DEVICE:-}" ]; then
    extra_engine_env+="Environment=MAVI_LLAMA_DEVICE=${MAVI_LLAMA_DEVICE}"$'\n'
  fi
  if [ -n "${MAVI_LLAMA_CACHE_TYPE_K:-}" ]; then
    extra_engine_env+="Environment=MAVI_LLAMA_CACHE_TYPE_K=${MAVI_LLAMA_CACHE_TYPE_K}"$'\n'
  fi
  if [ -n "${MAVI_LLAMA_CACHE_TYPE_V:-}" ]; then
    extra_engine_env+="Environment=MAVI_LLAMA_CACHE_TYPE_V=${MAVI_LLAMA_CACHE_TYPE_V}"$'\n'
  fi
else
  extra_engine_env+="Environment=PYTHONUNBUFFERED=1"$'\n'
  extra_engine_env+="Environment=MAVI_RUNTIME_HOME=${home_dir}"$'\n'
  extra_engine_env+="Environment=MAVI_GPU_MEMORY_UTILIZATION=${gpu_util}"$'\n'
  extra_engine_env+="Environment=MAVI_MAX_IMAGES_PER_PROMPT=${max_images}"$'\n'
  if [ -n "${MAVI_CUDA_HOME:-}" ]; then
    extra_engine_env+="Environment=MAVI_CUDA_HOME=${MAVI_CUDA_HOME}"$'\n'
  fi
  if [ -n "${MAVI_VLLM_KV_CACHE_DTYPE:-}" ]; then
    extra_engine_env+="Environment=MAVI_VLLM_KV_CACHE_DTYPE=${MAVI_VLLM_KV_CACHE_DTYPE}"$'\n'
  fi
  if [ -n "${MAVI_VLLM_ATTENTION_BACKEND:-}" ]; then
    extra_engine_env+="Environment=MAVI_VLLM_ATTENTION_BACKEND=${MAVI_VLLM_ATTENTION_BACKEND}"$'\n'
  fi
  if [ -n "${MAVI_VLLM_ENFORCE_EAGER:-}" ]; then
    extra_engine_env+="Environment=MAVI_VLLM_ENFORCE_EAGER=${MAVI_VLLM_ENFORCE_EAGER}"$'\n'
  fi
fi

platform_unit="[Unit]
Description=mavi_vllm management platform (${GPU_ARCH_LABEL})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${user}
Group=${user}
WorkingDirectory=${app}
Environment=MAVI_PLATFORM_ROOT=${app}
Environment=MAVI_ENGINE_BACKEND=${backend}
Environment=MAVI_ENGINE_UNIT=${engine}
Environment=MAVI_CAPACITY_TIER=${CAPACITY_TIER}
Environment=MAVI_ADMIN_PORT=${admin_port}
Environment=MAVI_GATEWAY_PORT=${gateway_port}
Environment=MAVI_UPSTREAM_PORT=${upstream_port}
${extra_common_env}ExecStart=${binary} admin
Restart=always
RestartSec=3
UMask=0077
NoNewPrivileges=false
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target"

gateway_unit="[Unit]
Description=mavi OpenAI authenticated API gateway (${GPU_ARCH_LABEL})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${user}
Group=${user}
WorkingDirectory=${app}
Environment=MAVI_PLATFORM_ROOT=${app}
Environment=MAVI_ENGINE_BACKEND=${backend}
Environment=MAVI_ENGINE_UNIT=${engine}
Environment=MAVI_CAPACITY_TIER=${CAPACITY_TIER}
Environment=MAVI_GATEWAY_PORT=${gateway_port}
Environment=MAVI_UPSTREAM_PORT=${upstream_port}
ExecStart=${binary} gateway
Restart=always
RestartSec=3
UMask=0077
NoNewPrivileges=true
${gateway_caps}
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target"

engine_unit_body="[Unit]
Description=liuxing vision MTP inference engine (${backend} · ${GPU_ARCH_LABEL})
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=600
StartLimitBurst=3

[Service]
Type=simple
User=${user}
Group=${user}
WorkingDirectory=${app}
Environment=MAVI_PLATFORM_ROOT=${app}
Environment=MAVI_ENGINE_BACKEND=${backend}
Environment=MAVI_ENGINE_UNIT=${engine}
Environment=MAVI_CAPACITY_TIER=${CAPACITY_TIER}
Environment=MAVI_INFERENCE_ROOT=${inference}
Environment=MAVI_MODEL_DIR=${model_dir}
Environment=MAVI_UPSTREAM_PORT=${upstream_port}
Environment=CUDA_DEVICE_ORDER=PCI_BUS_ID
${extra_common_env}${extra_engine_env}ExecStart=${binary} engine
Restart=on-failure
RestartSec=15
TimeoutStopSec=30
KillMode=control-group
UMask=0077
NoNewPrivileges=true
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target"

echo "=== mavi-vllm NVIDIA RTX 40/50 Install Plan ==="
echo "GPU:               ${GPU_NAME} (${GPU_ARCH_LABEL})"
echo "Capacity tier:     ${CAPACITY_TIER}"
echo "Backend:           ${backend}"
echo "User / App dir:    ${user} / ${app}"
echo "Inference root:    ${inference}"
echo "Model dir:         ${model_dir}"
echo "Ports:             admin=${admin_port}, gateway=${gateway_port}, upstream=${upstream_port}"
echo "Engine unit:       ${engine}"
echo "Desktop autostart: ${configure_desktop}"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "--- mavi-vllm-platform.service ---"
  printf '%s\n' "$platform_unit"
  echo "--- mavi-vllm-gateway.service ---"
  printf '%s\n' "$gateway_unit"
  echo "--- ${engine} ---"
  printf '%s\n' "$engine_unit_body"
  exit 0
fi

# Preflight: ensure target ports are not owned by an unrelated service (e.g. mavi-vision on 80/8000)
if command -v ss >/dev/null 2>&1; then
  for check_port in "$admin_port" "$gateway_port" "$upstream_port"; do
    listener="$(ss -lntp "sport = :$check_port" 2>/dev/null | tail -n +2 || true)"
    if [ -n "$listener" ] && ! echo "$listener" | grep -Eq 'mavi-vllm-backe|mavi-backend|llama-server|vllm'; then
      echo "ERROR: Port $check_port is already occupied by another process:" >&2
      echo "$listener" >&2
      echo "Hint: Use '--preset codeploy' (ports 20204/18080/18000) or override MAVI_ADMIN_PORT/MAVI_GATEWAY_PORT/MAVI_UPSTREAM_PORT." >&2
      exit 1
    fi
  done
fi

/usr/sbin/runuser -u "$user" -- cmake -S "$app" -B "$app/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF
/usr/sbin/runuser -u "$user" -- cmake --build "$app/build" --parallel "${MAVI_BACKEND_BUILD_JOBS:-$(nproc)}"

engine_enabled=1
engine_running=1
if [ -f "$app/data/platform.sqlite3" ]; then
  systemctl is-enabled --quiet "$engine" || engine_enabled=0
  systemctl is-active --quiet "$engine" || engine_running=0
fi

if [ "$backend" = "vllm" ] && [ -x "$inference/venv-vllm/bin/python" ]; then
  /usr/sbin/runuser -u "$user" -- env MAVI_INFERENCE_ROOT="$inference" \
    "$inference/venv-vllm/bin/python" "$app/scripts/patch-loader-memory.py"
fi

if [ "$configure_desktop" = "1" ]; then
  install -d -o "$user" -g "$user" "$home_dir/.config/autostart"
  cat > "$home_dir/.config/autostart/mavi-vllm-platform.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=mavi_vllm管理平台
Comment=Open the local inference management platform
Exec=${app}/scripts/open-platform.sh
Terminal=false
X-GNOME-Autostart-enabled=true
X-GNOME-Autostart-Delay=8
DESKTOP
  chown "$user:$user" "$home_dir/.config/autostart/mavi-vllm-platform.desktop"
  chmod +x "$app/scripts/open-platform.sh"
fi

mkdir -p "$app/backups"
if [ -f "/etc/systemd/system/${engine}" ] && [ ! -f "$app/backups/${engine}.original" ]; then
  cp "/etc/systemd/system/${engine}" "$app/backups/${engine}.original"
fi

install -m 0755 -o root -g root "$app/build/mavi-backend" "$binary.new"
mv -Tf "$binary.new" "$binary"

cat > /etc/sudoers.d/mavi-vllm-platform <<SUDO
${user} ALL=(root) NOPASSWD: /usr/bin/systemctl start ${engine} --no-block, /usr/bin/systemctl stop ${engine} --no-block, /usr/bin/systemctl restart ${engine} --no-block, /usr/bin/systemctl enable ${engine} --no-block, /usr/bin/systemctl disable ${engine} --no-block, /usr/bin/systemctl reset-failed ${engine} --no-block
SUDO
chmod 440 /etc/sudoers.d/mavi-vllm-platform
visudo -cf /etc/sudoers.d/mavi-vllm-platform

printf '%s\n' "$platform_unit" > /etc/systemd/system/mavi-vllm-platform.service
printf '%s\n' "$gateway_unit" > /etc/systemd/system/mavi-vllm-gateway.service
printf '%s\n' "$engine_unit_body" > "/etc/systemd/system/${engine}"

systemctl daemon-reload
systemctl stop "$engine" 2>/dev/null || true

if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
  ufw allow "${admin_port}/tcp" comment 'mavi vLLM management'
fi

systemctl enable mavi-vllm-platform.service mavi-vllm-gateway.service
if [ "$engine_enabled" -eq 1 ]; then
  systemctl enable "$engine"
else
  systemctl disable "$engine"
fi

systemctl restart mavi-vllm-platform.service mavi-vllm-gateway.service
if [ "$engine_running" -eq 1 ]; then
  systemctl reset-failed "$engine" || true
  systemctl start "$engine"
  systemctl is-active --quiet "$engine"
fi
systemctl is-active --quiet mavi-vllm-platform.service
systemctl is-active --quiet mavi-vllm-gateway.service
echo "mavi-vllm services are active for ${GPU_NAME} (${GPU_ARCH_LABEL}, tier=${CAPACITY_TIER}, backend=${backend})."
