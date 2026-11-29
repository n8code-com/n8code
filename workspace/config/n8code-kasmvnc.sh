#!/bin/bash
set -u
export HOME=/home/dev
export DISPLAY=:1
# KasmVNC reads /etc/kasmvnc/kasmvnc.yaml for interface/port.
# -fg keeps the process in the foreground so systemd can supervise it.
# -select-de XFCE and -xstartup skip the interactive desktop prompt.
args=(
  -fg
  -geometry 1920x1080
  -depth 24
  -SecurityTypes None
  -select-de XFCE
  -xstartup /home/dev/.vnc/xstartup
)
# The image binds to loopback (SSH tunnel only). Docker/other hosts can opt into
# a wider bind without changing the image default.
if [ -n "${N8CODE_KASMVNC_INTERFACE:-}" ]; then
  args+=(-interface "$N8CODE_KASMVNC_INTERFACE")
fi
exec /usr/bin/kasmvncserver :1 "${args[@]}"
