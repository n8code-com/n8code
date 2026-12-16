#!/usr/bin/env bash
# Install a N8code Incus host on a clean Ubuntu server.
#
# This script is intentionally host-only: it installs and configures Incus,
# the lvmthin storage pool, the n8code-ws profile, the key-only n8code SSH user,
# fail2ban and the boot-persistence units. It imports the golden workspace
# image from a local tarball (or an Incus remote) and never installs Docker on
# the host.
#
# The script is public so operators can review everything it changes. It is
# idempotent: existing pools, profiles, users, images and units are updated
# rather than duplicated. `n8code update` re-runs it with --update.
#
# Run as root on the target host:
#
#   sudo ./install-host.sh \
#     --image-file /var/lib/n8code/n8code.tar.gz \
#     --ssh-pubkey-file /root/n8code.pub \
#     --admin-cidr 203.0.113.0/24
set -euo pipefail

DEBIAN_FRONTEND=noninteractive
export DEBIAN_FRONTEND
export NEEDRESTART_MODE=l
export NEEDRESTART_SUSPEND=1

IMAGE_NAME="${N8CODE_IMAGE:-n8code}"
LEGACY_IMAGE_NAME="${N8CODE_LEGACY_IMAGE:-n8code-workspace}"
# Directory holding the public engine (this repository). The image is built from
# it; nothing is downloaded as a prebuilt artifact.
ENGINE_DIR="${N8CODE_ENGINE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
PROFILE_NAME="${N8CODE_PROFILE:-n8code-ws}"
POOL_NAME="${N8CODE_POOL:-fast}"
POOL_SIZE="${N8CODE_POOL_SIZE:-30G}"
POOL_RESERVE_GB="${N8CODE_POOL_RESERVE_GB:-10}"
POOL_PATH="${N8CODE_POOL_PATH:-/var/lib/incus/fast.img}"
POOL_DRIVER="${N8CODE_POOL_DRIVER:-lvm}"
SSH_USER="${N8CODE_SSH_USER:-n8code}"
SSH_PUBKEY_FILE="${N8CODE_SSH_PUBKEY_FILE:-}"
SSH_PUBKEY="${N8CODE_SSH_PUBKEY:-}"
ADMIN_CIDR="${N8CODE_ADMIN_CIDR:-}"
ENABLE_FAIL2BAN="${N8CODE_FAIL2BAN:-1}"
# Workspace hosts run dockerd on the host (Docker runtime). Set
# N8CODE_DOCKER_RUNTIME=0 or --no-docker-runtime for control-plane-only hosts.
DOCKER_RUNTIME="${N8CODE_DOCKER_RUNTIME:-1}"
ENABLE_FORWARD_UNIT="${N8CODE_FORWARD_UNIT:-1}"
DISABLE_UFW="${N8CODE_DISABLE_UFW:-0}"
ASSUME_YES="${N8CODE_ASSUME_YES:-0}"
UPDATE="${N8CODE_UPDATE:-0}"
IMAGE_VERSION="${N8CODE_IMAGE_VERSION:-}"
IMAGE_FINGERPRINT="${N8CODE_IMAGE_FINGERPRINT:-}"
IMAGE_SHA256="${N8CODE_IMAGE_SHA256:-}"
# Extract a flat string field from version.json without requiring jq or git,
# which are not installed yet on a minimal host (they are installed later in
# the base-packages block).
version_json_field() {
  local key="$1" file="$ENGINE_DIR/version.json"
  [ -f "$file" ] || return 0
  sed -n 's/.*"'"$key"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$file" 2>/dev/null | head -1
}
# Human-readable release numbers from the public repository; no hashes.
ENGINE_VERSION="$(version_json_field version)"
if [ -z "$ENGINE_VERSION" ] && command -v git >/dev/null 2>&1; then
  ENGINE_VERSION="$(git -C "$ENGINE_DIR" rev-parse --short HEAD 2>/dev/null || true)"
fi
if [ -z "${IMAGE_VERSION:-}" ]; then
  IMAGE_VERSION="$(version_json_field image)"
fi
# Host runtime without any golden image. The control plane can install the
# workspace image later with `n8code update`, so a VPS can be prepared before a
# verified image exists.
NO_IMAGE="${N8CODE_NO_IMAGE:-0}"
CONTROL_PLANE="${N8CODE_CONTROL_PLANE:-https://api.sg.n8code.com}"
SITE_IMAGE_NAME="${N8CODE_SITE_IMAGE:-n8code-site}"
SITE_PROFILE="${N8CODE_SITE_PROFILE:-n8code-site}"
SITE_EDGE_PORT="${N8CODE_SITE_EDGE_PORT:-8090}"
EDGE_CONTAINER="${N8CODE_EDGE_CONTAINER:-n8code-edge}"
EDGE_MODE="${N8CODE_EDGE_MODE:-auto}"
SITE_IMAGE_AVAILABLE=0
EDGE_MODE_ACTUAL="off"

log() { printf '\n\033[1;34m[n8code]\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[n8code]\033[0m %s\n' "$*" >&2; }
die() { printf '\n\033[1;31m[n8code]\033[0m %s\n' "$*" >&2; exit 1; }

# Create an instance from an image, but do not wait forever on the init client.
# Some Incus builds leave `incus init` blocked after the instance already
# exists (the unpack operation reports 100% and the container is usable). Poll
# for the instance, then stop the lingering client so the installer can
# configure and start it.
create_instance_from_image() {
  local image="$1"
  local name="$2"
  local profile="$3"
  local log_dir log_file pid i
  log_dir="$(mktemp -d "${TMPDIR:-/tmp}/n8code-create.XXXXXX")"
  log_file="${log_dir}/${name}.log"
  ( incus init "$image" "$name" -p "$profile" --quiet >"$log_file" 2>&1 ) &
  pid=$!
  i=0
  while [ "$i" -lt 600 ]; do
    if incus info "$name" >/dev/null 2>&1; then
      # The database row can exist just before the rootfs is complete.
      sleep 1
      break
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
    i=$((i + 1))
  done
  if ! incus info "$name" >/dev/null 2>&1; then
    wait "$pid" 2>/dev/null || true
    [ -s "$log_file" ] && cat "$log_file" >&2
    rm -rf "$log_dir"
    return 1
  fi
  # Wait at most 5s for the CLI to detach, polling instead of burning 5s every time.
  for i in $(seq 1 25); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.2
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$log_dir"
  return 0
}

usage() {
  cat <<'EOF'
Usage: install-host.sh [options]

Options:
  --engine-dir PATH       Public engine checkout used to build the image
  --image-name NAME       Image alias (default: n8code)
  --image-version VERSION Published image version (written to host.env)
  --image-fingerprint FP   Published image fingerprint (written to host.env)
  --image-sha256 SHA      Published image tarball sha256
  --image-url URL         Published image URL for future updates
  --no-image              Install the host runtime without a golden image
  --site-image-name NAME  Site/edge image alias (default: n8code-site)
  --site-profile NAME     Site/edge profile (default: n8code-site)
  --site-edge-port PORT   Host port for the shared-mode edge (default: 8090)
  --edge-mode MODE        auto, direct, shared or off (default: auto)
  --edge-container NAME   Edge container name (default: n8code-edge)
  --control-plane URL     Control plane URL (default: https://api.sg.n8code.com)
  --profile NAME          Instance profile (default: n8code-ws)
  --pool NAME             Storage pool (default: fast)
  --pool-size SIZE        Initial loop image size (default: 30G)
  --pool-driver DRIVER    Storage pool driver: lvm (default) or btrfs
  --pool-path PATH        Loop image path (default: /var/lib/incus/fast.img)
  --ssh-user NAME         App SSH user (default: n8code)
  --ssh-pubkey-file PATH  Public key for the app user
  --ssh-pubkey KEY        Public key text (alternative to --ssh-pubkey-file)
  --admin-cidr CIDR       Extra fail2ban ignoreip entry (repeatable with commas)
  --skip-fail2ban         Do not install/configure fail2ban
  --no-docker-runtime     Do not install the host Docker workspace runtime
  --no-forward-unit       Do not install the Incus bridge FORWARD unit
  --disable-ufw           Stop and disable ufw on the host (off by default)
  --update                Re-apply the profile/units/user to an existing host
  --yes                   Non-interactive
  -h, --help              Show this help

Environment equivalents use the N8CODE_ prefix, for example N8CODE_POOL_SIZE=40G.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --engine-dir) ENGINE_DIR="$2"; shift 2 ;;
    --image-name) IMAGE_NAME="$2"; shift 2 ;;
    --image-version) IMAGE_VERSION="$2"; shift 2 ;;
    --image-fingerprint) IMAGE_FINGERPRINT="$2"; shift 2 ;;
    --image-sha256) IMAGE_SHA256="$2"; shift 2 ;;
    --no-image) NO_IMAGE=1; shift ;;
    --site-image-name) SITE_IMAGE_NAME="$2"; shift 2 ;;
    --site-profile) SITE_PROFILE="$2"; shift 2 ;;
    --site-edge-port) SITE_EDGE_PORT="$2"; shift 2 ;;
    --edge-mode) EDGE_MODE="$2"; shift 2 ;;
    --edge-container) EDGE_CONTAINER="$2"; shift 2 ;;
    --control-plane) CONTROL_PLANE="$2"; shift 2 ;;
    --profile) PROFILE_NAME="$2"; shift 2 ;;
    --pool) POOL_NAME="$2"; shift 2 ;;
    --pool-size) POOL_SIZE="$2"; shift 2 ;;
    --pool-driver) POOL_DRIVER="$2"; shift 2 ;;
    --pool-path) POOL_PATH="$2"; shift 2 ;;
    --ssh-user) SSH_USER="$2"; shift 2 ;;
    --ssh-pubkey-file) SSH_PUBKEY_FILE="$2"; shift 2 ;;
    --ssh-pubkey) SSH_PUBKEY="$2"; shift 2 ;;
    --admin-cidr) ADMIN_CIDR="$2"; shift 2 ;;
    --skip-fail2ban) ENABLE_FAIL2BAN=0; shift ;;
    --no-docker-runtime) DOCKER_RUNTIME=0; shift ;;
    --no-forward-unit) ENABLE_FORWARD_UNIT=0; shift ;;
    --disable-ufw) DISABLE_UFW=1; shift ;;
    --update) UPDATE=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

# `api.n8code.com` was the pre-regional alias. Map it to the canonical
# Singapore API so a host update rewrites /etc/n8code/host.env.
CONTROL_PLANE="${CONTROL_PLANE/https:\/\/api.n8code.com/https:\/\/api.sg.n8code.com}"

# The golden image alias is now `n8code`. Existing host.env files still carry
# `n8code-workspace`; migrate the name here so a first update rolls forward.
if [ "$IMAGE_NAME" = "$LEGACY_IMAGE_NAME" ]; then
  log "Migrating legacy image alias ${LEGACY_IMAGE_NAME} to n8code"
  IMAGE_NAME="n8code"
fi

[ "$(id -u)" -eq 0 ] || die "Run as root (sudo)."
. /etc/os-release

