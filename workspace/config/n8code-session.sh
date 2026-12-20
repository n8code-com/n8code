#!/usr/bin/env bash
# N8code desktop session launcher.
#
# Usage:
#   n8code-session start
#   n8code-session stop
#   n8code-session status
#
# KasmVNC is the only desktop transport. `start` is idempotent and any legacy
# argument (for example `start novnc`) is ignored so an older desktop build can
# still start the one supported desktop.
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
  grep -qE "[:.]${port}$" < <(ss -ltn 2>/dev/null | awk '{print $4}')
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
  # Keep xfdesktop alive after XFCE session-manager restarts/resizes.
  systemctl start n8code-xfdesktop 2>/dev/null || true
  start_opencode
  return 0
}

case "${1:-}" in
  start)
    start_kasmvnc || exit 1
    ;;
  stop)
    for unit in "${ALL_UNITS[@]}"; do
      systemctl stop "$unit" 2>/dev/null || true
    done
    ;;
  status)
    systemctl --no-pager --lines=0 status "${ALL_UNITS[@]}" || true
    ;;
  *)
    usage
    ;;
esac
