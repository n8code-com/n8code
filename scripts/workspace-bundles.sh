#!/usr/bin/env bash
# Install workspace bundles inside a running workspace.
#
#   sudo n8code-bundles git build node@26 python@3.15 desktop firefox
#
# Versioned bundles use `id@version` (for example `node@26`, `python@3.15`).
# Bundles without a version selector use their bare id (`firefox`, `chrome`).
#
# The golden image carries only the base runtime. Every bundle here is
# idempotent: a bundle that is already present at the requested version is
# verified and skipped, so the control plane can re-run the whole list on every
# start without touching a workspace that is already correct.
#
# The installed selections are recorded in /etc/n8code/bundles for status
# reporting and for the workspace profile (Firefox/Chrome marker checks).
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

is_installed() { grep -Fxq -- "$1" "$STATE_FILE" 2>/dev/null; }

# Keep only one selection per bundle base id. Removes the old bare id and any
# previous version token for that bundle before recording the new selection.
mark_installed() {
  local selection="$1" base="${1%%@*}"
  awk -v base="$base" -v sel="$selection" \
    '$0 != base && $0 != sel && index($0, base "@") != 1 { print }' \
    "$STATE_FILE" >"$STATE_FILE.tmp" 2>/dev/null || true
  printf '%s\n' "$selection" >>"$STATE_FILE.tmp"
  mv "$STATE_FILE.tmp" "$STATE_FILE"
}

unmark_installed() {
  local selection="$1" base="${1%%@*}"
  awk -v base="$base" -v sel="$selection" \
    '$0 != base && $0 != sel && index($0, base "@") != 1 { print }' \
    "$STATE_FILE" >"$STATE_FILE.tmp" 2>/dev/null || true
  mv "$STATE_FILE.tmp" "$STATE_FILE"
}

bundle_git() {
  if have git && have jq && have rg && have tmux && have ssh; then
    mark_installed git
    return 0
  fi
  log "installing git and base CLI"
  pkg git curl jq ripgrep fd-find tmux openssh-client zip unzip ca-certificates >/dev/null 2>&1 || return 1
  mark_installed git
}

bundle_build() {
  if have gcc && have make; then
    mark_installed build
    return 0
  fi
  log "installing build tools"
  pkg build-essential >/dev/null 2>&1 || return 1
  mark_installed build
}

# --- mise-managed language runtimes ---------------------------------------

ensure_mise() {
  if [ -x /home/dev/.local/bin/mise ]; then return 0; fi
  runuser -u dev -- env HOME=/home/dev bash -lc \
    'curl -fsSL https://mise.run | sh' >/dev/null 2>&1 || true
  [ -x /home/dev/.local/bin/mise ]
}

ensure_uv() {
  if [ -x /home/dev/.local/bin/uv ]; then return 0; fi
  runuser -u dev -- env HOME=/home/dev bash -lc \
    'curl -LsSf https://astral.sh/uv/install.sh | sh' >/dev/null 2>&1 || true
  [ -x /home/dev/.local/bin/uv ]
}

mise_current() {
  runuser -u dev -- env HOME=/home/dev bash -lc \
    "export PATH=\"/home/dev/.local/share/mise/shims:/home/dev/.local/bin:\$PATH\"; /home/dev/.local/bin/mise current '$1' 2>/dev/null" \
    | head -n1
}

version_matches() {
  local current="$1" wanted="$2"
  [ -n "$current" ] || return 1
  case "$current" in
    "$wanted" | "$wanted".*) return 0 ;;
    *) return 1 ;;
  esac
}

bundle_mise_tool() {
  local selection="$1" tool="$2" wanted="$3" current
  current="$(mise_current "$tool")"
  if is_installed "$selection" && version_matches "$current" "$wanted"; then
    return 0
  fi
  ensure_mise || { log "mise is not available for $tool"; return 1; }
  log "installing $tool $wanted"
  if ! runuser -u dev -- env HOME=/home/dev MISE_YES=1 bash -lc \
    "export PATH=\"/home/dev/.local/share/mise/shims:/home/dev/.local/bin:\$PATH\"; /home/dev/.local/bin/mise use -g '$tool@$wanted'" \
    >/dev/null 2>&1; then
    log "mise failed to install $tool@$wanted"
    return 1
  fi
  current="$(mise_current "$tool")"
  if ! version_matches "$current" "$wanted"; then
    log "$tool $wanted is not active (got ${current:-nothing})"
    return 1
  fi
  mark_installed "$selection"
}

bundle_node() {
  local selection="$1" version="$2"
  bundle_mise_tool "$selection" node "$version" || return 1
  if ! runuser -u dev -- env HOME=/home/dev bash -lc \
    'export PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"; command -v node >/dev/null 2>&1 && command -v pnpm >/dev/null 2>&1 && pnpm --version' \
    >/dev/null 2>&1; then
    log "installing pnpm for Node $version"
    runuser -u dev -- env HOME=/home/dev bash -lc \
      'export PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"; npm install -g pnpm' \
      >/dev/null 2>&1 || return 1
  fi
  mark_installed "$selection"
}

bundle_python() {
  local selection="$1" version="$2"
  bundle_mise_tool "$selection" python "$version" || return 1
  ensure_uv || log "warning: uv install failed; project setup retries it on demand"
  mark_installed "$selection"
}

bundle_java() {
  bundle_mise_tool "$1" java "$2"
}

bundle_go() {
  bundle_mise_tool "$1" go "$2"
}

bundle_rust() {
  bundle_mise_tool "$1" rust "$2"
}

bundle_dotnet() {
  bundle_mise_tool "$1" dotnet "$2"
}

# --- PHP (ondrej PPA supports multiple Ubuntu 24.04 PHP majors) -------------

php_current() {
  php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null
}

bundle_php() {
  local selection="$1" version="$2"
  if is_installed "$selection" && [ "$(php_current)" = "$version" ]; then
    return 0
  fi
  log "installing PHP $version and Composer"
  pkg software-properties-common >/dev/null 2>&1 || return 1
  if ! ls /etc/apt/sources.list.d/ondrej-*php* >/dev/null 2>&1; then
    LC_ALL=C.UTF-8 add-apt-repository -y ppa:ondrej/php >/dev/null 2>&1 || return 1
  fi
  apt-get update >/dev/null 2>&1 || true
  if ! pkg \
    "php${version}-cli" "php${version}-common" "php${version}-mbstring" \
    "php${version}-xml" "php${version}-curl" "php${version}-zip" \
    "php${version}-sqlite3" "php${version}-mysql" "php${version}-gd" \
    "php${version}-intl" "php${version}-bcmath" >/dev/null 2>&1; then
    log "could not install PHP $version packages"
    return 1
  fi
  update-alternatives --set php "/usr/bin/php${version}" >/dev/null 2>&1 || true
  if [ "$(php_current)" != "$version" ]; then
    log "PHP $version is not active (got $(php_current))"
    return 1
  fi
  if ! have composer; then
    curl -fsSL https://getcomposer.org/installer -o /tmp/composer-setup.php >/dev/null 2>&1 || return 1
    if ! php /tmp/composer-setup.php --install-dir=/usr/local/bin --filename=composer >/dev/null 2>&1; then
      rm -f /tmp/composer-setup.php
      return 1
    fi
    rm -f /tmp/composer-setup.php
  fi
  mark_installed "$selection"
}

bundle_docker() {
  if have docker && have criu; then
    mark_installed docker
    return 0
  fi
  log "installing Docker and CRIU"
  pkg docker.io criu >/dev/null 2>&1 || return 1
  systemctl enable docker >/dev/null 2>&1 || true
  systemctl start docker >/dev/null 2>&1 || true
  mark_installed docker
}

bundle_desktop() {
  if have Xvnc && have xfce4-session; then
    mark_installed desktop
    return 0
  fi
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
  if have firefox && [ -f /usr/share/applications/firefox.desktop ]; then
    mark_installed firefox
    return 0
  fi
  log "installing Firefox"
  # Mark first: the workspace profile installs the browser only when the id is
  # recorded, and it applies the policies and the xdg-open wrapper in the same
  # run. Unmark on failure so the next start retries.
  mark_installed firefox
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/packages.mozilla.org.asc ]; then
    curl -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg \
      -o /etc/apt/keyrings/packages.mozilla.org.asc >/dev/null 2>&1 \
      || { unmark_installed firefox; return 1; }
  fi
  printf 'deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main\n' \
    >/etc/apt/sources.list.d/mozilla.list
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

bundle_chrome() {
  if have google-chrome || have google-chrome-stable; then
    mark_installed chrome
    return 0
  fi
  log "installing Google Chrome"
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/google-chrome.gpg ]; then
    curl -fsSL https://dl.google.com/linux/linux_signing_key.pub \
      | gpg --dearmor --yes -o /etc/apt/keyrings/google-chrome.gpg >/dev/null 2>&1 \
      || { unmark_installed chrome; return 1; }
  fi
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main\n' \
    >/etc/apt/sources.list.d/google-chrome.list
  apt-get update >/dev/null 2>&1 || true
  if ! pkg google-chrome-stable >/dev/null 2>&1; then
    log "could not install Google Chrome"
    return 1
  fi
  if ! have google-chrome && ! have google-chrome-stable; then
    log "Google Chrome binary is missing after install"
    return 1
  fi
  mark_installed chrome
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
for selection in "$@"; do
  [ -n "$selection" ] || continue
  case "$selection" in " ") continue ;; esac
  base="${selection%%@*}"
  version="${selection#*@}"
  [ "$version" = "$selection" ] && version=""
  case "$base" in
    git) bundle_git || failed="$failed $selection" ;;
    build) bundle_build || failed="$failed $selection" ;;
    node) bundle_node "$selection" "${version:-26}" || failed="$failed $selection" ;;
    python) bundle_python "$selection" "${version:-3.15}" || failed="$failed $selection" ;;
    php) bundle_php "$selection" "${version:-8.6}" || failed="$failed $selection" ;;
    java) bundle_java "$selection" "${version:-27}" || failed="$failed $selection" ;;
    go) bundle_go "$selection" "${version:-1.27}" || failed="$failed $selection" ;;
    rust) bundle_rust "$selection" "${version:-1.100}" || failed="$failed $selection" ;;
    dotnet) bundle_dotnet "$selection" "${version:-11}" || failed="$failed $selection" ;;
    docker) bundle_docker || failed="$failed $selection" ;;
    desktop) bundle_desktop || failed="$failed $selection" ;;
    firefox) bundle_firefox || failed="$failed $selection" ;;
    chrome) bundle_chrome || failed="$failed $selection" ;;
    android) bundle_android || failed="$failed $selection" ;;
    *) log "unknown bundle: $selection" ;;
  esac
done

if [ -n "$failed" ]; then
  log "failed:$failed"
  exit 1
fi
log "installed: $(tr '\n' ',' <"$STATE_FILE" | sed 's/,$//')"
