#!/usr/bin/env bash
# Install workspace bundles inside a running workspace.
#
#   sudo n8code-bundles git build node@26 python@3.15 desktop firefox
#
# Versioned bundles use `id@version` (for example `node@26`, `python@3.15`).
# Bundles without a version selector use their bare id (`firefox`, `edge`).
#
# The golden image carries only the base runtime. Every bundle here is
# idempotent: a bundle that is already present at the requested version is
# verified and skipped, so the control plane can re-run the whole list on every
# start without touching a workspace that is already correct.
#
# Removal is declarative: callers always pass the full wanted selection, so
# anything recorded in the state file but not passed in is uninstalled first
# (see runner.sh). Only state-marked entries are ever removed.
#
# The installed selections are recorded in /etc/n8code/bundles for status
# reporting and for the workspace profile (Firefox/Chrome marker checks).
set -uo pipefail

LOG_PREFIX="[n8code-bundles]"
log() { printf '%s %s\n' "$LOG_PREFIX" "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }
pkg() { DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"; }

# Purge only packages that are actually installed (purging a package that
# was never installed can fail the run); used by the uninstallers.
purge_packages() {
  local pkgs=() p
  for p in "$@"; do
    if grep -q "install ok installed" <<<"$(dpkg-query -W -f='${Status}' "$p" 2>/dev/null)"; then
      pkgs+=("$p")
    fi
  done
  [ "${#pkgs[@]}" -eq 0 ] && return 0
  DEBIAN_FRONTEND=noninteractive apt-get purge -y "${pkgs[@]}" >/dev/null 2>&1
}

if [ "$(id -u)" -ne 0 ]; then
  echo "run as root" >&2
  exit 1
fi

STATE_DIR=/etc/n8code
STATE_FILE="$STATE_DIR/bundles"
mkdir -p "$STATE_DIR"
touch "$STATE_FILE"

is_installed() { grep -Fxq -- "$1" "$STATE_FILE" 2>/dev/null; }

# Serialise state updates: concurrent workspace starts can run the bundle
# installer at the same time, and two awk/tmp/mv writers would lose entries.
update_state() {
  local action="$1" selection="$2" base tmp
  base="${selection%%@*}"
  tmp="$(mktemp "${STATE_FILE}.XXXXXX")"
  exec 9>"${STATE_FILE}.lock"
  if command -v flock >/dev/null 2>&1; then
    flock 9
  fi
  # Keep only one selection per bundle base id.
  awk -v base="$base" -v sel="$selection" \
    '$0 != base && $0 != sel && index($0, base "@") != 1 { print }' \
    "$STATE_FILE" >"$tmp" 2>/dev/null || true
  if [ "$action" = "mark" ]; then
    printf '%s\n' "$selection" >>"$tmp"
  fi
  mv -f "$tmp" "$STATE_FILE"
  if command -v flock >/dev/null 2>&1; then
    flock -u 9
  fi
  exec 9>&-
}

mark_installed() { update_state mark "$1"; }
unmark_installed() { update_state unmark "$1"; }
