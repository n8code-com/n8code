# ---------------------------------------------------------------------------
# Session launcher: start KasmVNC
# ---------------------------------------------------------------------------
cat > /usr/local/bin/n8code-session <<'N8CODE_SESSION'
#!/usr/bin/env bash
# N8code desktop session launcher.
#
# Usage:
#   n8code-session start
#   n8code-session stop
#   n8code-session status
#
# KasmVNC is the only desktop transport. `start` is idempotent and any legacy
# argument is ignored so an older desktop build still starts the one desktop.
set -uo pipefail

ALL_UNITS=(
  n8code-kasmvnc
  n8code-xfdesktop
  n8code-opencode
)

usage() {
  echo "usage: n8code-session start | stop | status" >&2
  exit 2
}

log() { printf '[n8code-session] %s\n' "$*"; }

port_open() {
  local port="$1"
  ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
}

wait_for_port() {
  local port="$1" seconds="${2:-30}"
  for _ in $(seq 1 "$seconds"); do
    if port_open "$port"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

start_opencode() {
  if command -v opencode >/dev/null 2>&1; then
    systemctl start n8code-opencode 2>/dev/null || true
  fi
}

start_kasmvnc() {
  systemctl start n8code-kasmvnc || {
    log "n8code-kasmvnc failed to start"
    systemctl --no-pager --lines=20 status n8code-kasmvnc 2>/dev/null || true
    return 1
  }
  if ! wait_for_port 6080 30; then
    log "KasmVNC did not open port 6080"
    systemctl --no-pager --lines=20 status n8code-kasmvnc 2>/dev/null || true
    return 1
  fi
  systemctl start n8code-xfdesktop 2>/dev/null || true
  start_opencode
  return 0
}

case "${1:-}" in
  start)
    start_kasmvnc || exit 1
    ;;
  stop)
    systemctl stop "${ALL_UNITS[@]}" 2>/dev/null || true
    ;;
  status)
    systemctl --no-pager --lines=0 status "${ALL_UNITS[@]}" || true
    ;;
  *)
    usage
    ;;
esac
N8CODE_SESSION
chmod 0755 /usr/local/bin/n8code-session

# ---------------------------------------------------------------------------
# KasmVNC: HTTP inside the SSH tunnel, private-container bind, configurable
# geometry. TLS was the reason the Electron webview showed a certificate error.
# ---------------------------------------------------------------------------
cat > /etc/kasmvnc/kasmvnc.yaml <<'N8CODE_KASMVNC_YAML'
network:
  protocol: http
  # The container network is private (Incus bridge); the host reaches this
  # port through the SSH tunnel. Loopback would make the tunnel fail.
  interface: 0.0.0.0
  websocket_port: 6080
  ssl:
    # The SSH tunnel already encrypts the connection. Plain HTTP avoids the
    # self-signed-certificate error in the Electron webview.
    require_ssl: false

desktop:
  resolution:
    width: 1920
    height: 1080
  allow_resize: true
  pixel_depth: 24
N8CODE_KASMVNC_YAML

cat > /usr/local/bin/n8code-kasmvnc <<'N8CODE_KASMVNC'
#!/bin/bash
set -u
export HOME=/home/dev
export DISPLAY=:1

# Per-workspace display geometry, written by the control plane at start.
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

INTERFACE="${N8CODE_KASMVNC_INTERFACE:-0.0.0.0}"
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
N8CODE_KASMVNC
chmod 0755 /usr/local/bin/n8code-kasmvnc

mkdir -p /etc/n8code
if [ ! -f /etc/n8code/desktop.conf ]; then
  cat > /etc/n8code/desktop.conf <<'N8CODE_DESKTOP_CONF'
N8CODE_DESKTOP_GEOMETRY=1920x1080
N8CODE_DESKTOP_TERMINAL=xfce4-terminal
N8CODE_DESKTOP_CONF
  chmod 0644 /etc/n8code/desktop.conf
fi
