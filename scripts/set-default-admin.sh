#!/bin/bash
set -euo pipefail
user="${MAVI_USER:-${SUDO_USER:-$(id -un)}}"
if [ "$EUID" -eq 0 ] && [ "$user" = "root" ]; then
  user="mavi"
fi
export MAVI_PLATFORM_ROOT="${MAVI_PLATFORM_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
if [ "$EUID" -eq 0 ]; then
  exec /usr/sbin/runuser -u "$user" -- /usr/local/bin/mavi-vllm-backend reset-admin
fi
exec /usr/local/bin/mavi-vllm-backend reset-admin
