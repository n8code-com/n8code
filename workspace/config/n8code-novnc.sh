#!/bin/bash
# noVNC backend. KasmVNC provides the X server and its own web port; this
# service mirrors the display with x11vnc and exposes it through websockify.
set -u
export HOME=/home/dev
export DISPLAY=:1

# Port 6080 can be open before X is ready. Wait for the display itself so
# x11vnc does not exit during a normal session start.
for _ in $(seq 1 30); do
  if xdpyinfo -display :1 >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

# Keep x11vnc alive if KasmVNC restarts its X server. systemd stops the whole
# unit cgroup, so this supervisor and x11vnc are cleaned up with websockify.
(
  while true; do
    # -xrandr lets the noVNC client resize the X display to the panel size
    # (resize=remote) instead of showing a fixed 1920x1080 canvas.
    x11vnc -display :1 -localhost -nopw -forever -shared -xrandr \
      -rfbport 5900 -o /home/dev/.vnc/x11vnc.log
    sleep 2
  done
) &
X11VNC_SUPERVISOR=$!
trap 'kill "$X11VNC_SUPERVISOR" 2>/dev/null || true' EXIT

exec websockify --web=/usr/share/novnc 0.0.0.0:6081 127.0.0.1:5900
