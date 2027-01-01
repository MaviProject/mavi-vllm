#!/bin/bash
set -euo pipefail

user="${MAVI_USER:-${SUDO_USER:-mavi}}"
home_dir="$(eval echo "~$user")"
app="${MAVI_APP_DIR:-$home_dir/mavi-vllm-platform}"
inference="${MAVI_INFERENCE_ROOT:-$home_dir/inference}"
model_dir="${MAVI_MODEL_DIR:-$inference/models/liuxing}"
binary=/usr/local/bin/mavi-vllm-backend
engine="${MAVI_ENGINE_UNIT:-mavi-llamacpp.service}"
capacity_tier="${MAVI_CAPACITY_TIER:-strix-halo-96g}"
target_gpu_mem_gib="${MAVI_TARGET_GPU_MEM_GIB:-96}"
kv_cache_type="${MAVI_LLAMA_CACHE_TYPE:-q8_0}"
cache_reuse="${MAVI_LLAMA_CACHE_REUSE:-256}"
if [ -n "${MAVI_LLAMA_ACCEL:-}" ]; then
  llama_accel="$MAVI_LLAMA_ACCEL"
elif [ -x "$inference/llama.cpp/build-rocm/bin/llama-server" ]; then
  llama_accel="rocm"
else
  llama_accel="vulkan"
fi
if [ "$llama_accel" = "rocm" ] || [ "$llama_accel" = "hip" ]; then
  llama_server_bin="${MAVI_LLAMA_SERVER:-$inference/llama.cpp/build-rocm/bin/llama-server}"
  llama_device="${MAVI_LLAMA_DEVICE:-ROCm0}"
else
  llama_server_bin="${MAVI_LLAMA_SERVER:-$inference/llama.cpp/build/bin/llama-server}"
  llama_device="${MAVI_LLAMA_DEVICE:-Vulkan0}"
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "Please run as root (e.g. sudo bash scripts/install-amd-strix-halo.sh)" >&2
  exit 1
fi

usermod -aG render,video "$user"

# Configure 96 GiB unified GPU memory pool (BIOS VRAM + Linux TTM GTT = 96 GiB)
# Keeping BIOS UMA at 64 GiB + 32 GiB GTT preserves ~62 GiB host RAM for OS and optional CPU-mapped embedding/PLE tables.
if [ "${MAVI_CONFIGURE_GRUB_GPU_MEM:-1}" = "1" ] && [ -f /etc/default/grub ]; then
  vram_bytes=0
  for card in /sys/class/drm/card*/device; do
    if [ -f "$card/vendor" ] && [ "$(cat "$card/vendor" 2>/dev/null)" = "0x1002" ] && [ -f "$card/mem_info_vram_total" ]; then
      vram_bytes="$(cat "$card/mem_info_vram_total" 2>/dev/null || echo 0)"
      break
    fi
  done
  vram_gib=$(( vram_bytes / 1024 / 1024 / 1024 ))
  gtt_gib=$(( target_gpu_mem_gib - vram_gib ))
  if [ "$gtt_gib" -lt 16 ]; then
    gtt_gib=16
  fi
  gtt_mib=$(( gtt_gib * 1024 ))
  ttm_pages=$(( gtt_gib * 262144 ))
  python3 - "$gtt_mib" "$ttm_pages" <<'PY'
import pathlib, re, sys
gtt_mib, ttm_pages = sys.argv[1], sys.argv[2]
grub = pathlib.Path("/etc/default/grub")
text = grub.read_text(encoding="utf-8")
m = re.search(r'^GRUB_CMDLINE_LINUX_DEFAULT="([^"]*)"', text, flags=re.M)
if m:
    tokens = [t for t in m.group(1).split()
              if not t.startswith(("amdgpu.gttsize=", "ttm.pages_limit=", "ttm.page_pool_size="))]
    tokens += [f"amdgpu.gttsize={gtt_mib}", f"ttm.pages_limit={ttm_pages}", f"ttm.page_pool_size={ttm_pages}"]
    new_line = f'GRUB_CMDLINE_LINUX_DEFAULT="{" ".join(tokens)}"'
    new_text = text[:m.start()] + new_line + text[m.end():]
    if new_text != text:
        grub.write_text(new_text, encoding="utf-8")
        print(f"UPDATED_GRUB={new_line}")
PY
  if command -v update-grub >/dev/null; then
    update-grub >/dev/null
  fi
fi

# Persist performance power profile across reboots so APU stays at full TDP ceiling
if command -v powerprofilesctl >/dev/null; then
  powerprofilesctl set performance 2>/dev/null || true
  cat > /etc/systemd/system/mavi-performance-profile.service <<'UNIT'
[Unit]
Description=Set AMD Strix Halo power profile to performance for AI inference
After=power-profiles-daemon.service
Wants=power-profiles-daemon.service

[Service]
Type=oneshot
ExecStart=/usr/bin/powerprofilesctl set performance
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
fi

# Prevent desktop auto-suspend/hibernate so the inference host stays reachable 24/7
if [ "${MAVI_DISABLE_SLEEP:-1}" = "1" ]; then
  systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1 || true
fi

/usr/sbin/runuser -u "$user" -- cmake -S "$app" -B "$app/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF
/usr/sbin/runuser -u "$user" -- cmake --build "$app/build" --parallel "${MAVI_BACKEND_BUILD_JOBS:-$(nproc)}"

engine_enabled=1
engine_running=1
if [ -f "$app/data/platform.sqlite3" ]; then
  systemctl is-enabled --quiet "$engine" || engine_enabled=0
  systemctl is-active --quiet "$engine" || engine_running=0
fi

install -m 0755 -o root -g root "$app/build/mavi-backend" "$binary.new"
mv -Tf "$binary.new" "$binary"

chmod +x "$app/scripts/open-platform.sh"

# Desktop autostart & shortcut (auto-open default browser to local management UI)
install -d -o "$user" -g "$user" "$home_dir/.config/autostart"
desktop_entry="[Desktop Entry]
Type=Application
Name=mavi-vllm Management Console
Comment=Open the local inference management platform
Exec=$app/scripts/open-platform.sh
Terminal=false
X-GNOME-Autostart-enabled=true
X-GNOME-Autostart-Delay=8"

printf '%s\n' "$desktop_entry" > "$home_dir/.config/autostart/mavi-vllm-platform.desktop"
chown "$user:$user" "$home_dir/.config/autostart/mavi-vllm-platform.desktop"
chmod 0644 "$home_dir/.config/autostart/mavi-vllm-platform.desktop"

desktop_dir=""
if command -v xdg-user-dir >/dev/null 2>&1; then
  desktop_dir="$(/usr/sbin/runuser -u "$user" -- xdg-user-dir DESKTOP 2>/dev/null || true)"
fi
if [ -z "$desktop_dir" ] || [ "$desktop_dir" = "$home_dir" ] || [ ! -d "$desktop_dir" ]; then
  desktop_dir="$home_dir/Desktop"
fi
if [ -d "$desktop_dir" ]; then
  shortcut="$desktop_dir/mavi-vllm-platform.desktop"
  printf '%s\n' "$desktop_entry" > "$shortcut"
  chown "$user:$user" "$shortcut"
  chmod 0755 "$shortcut"
fi

# Firefox policy: open management UI directly without first-run welcome pages
install -d -m 0755 /etc/firefox/policies
cat > /etc/firefox/policies/policies.json <<'POLICY'
{
  "policies": {
    "DontCheckDefaultBrowser": true,
    "OverrideFirstRunPage": "http://127.0.0.1:20204/",
    "OverridePostUpdatePage": "",
    "Homepage": {
      "URL": "http://127.0.0.1:20204/",
      "Locked": false,
      "StartPage": "homepage"
    }
  }
}
POLICY
chmod 0644 /etc/firefox/policies/policies.json

# Optional GDM3 autologin so headless reboot automatically enters GNOME and opens browser
if [ "${MAVI_ENABLE_AUTOLOGIN:-1}" = "1" ] && [ -f /etc/gdm3/custom.conf ]; then
  python3 - "$user" <<'PY'
import pathlib, re, sys
user = sys.argv[1]
conf = pathlib.Path("/etc/gdm3/custom.conf")
text = conf.read_text(encoding="utf-8")
lines = text.splitlines()
out = []
in_daemon = False
seen_enable = False
seen_user = False
for line in lines:
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]"):
        if in_daemon:
            if not seen_enable:
                out.append("AutomaticLoginEnable=true")
                seen_enable = True
            if not seen_user:
                out.append(f"AutomaticLogin={user}")
                seen_user = True
        in_daemon = (stripped == "[daemon]")
        out.append(line)
        continue
    if in_daemon and re.match(r"^#?\s*AutomaticLoginEnable\s*=", stripped):
        out.append("AutomaticLoginEnable=true")
        seen_enable = True
        continue
    if in_daemon and re.match(r"^#?\s*AutomaticLogin\s*=", stripped):
        out.append(f"AutomaticLogin={user}")
        seen_user = True
        continue
    out.append(line)
if in_daemon:
    if not seen_enable:
        out.append("AutomaticLoginEnable=true")
    if not seen_user:
        out.append(f"AutomaticLogin={user}")
conf.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
fi

cat > /etc/sudoers.d/mavi-vllm-platform <<SUDO
$user ALL=(root) NOPASSWD: /usr/bin/systemctl start $engine --no-block, /usr/bin/systemctl stop $engine --no-block, /usr/bin/systemctl restart $engine --no-block, /usr/bin/systemctl enable $engine --no-block, /usr/bin/systemctl disable $engine --no-block, /usr/bin/systemctl reset-failed $engine --no-block
SUDO
chmod 440 /etc/sudoers.d/mavi-vllm-platform
visudo -cf /etc/sudoers.d/mavi-vllm-platform

cat > /etc/systemd/system/mavi-vllm-platform.service <<UNIT
[Unit]
Description=mavi_vllm management platform (AMD Strix Halo)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$user
Group=$user
SupplementaryGroups=render video
WorkingDirectory=$app
Environment=MAVI_PLATFORM_ROOT=$app
Environment=MAVI_ENGINE_BACKEND=llamacpp
Environment=MAVI_ENGINE_UNIT=$engine
Environment=MAVI_CAPACITY_TIER=$capacity_tier
Environment=MAVI_AMDGPU_INCLUDE_GTT=1
ExecStart=$binary admin
Restart=always
RestartSec=3
UMask=0077
NoNewPrivileges=false
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/systemd/system/mavi-vllm-gateway.service <<UNIT
[Unit]
Description=mavi OpenAI authenticated API gateway (AMD Strix Halo)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$user
Group=$user
WorkingDirectory=$app
Environment=MAVI_PLATFORM_ROOT=$app
Environment=MAVI_ENGINE_UNIT=$engine
Environment=MAVI_CAPACITY_TIER=$capacity_tier
ExecStart=$binary gateway
Restart=always
RestartSec=3
UMask=0077
NoNewPrivileges=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT

cat > "/etc/systemd/system/$engine" <<UNIT
[Unit]
Description=llama.cpp inference engine managed by mavi (AMD Strix Halo)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=600
StartLimitBurst=3

[Service]
Type=simple
User=$user
Group=$user
SupplementaryGroups=render video
WorkingDirectory=$app
Environment=MAVI_PLATFORM_ROOT=$app
Environment=MAVI_ENGINE_BACKEND=llamacpp
Environment=MAVI_ENGINE_UNIT=$engine
Environment=MAVI_CAPACITY_TIER=$capacity_tier
Environment=MAVI_INFERENCE_ROOT=$inference
Environment=MAVI_MODEL_DIR=$model_dir
Environment=MAVI_LLAMA_ACCEL=$llama_accel
Environment=MAVI_LLAMA_SERVER=$llama_server_bin
Environment=GGML_VK_VISIBLE_DEVICES=0
Environment=MAVI_LLAMA_DEVICE=$llama_device
Environment=MAVI_LLAMA_CACHE_TYPE_K=$kv_cache_type
Environment=MAVI_LLAMA_CACHE_TYPE_V=$kv_cache_type
Environment=MAVI_LLAMA_CACHE_REUSE=$cache_reuse
Environment=MAVI_ENABLE_MTP=1
ExecStart=$binary engine
Restart=on-failure
RestartSec=15
TimeoutStopSec=30
KillMode=control-group
UMask=0077
NoNewPrivileges=true
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl stop "$engine" 2>/dev/null || true

if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
  ufw allow 20204/tcp comment 'mavi vLLM management'
fi

systemctl enable mavi-vllm-platform.service mavi-vllm-gateway.service
if [ -f /etc/systemd/system/mavi-performance-profile.service ]; then
  systemctl enable mavi-performance-profile.service
  systemctl start mavi-performance-profile.service || true
fi
if [ "$engine_enabled" -eq 1 ]; then
  systemctl enable "$engine"
else
  systemctl disable "$engine"
fi

systemctl restart mavi-vllm-platform.service mavi-vllm-gateway.service
systemctl is-active --quiet mavi-vllm-platform.service
systemctl is-active --quiet mavi-vllm-gateway.service

llama_bin="$llama_server_bin"
has_gguf=0
if [ -n "${MAVI_MODEL_FILE:-}" ] && [ -f "$MAVI_MODEL_FILE" ]; then
  has_gguf=1
elif [ -d "$model_dir" ] && find "$model_dir" -type f -name '*.gguf' ! -name 'mmproj*' ! -name 'mtp*' | grep -q .; then
  has_gguf=1
fi

if [ "$engine_running" -eq 1 ] && [ -x "$llama_bin" ] && [ "$has_gguf" -eq 1 ]; then
  systemctl reset-failed "$engine" || true
  systemctl start "$engine"
  systemctl is-active --quiet "$engine"
  echo "Engine $engine started."
else
  echo "Management platform & gateway are active. Engine $engine not started yet (waiting for model weights or llama-server binary)."
fi
