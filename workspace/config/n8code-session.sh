#!/usr/bin/env bash
# N8code desktop session launcher.
#
# Usage:
#   n8code-session start [auto|kasmvnc|novnc|xrdp|selkies|web-preview|legacy|all]
#   n8code-session stop
#   n8code-session status
#
# Only the selected transport is started. Switching to xrdp stops the KasmVNC
# stack (xrdp runs its own Xvnc session); switching back starts it again.
# `start` with no transport keeps the old KasmVNC + noVNC behaviour so an older
# desktop build can still open the default transport.
set -uo pipefail

ALL_UNITS=(
  n8code-kasmvnc
  n8code-xfdesktop
  n8code-novnc
  n8code-selkies
  n8code-opencode
  xrdp
  xrdp-sesman
)

usage() {
  echo "usage: n8code-session start [auto|kasmvnc|novnc|xrdp|selkies|web-preview|legacy|all] | stop | status" >&2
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
  # Keep xfdesktop alive after XFCE session-manager restarts/resizes.
  systemctl start n8code-xfdesktop 2>/dev/null || true
  start_opencode
  return 0
}

start_novnc() {
  start_kasmvnc || return 1
  systemctl start n8code-novnc || {
    log "n8code-novnc failed to start"
    return 1
  }
  if ! wait_for_port 6081 20; then
    log "noVNC (websockify) did not open port 6081"
    return 1
  fi
  return 0
}

start_xrdp() {
  # xrdp starts its own Xvnc on display :10; it does not need KasmVNC.
  systemctl start xrdp-sesman 2>/dev/null || true
  systemctl start xrdp || {
    log "xrdp failed to start"
    systemctl --no-pager --lines=20 status xrdp xrdp-sesman 2>/dev/null || true
    return 1
  }
  if ! wait_for_port 3389 20; then
    log "xrdp did not open port 3389"
    systemctl --no-pager --lines=20 status xrdp xrdp-sesman 2>/dev/null || true
    return 1
  fi
  return 0
}

start_selkies() {
  start_kasmvnc || return 1
  systemctl start n8code-selkies 2>/dev/null || true
  return 0
}

stop_other_transports() {
  local keep="$1"
  if [ "$keep" != "novnc" ]; then
    systemctl stop n8code-novnc 2>/dev/null || true
  fi
  if [ "$keep" != "selkies" ]; then
    systemctl stop n8code-selkies 2>/dev/null || true
  fi
  if [ "$keep" != "xrdp" ]; then
    systemctl stop xrdp xrdp-sesman 2>/dev/null || true
  fi
  if [ "$keep" != "kasmvnc" ] && [ "$keep" != "novnc" ] && [ "$keep" != "selkies" ]; then
    systemctl stop n8code-xfdesktop 2>/dev/null || true
    systemctl stop n8code-kasmvnc 2>/dev/null || true
  fi
}

case "${1:-}" in
  start)
    transport="${2:-legacy}"
    case "$transport" in
      legacy|all)
        # Older desktop builds call `start` without a transport and expect both.
        stop_other_transports "novnc"
        start_novnc || exit 1
        ;;
      auto|kasmvnc)
        stop_other_transports "kasmvnc"
        start_kasmvnc || exit 1
        ;;
      novnc)
        stop_other_transports "novnc"
        start_novnc || exit 1
        ;;
      xrdp)
        stop_other_transports "xrdp"
        start_xrdp || exit 1
        ;;
      selkies)
        stop_other_transports "selkies"
        start_selkies || exit 1
        ;;
      web-preview)
        # Not a desktop; the Browser panel opens the forwarded dev server.
        stop_other_transports "none"
        ;;
      *)
        usage
        ;;
    esac
    ;;
  start-all)
    # Debug helper: every transport at once.
    systemctl start n8code-kasmvnc
    wait_for_port 6080 30 || log "KasmVNC did not open port 6080"
    systemctl start n8code-xfdesktop 2>/dev/null || true
    start_opencode
    for unit in n8code-novnc n8code-selkies xrdp xrdp-sesman; do
      systemctl start "$unit" 2>/dev/null || true
    done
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
