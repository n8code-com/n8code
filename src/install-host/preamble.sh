#!/usr/bin/env bash
# Install n8code on a clean Linux server.
#
# A workspace host is a plain Docker server: dockerd (docker-ce 27.x) + CRIU,
# the n8code core directory shared with every workspace, and optional shared
# features chosen by the user:
#   display  the shared always-on desktop container (XFCE + KasmVNC)
#   android  the shared Redroid Android container and binder setup
#   sites    the Docker site runtime image and the shared edge router
#
# Every workspace is a plain Docker container (n8code-ws-*). User workspaces
# and their volumes are never touched by an update.
#
# The script is public so operators can review everything it changes. It is
# idempotent and `n8code update` re-runs it with --update.
set -euo pipefail

DEBIAN_FRONTEND=noninteractive
export DEBIAN_FRONTEND
export NEEDRESTART_MODE=l
export NEEDRESTART_SUSPEND=1

ENGINE_DIR="${N8CODE_ENGINE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SSH_USER="${N8CODE_SSH_USER:-n8code}"
SSH_PUBKEY_FILE="${N8CODE_SSH_PUBKEY_FILE:-}"
SSH_PUBKEY="${N8CODE_SSH_PUBKEY:-}"
ADMIN_CIDR="${N8CODE_ADMIN_CIDR:-}"
ENABLE_FAIL2BAN="${N8CODE_FAIL2BAN:-1}"
DOCKER_RUNTIME="${N8CODE_DOCKER_RUNTIME:-1}"
DISABLE_UFW="${N8CODE_DISABLE_UFW:-0}"
ASSUME_YES="${N8CODE_ASSUME_YES:-0}"
UPDATE="${N8CODE_UPDATE:-0}"
IMAGE_VERSION="${N8CODE_IMAGE_VERSION:-}"
ENGINE_VERSION=""
ENGINE_COMMIT="${N8CODE_ENGINE_COMMIT:-}"
CONTROL_PLANE="${N8CODE_CONTROL_PLANE:-https://api.n8code.com}"
CORE_ROOT="${N8CODE_CORE_ROOT:-/opt/n8code/core}"
SITE_EDGE_PORT="${N8CODE_SITE_EDGE_PORT:-8090}"
EDGE_CONTAINER="${N8CODE_EDGE_CONTAINER:-n8code-edge}"
EDGE_MODE="${N8CODE_EDGE_MODE:-auto}"
FEATURES="${N8CODE_FEATURES:-}"
FEATURES_SET=0
[ -n "${N8CODE_FEATURES+x}" ] && [ -n "${N8CODE_FEATURES}" ] && FEATURES_SET=1
BROWSERS="${N8CODE_BROWSERS:-}"
BROWSERS_SET=0
[ -n "${N8CODE_BROWSERS+x}" ] && [ -n "${N8CODE_BROWSERS}" ] && BROWSERS_SET=1
SWAP_GB="${N8CODE_SWAP_GB:-}"
SWAP_GB_SET=0
[ -n "${N8CODE_SWAP_GB+x}" ] && [ -n "${N8CODE_SWAP_GB}" ] && SWAP_GB_SET=1

# Extract a flat string field from version.json without requiring jq or git,
# which are not installed yet on a minimal host (they are installed later in
# the base-packages block).
version_json_field() {
  local key="$1" file="$ENGINE_DIR/version.json"
  [ -f "$file" ] || return 0
  sed -n 's/.*"'"$key"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$file" 2>/dev/null | head -1
}
ENGINE_VERSION="$(version_json_field version)"
if [ -z "$ENGINE_VERSION" ] && command -v git >/dev/null 2>&1; then
  ENGINE_VERSION="$(git -C "$ENGINE_DIR" rev-parse --short HEAD 2>/dev/null || true)"
fi
if [ -z "$ENGINE_COMMIT" ] && command -v git >/dev/null 2>&1; then
  ENGINE_COMMIT="$(git -C "$ENGINE_DIR" rev-parse HEAD 2>/dev/null || true)"
fi
if [ -z "${IMAGE_VERSION:-}" ]; then
  IMAGE_VERSION="$(version_json_field image)"
fi

UI_LIB="$ENGINE_DIR/scripts/n8code-ui.sh"
if [ -f "$UI_LIB" ]; then
  # shellcheck disable=SC1090
  . "$UI_LIB"
fi

log() { printf '\n\033[1;36m[n8code]\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[n8code]\033[0m %s\n' "$*" >&2; }
export N8CODE_UI_EVENTS="${N8CODE_UI_EVENTS:-}"
export N8CODE_LOG_FILE="${N8CODE_LOG_FILE:-}"

die() {
  printf '\n\033[1;31m[n8code]\033[0m %s\n' "$*" >&2
  if declare -F n8code_ui_error >/dev/null 2>&1; then
    n8code_ui_error "$*"
  fi
  exit 1
}

# Canonical feature list (sorted, deduplicated, known tokens only).
normalize_features() {
  local raw="$1" token out=""
  local IFS=', '
  for token in $raw; do
    case "$token" in
      sites|display|android) ;;
      none|"") continue ;;
      *) die "Unknown feature '${token}' (expected sites, display or android)" ;;
    esac
    case ",${out}," in
      *",${token},"*) ;;
      *) [ -n "$out" ] && out="${out},${token}" || out="$token" ;;
    esac
  done
  if [ -z "$out" ]; then
    return 0
  fi
  printf '%s' "$out" | tr ',' '\n' | LC_ALL=C sort -u | paste -sd, -
}

has_feature() {
  case ",${FEATURES}," in
    *",$1,"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Canonical browser list installed in the shared display container.
normalize_browsers() {
  local raw="$1" token out=""
  local IFS=', '
  for token in $raw; do
    case "$token" in
      firefox|chrome|edge|opera) ;;
      none|"") continue ;;
      *) die "Unknown browser '${token}' (expected firefox, chrome, edge or opera)" ;;
    esac
    case ",${out}," in
      *",${token},"*) ;;
      *) [ -n "$out" ] && out="${out},${token}" || out="$token" ;;
    esac
  done
  if [ -z "$out" ]; then
    return 0
  fi
  printf '%s' "$out" | tr ',' '\n' | LC_ALL=C sort -u | paste -sd, -
}

usage() {
  cat <<'EOF'
Usage: install-host.sh [options]

Options:
  --engine-dir PATH       Public engine checkout (default: script directory)
  --features LIST         Comma list of shared features to enable:
                          sites, display, android (default: none / preserved)
  --browsers LIST         Comma list of browsers to install in the shared
                          display container: firefox, chrome, edge, opera
                          (default: none / preserved; requires display)
  --swap-gb N             Shared host disk swap target in GiB (0 disables
                          n8code-managed swap; omitted keeps host.env or
                          defaults to half of RAM clamped to 2..8 GiB)
  --ssh-user NAME         App SSH user (default: n8code)
  --ssh-pubkey-file PATH  Public key for the app user
  --ssh-pubkey KEY        Public key text (alternative to --ssh-pubkey-file)
  --admin-cidr CIDR       Extra fail2ban ignoreip entry
  --skip-fail2ban         Do not install/configure fail2ban
  --no-docker-runtime     Do not install the host Docker workspace runtime
  --disable-ufw           Stop and disable ufw on the host (off by default)
  --update                Re-apply host configuration on an existing host
  --yes                   Non-interactive
  -h, --help              Show this help

Environment equivalents use the N8CODE_ prefix, e.g. N8CODE_FEATURES=sites,display.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --engine-dir) ENGINE_DIR="$2"; shift 2 ;;
    --features) FEATURES="$2"; FEATURES_SET=1; shift 2 ;;
    --features=*) FEATURES="${1#*=}"; FEATURES_SET=1; shift ;;
    --browsers) BROWSERS="$2"; BROWSERS_SET=1; shift 2 ;;
    --browsers=*) BROWSERS="${1#*=}"; BROWSERS_SET=1; shift ;;
    --with-sites) FEATURES="${FEATURES:+$FEATURES,}sites"; FEATURES_SET=1; shift ;;
    --with-display) FEATURES="${FEATURES:+$FEATURES,}display"; FEATURES_SET=1; shift ;;
    --with-android) FEATURES="${FEATURES:+$FEATURES,}android"; FEATURES_SET=1; shift ;;
    --swap-gb) SWAP_GB="$2"; SWAP_GB_SET=1; shift 2 ;;
    --swap-gb=*) SWAP_GB="${1#*=}"; SWAP_GB_SET=1; shift ;;
    --site-edge-port) SITE_EDGE_PORT="$2"; shift 2 ;;
    --edge-mode) EDGE_MODE="$2"; shift 2 ;;
    --edge-container) EDGE_CONTAINER="$2"; shift 2 ;;
    --control-plane) CONTROL_PLANE="$2"; shift 2 ;;
    --ssh-user) SSH_USER="$2"; shift 2 ;;
    --ssh-pubkey-file) SSH_PUBKEY_FILE="$2"; shift 2 ;;
    --ssh-pubkey) SSH_PUBKEY="$2"; shift 2 ;;
    --admin-cidr) ADMIN_CIDR="$2"; shift 2 ;;
    --skip-fail2ban) ENABLE_FAIL2BAN=0; shift ;;
    --no-docker-runtime) DOCKER_RUNTIME=0; shift ;;
    --disable-ufw) DISABLE_UFW=1; shift ;;
    --update) UPDATE=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --image-version) IMAGE_VERSION="$2"; shift 2 ;;
    --engine-commit) ENGINE_COMMIT="$2"; shift 2 ;;
    # Legacy no-op flags kept so an older `n8code update` can still hand off
    # to this installer during upgrades.
    --no-image|--no-forward-unit) shift ;;
    --image-name|--image-fingerprint|--image-sha256|--image-url|--image-file) shift 2 ;;
    --site-image-name|--site-profile|--profile|--pool|--pool-size|--pool-driver|--pool-path) shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

# The retired `api.sg/eu/us` aliases all forwarded to the single master API.
CONTROL_PLANE="${CONTROL_PLANE/https:\/\/api.sg.n8code.com/https:\/\/api.n8code.com}"
CONTROL_PLANE="${CONTROL_PLANE/https:\/\/api.eu.n8code.com/https:\/\/api.n8code.com}"
CONTROL_PLANE="${CONTROL_PLANE/https:\/\/api.us.n8code.com/https:\/\/api.n8code.com}"

[ "$(id -u)" -eq 0 ] || die "Run as root (sudo)."
# shellcheck disable=SC1091
. /etc/os-release

# On an update without an explicit feature list, preserve what the host
# already has. A host.env with N8CODE_FEATURES present (even an empty value for
# core-only hosts) is authoritative; only a pre-feature host.env without the
# key falls back to the legacy assumed set / container detection.
HOST_ENV_FILE="/etc/n8code/host.env"
if [ "$UPDATE" = "1" ] && [ "$FEATURES_SET" = "0" ]; then
  FEATURES_SAVED=0
  if [ -f "$HOST_ENV_FILE" ]; then
    if grep -q '^N8CODE_FEATURES=' "$HOST_ENV_FILE" 2>/dev/null; then
      FEATURES="$(grep -E '^N8CODE_FEATURES=' "$HOST_ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true)"
      FEATURES_SAVED=1
    elif grep -qE '^N8CODE_SITE_IMAGE=|^N8CODE_EDGE_MODE=' "$HOST_ENV_FILE" 2>/dev/null; then
      # Pre-feature hosts had display, Android and Sites installed.
      FEATURES="sites,display,android"
      FEATURES_SAVED=1
    fi
  fi
  if [ "$FEATURES_SAVED" = "0" ] && command -v docker >/dev/null 2>&1; then
    docker inspect n8code-display >/dev/null 2>&1 && FEATURES="${FEATURES:+$FEATURES,}display"
    docker inspect n8code-android-device >/dev/null 2>&1 && FEATURES="${FEATURES:+$FEATURES,}android"
  fi
fi
FEATURES="$(normalize_features "$FEATURES")"

# Preserve the saved browser selection when an update omits --browsers.
if [ "$UPDATE" = "1" ] && [ "$BROWSERS_SET" = "0" ]; then
  if [ -f "$HOST_ENV_FILE" ] && grep -q '^N8CODE_BROWSERS=' "$HOST_ENV_FILE" 2>/dev/null; then
    BROWSERS="$(grep -E '^N8CODE_BROWSERS=' "$HOST_ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true)"
  fi
fi
BROWSERS="$(normalize_browsers "$BROWSERS")"
# Browsers live in the shared display container; clearing display also clears
# the browser selection so a core-only update stays core-only.
if [ -n "$BROWSERS" ] && ! has_feature display; then
  BROWSERS=""
fi

# Preserve the saved swap target when an update omits --swap-gb.
if [ "$UPDATE" = "1" ] && [ "$SWAP_GB_SET" = "0" ] && [ -f "$HOST_ENV_FILE" ]; then
  if grep -q '^N8CODE_SWAP_GB=' "$HOST_ENV_FILE" 2>/dev/null; then
    SWAP_GB="$(grep -E '^N8CODE_SWAP_GB=' "$HOST_ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true)"
    SWAP_GB_SET=1
  fi
fi
if [ -n "$SWAP_GB" ] && ! [[ "$SWAP_GB" =~ ^[0-9]+$ ]]; then
  die "Invalid --swap-gb value '${SWAP_GB}' (use an integer number of GiB, 0 to disable)"
fi
IMAGE_VERSION="${IMAGE_VERSION:-$ENGINE_VERSION}"
