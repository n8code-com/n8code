#!/bin/bash
# Keep the XFCE desktop manager alive.
#
# KasmVNC starts XFCE through xstartup. xfdesktop (the wallpaper/desktop icons
# process) can exit when the X screen is resized or when the session manager
# restarts; XFCE does not always restart it. This keeper starts it again and
# leaves the XFCE-session copy alone when it is already running.
set -u
export HOME=/home/dev
export DISPLAY=:1
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [ -f /home/dev/.Xauthority ]; then
  export XAUTHORITY=/home/dev/.Xauthority
fi

for _ in $(seq 1 30); do
  if xdpyinfo >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

while true; do
  if ! pgrep -u "$(id -u)" -x xfdesktop >/dev/null 2>&1; then
    xfdesktop >/tmp/n8code-xfdesktop.log 2>&1 &
  fi
  sleep 5
done
