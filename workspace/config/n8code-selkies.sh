#!/bin/bash
set -u
export HOME=/home/dev
export DISPLAY=:1

if command -v selkies >/dev/null 2>&1; then
  exec selkies --addr 127.0.0.1 --port 8080
fi

if command -v selkies-gstreamer >/dev/null 2>&1; then
  exec selkies-gstreamer --addr 127.0.0.1 --port 8080
fi

echo "[n8code] Selkies is not installed; KasmVNC, xrdp and noVNC remain available."
sleep infinity
