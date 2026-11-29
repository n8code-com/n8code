#!/usr/bin/env bash
# Lean session launcher: KasmVNC (X server), noVNC and OpenCode.
# Use `n8code-session start-all` to also start Selkies and xrdp for debugging.
set -uo pipefail

LEAN_UNITS=(n8code-kasmvnc n8code-novnc n8code-opencode)
ALL_UNITS=(n8code-kasmvnc n8code-selkies n8code-novnc n8code-opencode xrdp)

usage() {
  echo "usage: n8code-session start|start-all|stop|status" >&2
  exit 2
}

port_open() {
  local port="$1"
  ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
}

wait_for_kasmvnc() {
  for _ in $(seq 1 30); do
    if port_open 6080; then
      return 0
    fi
    sleep 1
  done
  return 1
}

case "${1:-}" in
  start)
    # KasmVNC is the X server and required. noVNC is always started; OpenCode
    # only starts once its CLI has been installed from the Agent tab.
    systemctl start n8code-kasmvnc || exit 1
    wait_for_kasmvnc || {
      echo "KasmVNC did not open port 6080" >&2
      exit 1
    }
    if command -v opencode >/dev/null 2>&1; then
      systemctl start n8code-opencode 2>/dev/null || true
    fi
    systemctl start n8code-novnc 2>/dev/null || true
    ;;
  start-all)
    systemctl start n8code-kasmvnc
    for unit in n8code-selkies n8code-novnc n8code-opencode xrdp; do
      if [ "$unit" = "n8code-opencode" ] && ! command -v opencode >/dev/null 2>&1; then
        continue
      fi
      systemctl start "$unit" 2>/dev/null || true
    done
    wait_for_kasmvnc || {
      echo "KasmVNC did not open port 6080" >&2
      exit 1
    }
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
