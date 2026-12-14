#!/usr/bin/env bash
# Install workspace bundles inside a running workspace.
#
#   sudo n8code-bundles desktop firefox
#
# The golden image carries only the base runtime. Every bundle here is
# idempotent: a bundle that is already present is verified and skipped, so the
# control plane can re-run the whole list on every start without touching a
# workspace that is already correct.
#
# The installed ids are recorded in /etc/n8code/bundles for status reporting.
set -uo pipefail

LOG_PREFIX="[n8code-bundles]"
log() { printf '%s %s\n' "$LOG_PREFIX" "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }
pkg() { DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"; }

if [ "$(id -u)" -ne 0 ]; then
  echo "run as root" >&2
  exit 1
fi

STATE_DIR=/etc/n8code
STATE_FILE="$STATE_DIR/bundles"
mkdir -p "$STATE_DIR"
touch "$STATE_FILE"

is_installed() { grep -qx "$1" "$STATE_FILE" 2>/dev/null; }
mark_installed() { is_installed "$1" || echo "$1" >>"$STATE_FILE"; }
unmark_installed() {
  grep -vx "$1" "$STATE_FILE" >"$STATE_FILE.tmp" 2>/dev/null || true
  mv "$STATE_FILE.tmp" "$STATE_FILE" 2>/dev/null || true
}

bundle_git() {
  have git && have jq && have rg && have tmux && { mark_installed git; return 0; }
  log "installing git and base CLI"
  pkg git curl jq ripgrep fd-find tmux openssh-client zip unzip ca-certificates >/dev/null 2>&1 || return 1
  mark_installed git
}

bundle_node() {
  if have node && have pnpm; then mark_installed node; return 0; fi
  log "installing Node 22 and pnpm"
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null 2>&1 || return 1
  pkg nodejs >/dev/null 2>&1 || return 1
  npm install -g pnpm >/dev/null 2>&1 || return 1
  mark_installed node
}

bundle_python() {
  if have python3 && have pipx && [ -x /home/dev/.local/bin/uv ]; then mark_installed python; return 0; fi
  log "installing Python 3.12, uv and pipx"
  pkg python3 python3-venv python3-pip pipx >/dev/null 2>&1 || return 1
  runuser -u dev -- env HOME=/home/dev bash -lc 'curl -LsSf https://astral.sh/uv/install.sh | sh' >/dev/null 2>&1 || true
  mark_installed python
}

bundle_docker() {
  if have docker && have criu; then mark_installed docker; return 0; fi
  log "installing Docker and CRIU"
  pkg docker.io criu >/dev/null 2>&1 || return 1
  systemctl enable docker >/dev/null 2>&1 || true
  systemctl start docker >/dev/null 2>&1 || true
  mark_installed docker
}

bundle_build() {
  if have gcc && have make; then mark_installed build; return 0; fi
  log "installing build tools"
  pkg build-essential >/dev/null 2>&1 || return 1
  mark_installed build
}

bundle_desktop() {
  if have Xvnc && have xfce4-session; then mark_installed desktop; return 0; fi
  log "installing the XFCE desktop and KasmVNC"
  pkg xfce4 xfce4-terminal xterm dbus-x11 x11-xserver-utils x11-utils \
    fonts-dejavu fonts-liberation >/dev/null 2>&1 || return 1
  # KasmVNC is only in its GitHub release package.
  local deb=/tmp/kasmvncserver.deb
  curl -fL --retry 3 -o "$deb" \
    "https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb" \
    >/dev/null 2>&1 && apt-get install -y "$deb" >/dev/null 2>&1 || return 1
  rm -f "$deb"
  [ -x /usr/local/bin/n8code-session ] && {
    systemctl enable n8code-kasmvnc.service >/dev/null 2>&1 || true
  }
  mark_installed desktop
}

bundle_firefox() {
  if have firefox; then mark_installed firefox; return 0; fi
  log "installing Firefox"
  # Mark first: the workspace profile installs the browser only when the id is
  # recorded, and it applies the policies and the xdg-open wrapper in the same
  # run. Unmark on failure so the next start retries.
  mark_installed firefox
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/packages.mozilla.org.asc ]; then
    curl -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg       -o /etc/apt/keyrings/packages.mozilla.org.asc >/dev/null 2>&1       || { unmark_installed firefox; return 1; }
  fi
  printf 'deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main
'     >/etc/apt/sources.list.d/mozilla.list
  apt-get update >/dev/null 2>&1 || true
  if ! pkg firefox >/dev/null 2>&1; then
    unmark_installed firefox
    return 1
  fi
  if [ -x /usr/local/bin/n8code-workspace-profile ]; then
    /usr/local/bin/n8code-workspace-profile >/dev/null 2>&1 || true
  fi
  have firefox || { unmark_installed firefox; return 1; }
}

bundle_android() {
  if [ -d /opt/android-sdk ] && [ -d /home/dev/.android/avd ]; then
    mark_installed android
    return 0
  fi
  log "installing the Android SDK and AVD (this takes a while)"
  if [ -x /usr/local/bin/n8code-android-bake ]; then
    /usr/local/bin/n8code-android-bake >/dev/null 2>&1 || return 1
  else
    log "the Android bake script is not installed in this image"
    return 1
  fi
  mark_installed android
}

failed=""
for bundle in "$@"; do
  case "$bundle" in
    ""|" ") continue ;;
    git) bundle_git || failed="$failed $bundle" ;;
    node) bundle_node || failed="$failed $bundle" ;;
    python) bundle_python || failed="$failed $bundle" ;;
    docker) bundle_docker || failed="$failed $bundle" ;;
    build) bundle_build || failed="$failed $bundle" ;;
    desktop) bundle_desktop || failed="$failed $bundle" ;;
    firefox) bundle_firefox || failed="$failed $bundle" ;;
    android) bundle_android || failed="$failed $bundle" ;;
    *) log "unknown bundle: $bundle" ;;
  esac
done

if [ -n "$failed" ]; then
  log "failed:$failed"
  exit 1
fi
log "installed: $(tr '\n' ',' <"$STATE_FILE" | sed 's/,$//')"
