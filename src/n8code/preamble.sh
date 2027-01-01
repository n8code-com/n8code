#!/usr/bin/env bash
# n8code hosted server installer.
#
# This is the script served by https://get.n8code.com. It claims a one-time
# enrollment token, stages the current public engine release, provisions the
# Docker workspace host (Docker 27.x + CRIU, n8code core and the selected shared
# features) and reports the server back to the fleet.
#
# Usage:
#   curl -fsSL https://get.n8code.com | sudo bash -s -- --enroll n8_...
#
# The token is created by the authenticated n8code app (Servers -> Add server).
set -euo pipefail

CONTROL_PLANE="${N8CODE_CONTROL_PLANE:-https://api.n8code.com}"
# The retired `api.sg/eu/us.n8code.com` aliases all forwarded to the single
# master API; hosts enrolled before the cleanup may still carry one in
# /etc/n8code/host.env. Map them to the canonical host so the next
# `n8code update` rewrites host.env.
CONTROL_PLANE="${CONTROL_PLANE/https:\/\/api.sg.n8code.com/https:\/\/api.n8code.com}"
CONTROL_PLANE="${CONTROL_PLANE/https:\/\/api.eu.n8code.com/https:\/\/api.n8code.com}"
CONTROL_PLANE="${CONTROL_PLANE/https:\/\/api.us.n8code.com/https:\/\/api.n8code.com}"
TOKEN=""
SERVER_NAME=""
ADMIN_CIDR=""
WORK_DIR="/var/lib/n8code"
PRIVATE_DIR="${WORK_DIR}/private"
KEY_PATH="${PRIVATE_DIR}/enroll.pub"
ENROLL_JSON="${PRIVATE_DIR}/enroll.json"
COMPLETE_JSON="${PRIVATE_DIR}/complete.json"
HOST_ENV="/etc/n8code/host.env"
# The public repository is the source of truth: the host clones it and builds
# the workspace image from its scripts.
REPO_URL="${N8CODE_REPO_URL:-https://github.com/n8code-com/n8code}"
# Stable core root mounted read-only into workspaces:
#   /opt/n8code/core/releases/<id>/  engine checkout per release
#   /opt/n8code/core/current         atomic relative symlink -> releases/<id>
#   /opt/n8code/core/toolchains/     persistent shared runtime store
CORE_ROOT="${N8CODE_CORE_ROOT:-/opt/n8code/core}"
ENGINE_DIR="${N8CODE_ENGINE_DIR:-$CORE_ROOT/current}"
ENGINE_VERSION=""
ENGINE_COMMIT=""
MANIFEST_URL="${N8CODE_ENGINE_MANIFEST_URL:-https://get.n8code.com/manifest.json}"

log() { printf '\n\033[1;34m[n8code]\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[n8code]\033[0m %s\n' "$*" >&2; }
die() {
  printf '\n\033[1;31m[n8code]\033[0m %s\n' "$*" >&2
  if declare -F ui_emit_event >/dev/null 2>&1; then
    ui_emit_event ERROR "$*"
  fi
  exit 1
}

# Report install progress to the control plane so the app's Add server dialog
# renders the same download bar as the host update. The enrollment token is the
# credential; a failed ping never stops the install.
report() {
  local stage="$1" message="${2:-}" percent="${3:-0}" done_bytes="${4:-0}" total="${5:-0}"
  local speed="${6:-0}" eta="${7:-0}"
  [ -n "${TOKEN:-}" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local body
  body="$(jq -cn \
    --arg token "$TOKEN" --arg stage "$stage" --arg message "$message" \
    --argjson percent "${percent:-0}" --argjson doneBytes "${done_bytes:-0}" \
    --argjson total "${total:-0}" --argjson speed "${speed:-0}" \
    --argjson eta "${eta:-0}" \
    '{token:$token,stage:$stage,message:$message,percent:$percent,bytesDone:$doneBytes,bytesTotal:$total,speedBps:$speed,etaSeconds:$eta}')" \
    || return 0
  curl -sS --max-time 8 -o /dev/null -X POST \
    "${CONTROL_PLANE%/}/api/fleet/enroll/progress" \
    -H 'content-type: application/json' \
    -H 'user-agent: n8code-installer' \
    --data "$body" >/dev/null 2>&1 || true
}

usage() {
  cat <<'EOF'
Usage:
  n8code install --enroll TOKEN   Enroll and install this server
  n8code update                   Stage a new core release and switch it atomically
  n8code update --features LIST   Apply an explicit shared-feature selection
  n8code update --swap-gb N       Set the shared host swap target in GiB
  n8code update --rollback        Switch back to the previous core release and host config
  n8code uninstall                Remove everything n8code installed on this host
  n8code enable-updates           Allow the key-only host user to run updates
  n8code reboot                   Reboot this server (scheduled detached)
  n8code status                   Show the installed core release/host status

Install options:
  --enroll TOKEN          One-time enrollment token from the n8code app.
  --control-plane URL     API base URL (default https://api.n8code.com).
  --name NAME             Server label override.
  --admin-cidr CIDR       Extra fail2ban allow-list CIDR.
  --features LIST         Shared features to enable: sites, display, android
                          (comma separated; default: none).
  --browsers LIST         Browsers to install in the shared display container:
                          firefox, chrome, edge, opera (comma separated).
  --swap-gb N             Shared host disk swap target in GiB (default: half
                          of RAM clamped 2..8; 0 disables managed swap/zram).
  --yes                   Skip the confirmation prompt.
  -h, --help              Show this help.

Update options:
  --scope host|image|all  Compatibility scope; Docker hosts run the core update.
  --features LIST         Shared features: sites, display, android, or none.
                          Pass none to remove all shared containers. Omitting
                          the flag keeps the features recorded in host.env.
  --browsers LIST         Browsers for the shared display container: firefox,
                          chrome, edge, opera, or none. Omitting the flag keeps
                          the selection recorded in host.env.
  --swap-gb N             Shared host disk swap target in GiB. 0 disables
                          n8code-managed swap. Omitting the flag keeps the
                          value recorded in host.env (or uses the RAM default
                          on hosts that have not set it yet).

One-line install:
  curl -fsSL https://get.n8code.com | sudo bash -s -- --enroll TOKEN
EOF
}

find_host_env() {
  local host_env="$HOST_ENV"
  if [ ! -f "$host_env" ]; then
    # Pre-rename installs wrote the host configuration under the old product
    # directory. Look only at the known legacy path, never at arbitrary
    # /etc/*/host.env files that belong to other software on the host.
    local legacy_env="/etc/cloud9/host.env"
    [ -f "$legacy_env" ] && host_env="$legacy_env"
  fi
  printf '%s\n' "$host_env"
}

run_status() {
  local host_env
  host_env="$(find_host_env)"
  if [ -f "$host_env" ]; then
    echo "Host configuration: $host_env"
    if [ -r "$host_env" ]; then
      cat "$host_env"
    else
      echo "(readable only by root)"
    fi
  else
    echo "No $HOST_ENV found; this host has not been installed with n8code."
  fi
  echo
  if command -v docker >/dev/null 2>&1; then
    docker --version 2>/dev/null || true
    docker ps -a --filter name=n8code --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' 2>/dev/null || true
  fi
}

