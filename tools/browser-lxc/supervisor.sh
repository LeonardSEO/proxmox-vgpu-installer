#!/bin/sh
# Xvfb + Chromium + password-protected VNC/noVNC + loopback API inside the browser LXC.
set -eu
export DISPLAY="${DISPLAY:-:99}"
: "${VNC_PASSWORD:?VNC_PASSWORD is required}"
LOG_DIR=/var/log/vgpu-browser
mkdir -p "$LOG_DIR" /home/user/Downloads /run/vgpu-browser
chown -R user:user /home/user/Downloads 2>/dev/null || true
Xvfb "$DISPLAY" -screen 0 1280x800x24 -nolisten tcp >"$LOG_DIR/xvfb.log" 2>&1 &
sleep 1
if command -v fluxbox >/dev/null 2>&1; then fluxbox >"$LOG_DIR/fluxbox.log" 2>&1 & fi
x11vnc -display "$DISPLAY" -rfbport 5901 -localhost -forever -shared -passwd "$VNC_PASSWORD" \
    >"$LOG_DIR/x11vnc.log" 2>&1 &
websockify --web /usr/share/novnc 127.0.0.1:6080 127.0.0.1:5901 >"$LOG_DIR/novnc.log" 2>&1 &
exec /opt/browser-api/bin/uvicorn main:app --app-dir /usr/local/lib/vgpu-browser --host 127.0.0.1 --port 6081
