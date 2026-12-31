set -euo pipefail
MAVI_USER="${MAVI_USER:-$(id -un)}"
MAVI_APP_DIR="${MAVI_APP_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"
MAVI_ENGINE_UNIT="${MAVI_ENGINE_UNIT:-qwen3.8-vllm.service}"
if ! systemctl list-unit-files "$MAVI_ENGINE_UNIT" --no-legend 2>/dev/null | grep -q "$MAVI_ENGINE_UNIT"; then
  if systemctl list-unit-files mavi-llamacpp.service --no-legend 2>/dev/null | grep -q mavi-llamacpp.service; then
    MAVI_ENGINE_UNIT="mavi-llamacpp.service"
  fi
fi
export MAVI_USER MAVI_APP_DIR MAVI_ENGINE_UNIT
python3 - <<'PY'
import os,subprocess,pathlib,time
user=os.environ['MAVI_USER']
root=pathlib.Path(os.environ['MAVI_APP_DIR'])
desktop={}
try:
    out=subprocess.check_output(['systemctl','--user','show-environment'],text=True,stderr=subprocess.DEVNULL)
    for line in out.splitlines():
        if '=' in line:
            k,v=line.split('=',1)
            desktop[k]=v
except Exception:
    pass
try:
    pid=subprocess.check_output(['pgrep','-u',user,'-x','gnome-shell'],text=True).split()[0]
    for item in (pathlib.Path('/proc')/pid/'environ').read_bytes().decode(errors='replace').split('\0'):
        if '=' in item:
            k,v=item.split('=',1)
            desktop.setdefault(k,v)
except Exception:
    pass
env=os.environ.copy()
for name in ['DISPLAY','WAYLAND_DISPLAY','XDG_RUNTIME_DIR','DBUS_SESSION_BUS_ADDRESS','XAUTHORITY','XDG_CURRENT_DESKTOP','DESKTOP_SESSION','XDG_SESSION_TYPE']:
    if name in desktop:env[name]=desktop[name]
(root/'data').mkdir(parents=True,exist_ok=True)
log=open(root/'data/desktop-launch.log','ab')
p=subprocess.Popen([str(root/'scripts/open-platform.sh')],env=env,stdout=log,stderr=subprocess.STDOUT,stdin=subprocess.DEVNULL,start_new_session=True)
try:code=p.wait(timeout=8)
except subprocess.TimeoutExpired:code=None
print('DESKTOP_LAUNCH_PID',p.pid,'EXIT_CODE',code)
print('AUTOSTART_FILE',(pathlib.Path.home()/'.config/autostart/mavi-vllm-platform.desktop').exists())
PY
systemctl is-enabled mavi-vllm-platform.service mavi-vllm-gateway.service "$MAVI_ENGINE_UNIT"
