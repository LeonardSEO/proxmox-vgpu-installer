#!/usr/bin/env bash
# Provision the packages inside an already-created Alpine browser LXC.
# Run inside the container as root. Deliberately does not touch the Proxmox host.
set -euo pipefail
apk add --no-cache chromium xvfb fluxbox x11vnc novnc xterm curl python3 py3-pip ttf-dejavu >/dev/null
python3 -m venv /opt/browser-api
/opt/browser-api/bin/pip install --no-cache-dir fastapi uvicorn >/dev/null
id -u user >/dev/null 2>&1 || adduser -D -H -h /home/user user
mkdir -p /usr/local/lib/vgpu-browser /home/user/Downloads
cp /tmp/vgpu-browser-api.py /usr/local/lib/vgpu-browser/main.py
cp /tmp/vgpu-browser-supervisor.sh /usr/local/bin/vgpu-browser-supervisor.sh
chmod 0755 /usr/local/bin/vgpu-browser-supervisor.sh
