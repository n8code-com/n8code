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
# ---------------------------------------------------------------------------
# Distribution support
# ---------------------------------------------------------------------------
DISTRO_FAMILY=""
case "${ID:-}" in
  ubuntu|debian|linuxmint|pop) DISTRO_FAMILY=debian ;;
  fedora|rhel|centos|almalinux|rocky|ol) DISTRO_FAMILY=rhel ;;
  arch|manjaro) DISTRO_FAMILY=arch ;;
  *)
    case " ${ID_LIKE:-} " in
      *" ubuntu "*|*" debian "*) DISTRO_FAMILY=debian ;;
      *" fedora "*|*" rhel "*) DISTRO_FAMILY=rhel ;;
      *" arch "*) DISTRO_FAMILY=arch ;;
      *) die "Unsupported distribution '${ID:-unknown}'. Supported: Ubuntu, Debian, Fedora, CentOS Stream/Alma/Rocky and Arch." ;;
    esac
    ;;
esac
log "Installing n8code host on ${PRETTY_NAME:-Linux} ($(uname -r)): ${DISTRO_FAMILY} packages, features: ${FEATURES:-none}"

pkg_update() {
  case "$DISTRO_FAMILY" in
    debian)
      if declare -F n8code_apt_update >/dev/null 2>&1; then
        n8code_apt_update "Refreshing package lists" || return $?
      elif declare -F n8code_apt_get >/dev/null 2>&1; then
        n8code_apt_get update
      else
        apt-get -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT:-1800}" update
      fi
      ;;
    rhel) if command -v dnf >/dev/null 2>&1; then dnf -y makecache; else yum -y makecache; fi ;;
    arch) pacman -Sy --noconfirm ;;
  esac
}

pkg_install() {
  case "$DISTRO_FAMILY" in
    debian)
      if declare -F n8code_apt_install >/dev/null 2>&1; then
        n8code_apt_install "Installing packages" "$@"
      elif declare -F n8code_apt_get >/dev/null 2>&1; then
        n8code_apt_get install -y --no-install-recommends "$@"
      else
        DEBIAN_FRONTEND=noninteractive apt-get \
          -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT:-1800}" \
          install -y --no-install-recommends "$@"
      fi
      ;;
    rhel) if command -v dnf >/dev/null 2>&1; then dnf install -y "$@"; else yum install -y "$@"; fi ;;
    arch) pacman -S --noconfirm --needed "$@" ;;
  esac
}

pkg_exists() {
  case "$DISTRO_FAMILY" in
    debian) dpkg -s "$1" >/dev/null 2>&1 ;;
    rhel) rpm -q "$1" >/dev/null 2>&1 ;;
    arch) pacman -Q "$1" >/dev/null 2>&1 ;;
  esac
}

if [ -n "$SSH_PUBKEY_FILE" ]; then
  [ -r "$SSH_PUBKEY_FILE" ] || die "Cannot read $SSH_PUBKEY_FILE"
  # --ssh-pubkey-file may point at authorized_keys, which can hold several
  # keys. Taking only the first non-empty line keeps the installer from
  # collapsing the whole file into one giant invalid line (and appending it
  # back, doubling authorized_keys on every update).
  SSH_PUBKEY="$(awk 'NF { sub(/\r$/, ""); print; exit }' "$SSH_PUBKEY_FILE")"
fi
if [ -z "$SSH_PUBKEY" ] && [ -s "/home/${SSH_USER}/.ssh/authorized_keys" ]; then
  SSH_PUBKEY="$(head -1 "/home/${SSH_USER}/.ssh/authorized_keys")"
fi
if [ -z "$SSH_PUBKEY" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
  SUDO_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  if [ -n "$SUDO_HOME" ] && [ -s "$SUDO_HOME/.ssh/authorized_keys" ]; then
    SSH_PUBKEY="$(head -1 "$SUDO_HOME/.ssh/authorized_keys")"
  fi
fi
[ -n "$SSH_PUBKEY" ] || die "Provide --ssh-pubkey-file or --ssh-pubkey for the ${SSH_USER} user."

# Non-interactive runs detach stdin so package managers cannot block on a pipe.
if [ "$ASSUME_YES" = "1" ] || [ ! -t 0 ]; then
  exec </dev/null
fi

if [ "$ASSUME_YES" != "1" ]; then
  if [ "$UPDATE" = "1" ]; then
    warn "This will re-apply host services and the ${SSH_USER} user on this host."
  else
    warn "This will install Docker, n8code core and the selected features (${FEATURES:-none}), and modify SSH/fail2ban."
  fi
  read -r -p "Continue? [y/N] " answer
  case "$answer" in y|Y|yes|YES) ;; *) die "Aborted." ;; esac
fi
# ---------------------------------------------------------------------------
# Base packages
# ---------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step packages "Installing base packages"
fi
MIRROR_HELPER="$ENGINE_DIR/scripts/n8code-mirrors.sh"
MIRROR_CONFIGURED=0
if [ -f "$MIRROR_HELPER" ] && [ "$DISTRO_FAMILY" = "debian" ] && command -v curl >/dev/null 2>&1; then
  log "Probing Ubuntu apt mirrors for the fastest valid mirror"
  if bash "$MIRROR_HELPER" configure apt; then
    MIRROR_CONFIGURED=1
  else
    warn "apt mirror probing failed; keeping default mirrors"
    MIRROR_CONFIGURED=1
  fi
fi
pkg_update
case "$DISTRO_FAMILY" in
  debian)
    pkg_install ca-certificates curl git gnupg lsb-release jq python3-minimal \
      iptables iproute2 openssh-server fail2ban systemd
    ;;
  rhel)
    pkg_install ca-certificates curl git gnupg2 jq util-linux iptables iproute \
      openssh-server systemd \
      || die "Could not install the base packages. Enable the base and updates repositories first."
    if ! pkg_exists fail2ban; then
      dnf -y install epel-release >/dev/null 2>&1 || true
      pkg_install fail2ban >/dev/null 2>&1 \
        || warn "fail2ban is not available on this distribution; skipping the SSH jail."
    fi
    ;;
  arch)
    pkg_install ca-certificates curl git gnupg jq util-linux iptables iproute2 \
      openssh fail2ban systemd \
      || die "Could not install the base packages with pacman."
    ;;
esac
if [ "$MIRROR_CONFIGURED" = "0" ] && [ -f "$MIRROR_HELPER" ] && command -v curl >/dev/null 2>&1; then
  log "Probing Ubuntu apt mirrors for the fastest valid mirror"
  if ! bash "$MIRROR_HELPER" configure apt; then
    warn "apt mirror probing failed; keeping default mirrors"
  fi
fi

# N8code uses fail2ban only; firewalls are managed by the host operator.
if [ "$DISABLE_UFW" = "1" ]; then
  log "Disabling ufw by request (--disable-ufw)"
  systemctl disable --now ufw 2>/dev/null || true
elif command -v ufw >/dev/null 2>&1 && grep -q 'Status: active' <<<"$(ufw status 2>/dev/null)"; then
  warn "ufw is active. N8code does not change it; open the workspace container ports yourself or pass --disable-ufw."
fi
# ---------------------------------------------------------------------------
# Key-only app user
# ---------------------------------------------------------------------------
if ! id -u "$SSH_USER" >/dev/null 2>&1; then
  useradd -m -s /bin/bash "$SSH_USER"
fi
passwd -l "$SSH_USER" >/dev/null 2>&1 || true
SSH_HOME="$(getent passwd "$SSH_USER" | cut -d: -f6)"
[ -n "$SSH_HOME" ] || SSH_HOME="/home/${SSH_USER}"
if [ "$(getent passwd "$SSH_USER" | cut -d: -f7)" = "/usr/sbin/nologin" ]; then
  usermod -s /bin/bash "$SSH_USER"
fi
install -d -m 0700 -o "$SSH_USER" -g "$SSH_USER" "${SSH_HOME}/.ssh"
touch "${SSH_HOME}/.ssh/authorized_keys"
# authorized_keys on long-lived hosts can hold hundreds of keys (well over
# 100 KB, sometimes glued into one enormous line); passing a key as a grep
# argument fails with "Argument list too long". Match through a pattern file.
SSH_KEY_TMP="$(mktemp)"
printf '%s\n' "$SSH_PUBKEY" >"$SSH_KEY_TMP"
if ! grep -qxF -f "$SSH_KEY_TMP" "${SSH_HOME}/.ssh/authorized_keys"; then
  cat "$SSH_KEY_TMP" >> "${SSH_HOME}/.ssh/authorized_keys"
fi
if [ -s "/home/${SSH_USER}/.ssh/authorized_keys" ] && [ "${SSH_HOME}" != "/home/${SSH_USER}" ]; then
  while IFS= read -r old_key; do
    [ -n "$old_key" ] || continue
    printf '%s\n' "$old_key" >"$SSH_KEY_TMP"
    if ! grep -qxF -f "$SSH_KEY_TMP" "${SSH_HOME}/.ssh/authorized_keys"; then
      cat "$SSH_KEY_TMP" >> "${SSH_HOME}/.ssh/authorized_keys"
    fi
  done < "/home/${SSH_USER}/.ssh/authorized_keys"
fi
rm -f "$SSH_KEY_TMP"
chown "$SSH_USER:$SSH_USER" "${SSH_HOME}/.ssh/authorized_keys"
chmod 0600 "${SSH_HOME}/.ssh/authorized_keys"
if [ "$SSH_HOME" = "/home/${SSH_USER}" ]; then
  chmod 0755 "$SSH_HOME"
fi

# ---------------------------------------------------------------------------
# Docker workspace runtime (docker 27.x + CRIU on the host)
# ---------------------------------------------------------------------------
if [ "$DOCKER_RUNTIME" = "1" ]; then
  if declare -F n8code_ui_step >/dev/null 2>&1; then
    n8code_ui_step docker "Installing Docker 27.x + CRIU"
  fi
  DOCKER_SETUP="$ENGINE_DIR/scripts/docker-host-setup.sh"
  if [ -f "$DOCKER_SETUP" ]; then
    log "Installing the Docker workspace runtime (docker 27.x + CRIU)"
    if [ -n "$SWAP_GB" ]; then
      N8CODE_SSH_USER="$SSH_USER" N8CODE_SWAP_GB="$SWAP_GB" bash "$DOCKER_SETUP" \
        || die "The Docker workspace runtime could not be installed"
    else
      N8CODE_SSH_USER="$SSH_USER" bash "$DOCKER_SETUP" \
        || die "The Docker workspace runtime could not be installed"
    fi
  else
    warn "scripts/docker-host-setup.sh not found in the engine; skipping the Docker runtime"
  fi
  if has_feature android; then
    if declare -F n8code_ui_step >/dev/null 2>&1; then
      n8code_ui_step binder "Configuring Android binder"
    fi
    BINDER_SETUP="$ENGINE_DIR/scripts/n8code-android-binder.sh"
    if [ -f "$BINDER_SETUP" ]; then
      log "Configuring Android binder support for Redroid"
      if ! bash "$BINDER_SETUP"; then
        warn "Android binder setup failed; Redroid Android will be unavailable on this host until binderfs is available"
      fi
    else
      warn "scripts/n8code-android-binder.sh not found in the engine; skipping Android binder setup"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# n8code core directory mounted read-only into every workspace container.
# ---------------------------------------------------------------------------
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step core "Installing n8code core"
fi
CORE_SETUP="$ENGINE_DIR/scripts/n8code-core-setup.sh"
if [ -f "$CORE_SETUP" ]; then
  log "Installing the n8code core directory"
  N8CODE_ENGINE_DIR="$ENGINE_DIR" bash "$CORE_SETUP"
else
  warn "scripts/n8code-core-setup.sh not found in the engine; skipping n8code core setup"
fi

# ---------------------------------------------------------------------------
# Shared core containers and optional Sites runtime. Only the features chosen
# for this server are built/started; disabled shared containers are removed.
# User workspace containers (n8code-ws-*) are never touched here.
# ---------------------------------------------------------------------------
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step shared "Preparing shared features (${FEATURES:-none})"
fi
SHARED_CONTAINERS_SETUP="$ENGINE_DIR/scripts/n8code-shared-containers.sh"
if [ -f "$SHARED_CONTAINERS_SETUP" ]; then
  log "Ensuring selected shared n8code containers (${FEATURES:-none})"
  N8CODE_ENGINE_DIR="$ENGINE_DIR" N8CODE_FEATURES="$FEATURES" \
    N8CODE_BROWSERS="$BROWSERS" \
    N8CODE_SITE_EDGE_PORT="$SITE_EDGE_PORT" N8CODE_EDGE_MODE="$EDGE_MODE" \
    N8CODE_EDGE_CONTAINER="$EDGE_CONTAINER" \
    bash "$SHARED_CONTAINERS_SETUP" || warn "Shared n8code features could not be fully prepared; check Docker on this host"
else
  warn "scripts/n8code-shared-containers.sh not found in the engine; skipping shared core containers"
fi

# Root-owned checkpoint restore helper: Docker 27's checkpoint commit to
# containerd is racy and an orphaned blob blocks every retry.
if [ -f "$ENGINE_DIR/scripts/n8code-checkpoint-restore.sh" ]; then
  install -m 0755 "$ENGINE_DIR/scripts/n8code-checkpoint-restore.sh" /usr/local/bin/n8code-checkpoint-restore
  printf '%s\n' "${SSH_USER} ALL=(root) NOPASSWD: /usr/local/bin/n8code-checkpoint-restore" \
    > /etc/sudoers.d/n8code-checkpoint-restore
  chmod 0440 /etc/sudoers.d/n8code-checkpoint-restore
fi

# ---------------------------------------------------------------------------
# fail2ban: 3 failed SSH passwords per IP per 24h, ban for 24h
# ---------------------------------------------------------------------------
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step security "Configuring SSH protection"
fi
if [ "$ENABLE_FAIL2BAN" = "1" ] && command -v fail2ban-client >/dev/null 2>&1; then
  CLIENT_IP="${SSH_CLIENT:-}"
  CLIENT_IP="${CLIENT_IP%% *}"
  if [ -z "$CLIENT_IP" ]; then
    CLIENT_IP="$(who am i 2>/dev/null | sed -n 's/.*(\([0-9a-fA-F:.]*\)).*/\1/p' | head -1)"
  fi
  IGNOREIP="127.0.0.1/8 ::1"
  [ -n "$CLIENT_IP" ] && IGNOREIP="${IGNOREIP} ${CLIENT_IP}"
  [ -n "$ADMIN_CIDR" ] && IGNOREIP="${IGNOREIP} ${ADMIN_CIDR}"
  cat > /etc/fail2ban/jail.d/n8code-sshd.local <<EOF
[sshd]
enabled = true
backend = systemd
maxretry = 3
findtime = 24h
bantime = 24h
ignoreip = ${IGNOREIP}
EOF
  systemctl enable fail2ban
  systemctl restart fail2ban
  for _ in $(seq 1 20); do
    fail2ban-client status sshd >/dev/null 2>&1 && break
    sleep 0.5
  done
  fail2ban-client status sshd || warn "sshd jail is not active yet; check journalctl -u fail2ban"
fi

# ---------------------------------------------------------------------------
# Record host facts for operators and future scripts
# ---------------------------------------------------------------------------
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step finalize "Recording host configuration"
fi
install -d -m 0755 /etc/n8code
EDGE_MODE_ACTUAL="off"
if [ -f /etc/n8code/sites.env ]; then
  # shellcheck disable=SC1091
  . /etc/n8code/sites.env
  EDGE_MODE_ACTUAL="${N8CODE_EDGE_MODE:-off}"
  SITE_EDGE_PORT="${N8CODE_SITE_EDGE_PORT:-$SITE_EDGE_PORT}"
fi
DOCKER_VERSION=""
if command -v docker >/dev/null 2>&1; then
  DOCKER_VERSION="$(docker --version 2>/dev/null | sed -n 's/^Docker version \([^,]*\).*/\1/p' || true)"
fi
CORE_FINGERPRINT="$(readlink "$CORE_ROOT/current" 2>/dev/null || true)"
PREVIOUS_INSTALLED_AT=""
if [ -f /etc/n8code/host.env ]; then
  PREVIOUS_INSTALLED_AT="$(grep -E '^N8CODE_INSTALLED_AT=' /etc/n8code/host.env 2>/dev/null \
    | head -1 | cut -d= -f2- | tr -d "'\"")"
fi
[ -n "$PREVIOUS_INSTALLED_AT" ] || PREVIOUS_INSTALLED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SWAP_EFFECTIVE_GB="${SWAP_GB:-}"
SWAP_ZRAM="0"
if [ -f /etc/n8code/swap.env ]; then
  # shellcheck disable=SC1091
  . /etc/n8code/swap.env
  SWAP_EFFECTIVE_GB="${N8CODE_SWAP_GB:-$SWAP_EFFECTIVE_GB}"
  SWAP_ZRAM="${N8CODE_ZRAM:-0}"
fi
HOST_ENV_TMP="$(mktemp /etc/n8code/host.env.XXXXXX)"
host_env_line() { printf '%s=%q\n' "$1" "$2" >>"$HOST_ENV_TMP"; }
host_env_line N8CODE_SSH_USER "$SSH_USER"
host_env_line N8CODE_DOCKER_RUNTIME "$DOCKER_RUNTIME"
host_env_line N8CODE_DOCKER_VERSION "$DOCKER_VERSION"
host_env_line N8CODE_FEATURES "$FEATURES"
host_env_line N8CODE_BROWSERS "$BROWSERS"
host_env_line N8CODE_SWAP_GB "$SWAP_EFFECTIVE_GB"
host_env_line N8CODE_ZRAM "$SWAP_ZRAM"
host_env_line N8CODE_ENGINE_VERSION "$ENGINE_VERSION"
host_env_line N8CODE_ENGINE_COMMIT "$ENGINE_COMMIT"
host_env_line N8CODE_IMAGE_VERSION "$IMAGE_VERSION"
host_env_line N8CODE_IMAGE_PRESENT 0
host_env_line N8CODE_IMAGE_FINGERPRINT "$CORE_FINGERPRINT"
host_env_line N8CODE_IMAGE_SHA256 ""
host_env_line N8CODE_IMAGE_URL ""
host_env_line N8CODE_EDGE_CONTAINER "$EDGE_CONTAINER"
host_env_line N8CODE_EDGE_MODE "$EDGE_MODE_ACTUAL"
host_env_line N8CODE_SITE_EDGE_PORT "$SITE_EDGE_PORT"
host_env_line N8CODE_CONTROL_PLANE "$CONTROL_PLANE"
host_env_line N8CODE_ADMIN_CIDR "$ADMIN_CIDR"
host_env_line N8CODE_INSTALLER_URL "${N8CODE_INSTALLER_URL:-https://get.n8code.com/install-host.sh}"
host_env_line N8CODE_INSTALLED_AT "$PREVIOUS_INSTALLED_AT"
host_env_line N8CODE_UPDATED_AT "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
chmod 0644 "$HOST_ENV_TMP"
mv -f "$HOST_ENV_TMP" /etc/n8code/host.env

# Keep the CLI and the passwordless update rule in sync.
if [ -x "$ENGINE_DIR/n8code" ]; then
  install -m 0755 "$ENGINE_DIR/n8code" /usr/local/bin/n8code
else
  N8CODE_CLI_URL="${N8CODE_CLI_URL:-https://get.n8code.com/n8code}"
  if curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 20 \
    "$N8CODE_CLI_URL" -o /usr/local/bin/n8code.new 2>/dev/null; then
    install -m 0755 /usr/local/bin/n8code.new /usr/local/bin/n8code
    rm -f /usr/local/bin/n8code.new
  else
    warn "Could not fetch the n8code CLI from ${N8CODE_CLI_URL}; updates will install it on the next successful run."
  fi
fi
if [ -x /usr/local/bin/n8code ]; then
  if ! /usr/local/bin/n8code enable-updates --user "$SSH_USER"; then
    warn "Could not enable passwordless updates for ${SSH_USER}; run n8code enable-updates as root once."
  fi
fi
if [ -d /etc/cloud9 ] && [ -f /etc/n8code/host.env ]; then
  rm -rf /etc/cloud9
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
log "n8code host ready"
[ -n "$DOCKER_VERSION" ] && echo "Docker ${DOCKER_VERSION}"
[ -n "$FEATURES" ] && echo "Features: ${FEATURES}" || echo "Features: none"
[ -n "$BROWSERS" ] && echo "Browsers: ${BROWSERS}"
if [ -n "$SWAP_EFFECTIVE_GB" ]; then
  echo "Swap: ${SWAP_EFFECTIVE_GB} GiB shared host swap (zram: ${SWAP_ZRAM:-0})"
else
  echo "Swap: automatic (shared host swap)"
fi
if [ -n "$EDGE_MODE_ACTUAL" ] && [ "$EDGE_MODE_ACTUAL" != "off" ]; then
  echo "Sites edge: ${EDGE_MODE_ACTUAL} (${EDGE_CONTAINER})"
fi
[ "$ENABLE_FAIL2BAN" = "1" ] && fail2ban-client status sshd || true
getent passwd "$SSH_USER"
cat <<EOF

Next:
  Add this host in the n8code fleet dashboard:
    host=$(hostname -I | awk '{print $1}')
    ssh_user=${SSH_USER}

  Core release:
    readlink ${CORE_ROOT:-/opt/n8code/core}/current 2>/dev/null || echo "(not staged)"
EOF
