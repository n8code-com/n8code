#!/bin/bash
set -u
export HOME=/home/dev
export DISPLAY=:1

# Per-workspace display geometry. The control plane writes
# /etc/n8code/desktop.conf when the desktop starts; the default stays
# 1920x1080 so older images and manual starts keep working.
GEOMETRY="${N8CODE_DESKTOP_GEOMETRY:-1920x1080}"
if [ -r /etc/n8code/desktop.conf ]; then
  CONFIGURED=$(sed -n 's/^N8CODE_DESKTOP_GEOMETRY=//p' /etc/n8code/desktop.conf | head -1)
  if [ -n "${CONFIGURED:-}" ]; then
    GEOMETRY="$CONFIGURED"
  fi
fi
case "$GEOMETRY" in
  [0-9]*x[0-9]*) ;;
  *) GEOMETRY="1920x1080" ;;
esac

# Bind the private container interface, not loopback: the host's SSH tunnel
# connects to the container IP, and KasmVNC's own web server lives on this port.
INTERFACE="${N8CODE_KASMVNC_INTERFACE:-0.0.0.0}"

# KasmVNC reads /etc/kasmvnc/kasmvnc.yaml for the rest of the settings.
# -fg keeps the process in the foreground so systemd can supervise it.
# -select-de XFCE and -xstartup skip the interactive desktop prompt.
args=(
  -fg
  -geometry "$GEOMETRY"
  -depth 24
  -SecurityTypes None
  -select-de XFCE
  -xstartup /home/dev/.vnc/xstartup
  -interface "$INTERFACE"
)
exec /usr/bin/kasmvncserver :1 "${args[@]}"
