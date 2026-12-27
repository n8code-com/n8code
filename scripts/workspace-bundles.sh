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
# ---------------------------------------------------------------------------
# Shared workspace helpers (included in workspace-inplace.sh and
# workspace-bundles.sh by scripts/build-standalone.sh).
# ---------------------------------------------------------------------------

ensure_mise() {
  if [ -x /home/dev/.local/bin/mise ]; then
    return 0
  fi
  log "installing mise for the dev user"
  runuser -u dev -- env HOME=/home/dev SHELL=/bin/bash bash -lc \
    'curl --proto =https --tlsv1.2 -fsSL https://mise.run | sh' >/dev/null 2>&1 || true
  [ -x /home/dev/.local/bin/mise ]
}

ensure_uv() {
  if [ -x /home/dev/.local/bin/uv ]; then
    return 0
  fi
  log "installing uv for the dev user"
  runuser -u dev -- env HOME=/home/dev SHELL=/bin/bash bash -lc \
    'curl --proto =https --tlsv1.2 -fsSL https://astral.sh/uv/install.sh | sh' >/dev/null 2>&1 || true
  [ -x /home/dev/.local/bin/uv ]
}

# Plain `apt-get update` is expensive and the profile/bundles call it from
# several independent blocks. One successful refresh per run is enough; callers
# that add a new repository reset N8CODE_APT_UPDATED=0 first.
apt_update_once() {
  if [ "${N8CODE_APT_UPDATED:-0}" = "1" ]; then
    return 0
  fi
  apt-get update -qq >/dev/null 2>&1 || return 1
  N8CODE_APT_UPDATED=1
  return 0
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
# ensure_mise and ensure_uv come from src/shared/workspace-helpers.sh
# (included by scripts/build-standalone.sh).

version_matches() {
  local current="$1" wanted="$2"
  [ -n "$current" ] || return 1
  case "$current" in
    "$wanted" | "$wanted".*) return 0 ;;
    *) return 1 ;;
  esac
}

mise_current() {
  runuser -u dev -- env HOME=/home/dev TOOL="$1" SHELL=/bin/bash bash -lc \
    'if [ -d /opt/n8code/core/toolchains/mise ] && [ -x /opt/n8code/core/toolchains/bin/mise ]; then export MISE_DATA_DIR=/opt/n8code/core/toolchains/mise MISE_SHIMS_DIR=/home/dev/.local/share/mise/shims; MISE_BIN=/opt/n8code/core/toolchains/bin/mise; else MISE_BIN=/home/dev/.local/bin/mise; fi; export PATH="/opt/n8code/core/toolchains/bin:/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"; "$MISE_BIN" current "$TOOL" 2>/dev/null' \
    | head -n1
}

bundle_mise_tool() {
  local selection="$1" tool="$2" wanted="$3" current
  # Tool and version are interpolated into an inner bash command; only accept
  # plain version strings (no quotes, spaces or shell syntax).
  case "$wanted" in
    ""|*[!A-Za-z0-9._-]*) log "invalid version for ${tool}: ${wanted}"; return 1 ;;
  esac
  current="$(mise_current "$tool")"
  if is_installed "$selection" && version_matches "$current" "$wanted"; then
    return 0
  fi
  ensure_mise || { log "mise is not available for $tool"; return 1; }
  log "installing $tool $wanted"
  if ! runuser -u dev -- env HOME=/home/dev MISE_YES=1 TOOL="$tool" TOOL_VERSION="$wanted" SHELL=/bin/bash bash -lc \
    'if [ -d /opt/n8code/core/toolchains/mise ] && [ -x /opt/n8code/core/toolchains/bin/mise ]; then
       # Shared core/toolchains is read-only in workspaces: validate that the
       # host installed the version, update only the workspace global config,
       # and rebuild home shims without touching core.
       export MISE_DATA_DIR=/opt/n8code/core/toolchains/mise MISE_SHIMS_DIR=/home/dev/.local/share/mise/shims
       MISE_BIN=/opt/n8code/core/toolchains/bin/mise
       export PATH="/opt/n8code/core/toolchains/bin:/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"
       export MISE_TRUSTED_CONFIG_PATHS="$HOME/.config/mise"
       cd "$HOME" || exit 1
       "$MISE_BIN" install --dry-run-code "$TOOL@$TOOL_VERSION" >/dev/null 2>&1 || exit 1
       "$MISE_BIN" config set -g "tools.$TOOL" "$TOOL_VERSION" || exit 1
       "$MISE_BIN" reshim || exit 1
     else
       MISE_BIN=/home/dev/.local/bin/mise
       export PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"
       "$MISE_BIN" use -g "$TOOL@$TOOL_VERSION"
     fi' \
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
    'if [ -d /opt/n8code/core/toolchains/mise ] && [ -x /opt/n8code/core/toolchains/bin/mise ]; then export MISE_DATA_DIR=/opt/n8code/core/toolchains/mise MISE_SHIMS_DIR=/home/dev/.local/share/mise/shims; fi; export PATH="/opt/n8code/core/toolchains/bin:/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"; command -v node >/dev/null 2>&1 && command -v pnpm >/dev/null 2>&1 && pnpm --version' \
    >/dev/null 2>&1; then
    log "installing pnpm for Node $version"
    runuser -u dev -- env HOME=/home/dev bash -lc \
      'if [ -d /opt/n8code/core/toolchains/mise ] && [ -x /opt/n8code/core/toolchains/bin/mise ]; then export MISE_DATA_DIR=/opt/n8code/core/toolchains/mise MISE_SHIMS_DIR=/home/dev/.local/share/mise/shims; fi; export PATH="/opt/n8code/core/toolchains/bin:/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"; npm install -g pnpm' \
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

# --- uninstallers (exact inverses of the installers above) -----------------

uninstall_build() {
  local selection="$1"
  log "removing build tools"
  purge_packages build-essential gcc g++ make || return 1
  ! have gcc && ! have make
}

uninstall_mise_tool() {
  local selection="$1" tool="$2" version="$3" target
  case "$version" in
    ""|*[!A-Za-z0-9._-]*) target="$(mise_current "$tool")" ;;
    *) target="$version" ;;
  esac
  log "removing $tool${target:+ $target}"
  [ -n "$target" ] || return 0
  if [ -d /opt/n8code/core/toolchains/mise ] && [ -x /opt/n8code/core/toolchains/bin/mise ]; then
    # Shared core toolchains are cached on the host for every workspace;
    # uninstalling a bundle only removes this workspace's mise selection.
    # Edit the home global config and rebuild home shims only; never write to
    # the read-only shared core store.
    runuser -u dev -- env HOME=/home/dev TOOL="$tool" SHELL=/bin/bash bash -lc \
      'export MISE_DATA_DIR=/opt/n8code/core/toolchains/mise MISE_SHIMS_DIR=/home/dev/.local/share/mise/shims; export PATH="/opt/n8code/core/toolchains/bin:/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"; export MISE_TRUSTED_CONFIG_PATHS="$HOME/.config/mise"; MISE_BIN=/opt/n8code/core/toolchains/bin/mise; cd "$HOME" || exit 0; "$MISE_BIN" config unset -g "tools.$TOOL" >/dev/null 2>&1 || true; "$MISE_BIN" reshim >/dev/null 2>&1 || true' \
      >/dev/null 2>&1 || true
    return 0
  fi
  if [ -x /home/dev/.local/bin/mise ]; then
    runuser -u dev -- env HOME=/home/dev TOOL="$tool" TOOL_VERSION="$target" SHELL=/bin/bash bash -lc \
      'export PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"; mise use -g --remove "$TOOL" >/dev/null 2>&1 || true; mise uninstall -y "$TOOL@$TOOL_VERSION" >/dev/null 2>&1 || true' \
      >/dev/null 2>&1 || true
  fi
  # Fallback when mise could not uninstall (e.g. broken shim): delete the
  # recorded install dir directly so the runtime really is gone.
  if [ -d "/home/dev/.local/share/mise/installs/$tool/$target" ]; then
    rm -rf "/home/dev/.local/share/mise/installs/$tool/$target"
  fi
  [ ! -d "/home/dev/.local/share/mise/installs/$tool/$target" ]
}

uninstall_node() {
  # pnpm lives in the Node prefix, so it goes with the mise uninstall.
  uninstall_mise_tool "$1" node "$2"
}

uninstall_python() {
  uninstall_mise_tool "$1" python "$2" || return 1
  # uv was installed by the python bundle (ensure_uv); remove it with it.
  rm -f /home/dev/.local/bin/uv
}

uninstall_java() {
  uninstall_mise_tool "$1" java "$2"
}

uninstall_go() {
  uninstall_mise_tool "$1" go "$2"
}

uninstall_rust() {
  uninstall_mise_tool "$1" rust "$2"
}

uninstall_dotnet() {
  uninstall_mise_tool "$1" dotnet "$2"
}
# --- Server-level shared toolchains -----------------------------------------
#
# The control plane installs the server's selected language runtimes into
# /opt/n8code/core/toolchains and writes the manifest
# /opt/n8code/core/toolchains/server-toolchains (`tool@version` lines).
# Workspaces never write to read-only core: this only updates the dev user's
# mise global config/shims (and PHP wrapper links) to expose the server's
# toolchains in every workspace.

SERVER_TOOLCHAIN_MANIFEST=/opt/n8code/core/toolchains/server-toolchains
SERVER_TOOLCHAIN_STATE=/etc/n8code/server-toolchains

server_toolchain_mise() {
  local tool="$1" version="$2" action="$3"
  runuser -u dev -- env HOME=/home/dev MISE_TOOL="$tool" MISE_VERSION="$version" MISE_ACTION="$action" SHELL=/bin/bash bash -lc '
    if [ -d /opt/n8code/core/toolchains/mise ] && [ -x /opt/n8code/core/toolchains/bin/mise ]; then
      export MISE_DATA_DIR=/opt/n8code/core/toolchains/mise
      export MISE_SHIMS_DIR=/home/dev/.local/share/mise/shims
      export PATH="/opt/n8code/core/toolchains/bin:/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"
      export MISE_TRUSTED_CONFIG_PATHS="$HOME/.config/mise"
      cd "$HOME" || exit 0
      if [ "$MISE_ACTION" = "unset" ]; then
        mise config unset -g "tools.$MISE_TOOL" >/dev/null 2>&1 || true
        mise reshim >/dev/null 2>&1 || true
        exit 0
      fi
      mise config set -g "tools.$MISE_TOOL" "$MISE_VERSION" >/dev/null 2>&1 || exit 1
      mise reshim >/dev/null 2>&1 || true
    fi
  ' >/dev/null 2>&1
}

server_toolchain_clear_php() {
  local link target
  for link in /usr/local/bin/php /usr/local/bin/php[0-9]*; do
    [ -L "$link" ] || continue
    target="$(readlink "$link" 2>/dev/null || true)"
    case "$target" in
      /opt/n8code/core/toolchains/php/*) rm -f "$link" ;;
    esac
  done
  if [ -f /usr/local/bin/composer ] \
    && grep -q '/opt/n8code/core/toolchains/php/composer/composer.phar' \
      /usr/local/bin/composer 2>/dev/null; then
    rm -f /usr/local/bin/composer
  fi
}

server_toolchain_set_php() {
  local version="$1"
  if [ ! -x "/opt/n8code/core/toolchains/php/${version}/bin/php" ] \
    || [ ! -f "/opt/n8code/core/toolchains/php/${version}/bin/php-real" ]; then
    log "server PHP ${version} is missing from n8code core"
    return 1
  fi
  if [ ! -s /opt/n8code/core/toolchains/php/composer/composer.phar ]; then
    log "shared Composer is missing from n8code core"
    return 1
  fi
  server_toolchain_clear_php
  ln -sf "/opt/n8code/core/toolchains/php/${version}/bin/php" /usr/local/bin/php
  ln -sf "/opt/n8code/core/toolchains/php/${version}/bin/php" "/usr/local/bin/php${version}"
  cat > /usr/local/bin/composer <<'N8CODE_COMPOSER'
#!/bin/sh
exec /usr/local/bin/php /opt/n8code/core/toolchains/php/composer/composer.phar "$@"
N8CODE_COMPOSER
  chmod 0755 /usr/local/bin/composer
}

sync_server_toolchains() {
  local manifest="$SERVER_TOOLCHAIN_MANIFEST" state="$SERVER_TOOLCHAIN_STATE"
  local selection tool version
  [ -d /opt/n8code/core/toolchains ] || return 0
  [ -f "$manifest" ] || return 0
  mkdir -p /etc/n8code
  touch "$state"

  # Unset tools that were previously managed by the server and are no longer
  # selected. Project-local mise configs still override the global defaults.
  while IFS= read -r selection; do
    [ -n "$selection" ] || continue
    tool="${selection%%@*}"
    grep -q "^${tool}@" "$manifest" 2>/dev/null && continue
    case "$tool" in
      node|python|java|go|rust|dotnet)
        server_toolchain_mise "$tool" "" unset || true
        ;;
      php)
        server_toolchain_clear_php
        ;;
    esac
  done < "$state"

  while IFS= read -r selection; do
    [ -n "$selection" ] || continue
    tool="${selection%%@*}"
    version="${selection#*@}"
    [ "$version" = "$selection" ] && version=""
    case "$tool" in
      php)
        server_toolchain_set_php "$version" || true
        ;;
      node|python|java|go|rust|dotnet)
        if [ -z "$version" ] \
          || ! ls -d "/opt/n8code/core/toolchains/mise/installs/${tool}/${version}" \
            "/opt/n8code/core/toolchains/mise/installs/${tool}/${version}".* \
            >/dev/null 2>&1; then
          log "server toolchain ${tool}@${version:-unknown} is missing from n8code core"
          continue
        fi
        server_toolchain_mise "$tool" "$version" set \
          || log "could not activate ${tool}@${version} in this workspace"
        ;;
    esac
  done < "$manifest"

  cp "$manifest" "$state"
  log "server toolchains synced: $(tr '\n' ',' <"$manifest" | sed 's/,$//')"
}
# --- PHP (shared core toolchains; legacy apt fallback) ---------------------
#
# On Docker hosts the control plane installs the selected PHP major.minor and
# the shared Composer phar into /opt/n8code/core/toolchains/php on the host
# (read-only inside the workspace). The workspace only records the selection:
# /usr/local/bin/php points at the shared core wrapper and /usr/local/bin/composer
# runs the shared phar with that PHP. No PHP package is installed into the
# workspace rootfs on this path.
#
# Older workspace images without n8code core keep the ondrej apt fallback below.

php_packages() {
  local version="$1"
  printf '%s\n' \
    "php${version}-cli" "php${version}-common" "php${version}-mbstring" \
    "php${version}-xml" "php${version}-curl" "php${version}-zip" \
    "php${version}-sqlite3" "php${version}-mysql" "php${version}-gd" \
    "php${version}-intl" "php${version}-bcmath"
}

php_current() {
  php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null
}

php_shared_version() {
  local version="$1"
  [ -x "/opt/n8code/core/toolchains/php/${version}/bin/php" ] \
    && [ -f "/opt/n8code/core/toolchains/php/${version}/bin/php-real" ]
}

bundle_php() {
  local selection="$1" version="$2" old old_target
  case "$version" in
    ""|*[!0-9.]*|*..*) log "invalid PHP version: ${version}"; return 1 ;;
  esac
  if php_shared_version "$version"; then
    if is_installed "$selection" && [ "$(php_current)" = "$version" ] \
      && [ -x /usr/local/bin/composer ]; then
      return 0
    fi
    log "selecting shared PHP $version and Composer"
    if [ ! -s /opt/n8code/core/toolchains/php/composer/composer.phar ]; then
      log "shared Composer is missing from n8code core"
      return 1
    fi
    # Drop earlier shared PHP wrapper links (version switch) but leave any
    # unrelated /usr/local/bin/php* file alone.
    for old in /usr/local/bin/php /usr/local/bin/php[0-9]*; do
      [ -L "$old" ] || continue
      old_target="$(readlink "$old" 2>/dev/null || true)"
      case "$old_target" in
        /opt/n8code/core/toolchains/php/*) rm -f "$old" ;;
      esac
    done
    ln -sf "/opt/n8code/core/toolchains/php/${version}/bin/php" /usr/local/bin/php
    ln -sf "/opt/n8code/core/toolchains/php/${version}/bin/php" "/usr/local/bin/php${version}"
    cat > /usr/local/bin/composer <<'N8CODE_COMPOSER'
#!/bin/sh
exec /usr/local/bin/php /opt/n8code/core/toolchains/php/composer/composer.phar "$@"
N8CODE_COMPOSER
    chmod 0755 /usr/local/bin/composer
    if [ "$(php_current)" != "$version" ]; then
      log "PHP $version is not active (got $(php_current))"
      return 1
    fi
    if ! runuser -u dev -- env HOME=/home/dev PATH="/usr/local/bin:/usr/bin:/bin" \
      composer --version >/dev/null 2>&1; then
      log "Composer is not runnable with shared PHP $version"
      return 1
    fi
    mark_installed "$selection"
    return 0
  fi

  # Legacy fallback for older images without n8code core.
  if is_installed "$selection" && [ "$(php_current)" = "$version" ]; then
    return 0
  fi
  log "installing PHP $version and Composer"
  pkg software-properties-common >/dev/null 2>&1 || return 1
  if ! ls /etc/apt/sources.list.d/ondrej-*php* >/dev/null 2>&1; then
    LC_ALL=C.UTF-8 add-apt-repository -y ppa:ondrej/php >/dev/null 2>&1 || return 1
  fi
  N8CODE_APT_UPDATED=0
  apt_update_once || true
  local packages=()
  while IFS= read -r package; do packages+=("$package"); done < <(php_packages "$version")
  if ! pkg "${packages[@]}" >/dev/null 2>&1; then
    log "could not install PHP $version packages"
    return 1
  fi
  update-alternatives --set php "/usr/bin/php${version}" >/dev/null 2>&1 || true
  if [ "$(php_current)" != "$version" ]; then
    log "PHP $version is not active (got $(php_current))"
    return 1
  fi
  if ! have composer; then
    local installer expected actual
    installer="$(mktemp "${TMPDIR:-/tmp}/composer-setup.XXXXXX.php")"
    expected="$(curl --proto '=https' --tlsv1.2 -fsSL https://composer.github.io/installer.sig 2>/dev/null || true)"
    if ! curl --proto '=https' --tlsv1.2 -fsSL https://getcomposer.org/installer -o "$installer" >/dev/null 2>&1; then
      rm -f "$installer"
      return 1
    fi
    # shellcheck disable=SC2016 # $argv is a PHP variable, not shell expansion.
    actual="$(php -r 'echo hash_file("sha384", $argv[1]);' -- "$installer" 2>/dev/null || true)"
    if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
      log "Composer installer checksum verification failed"
      rm -f "$installer"
      return 1
    fi
    if ! php "$installer" --install-dir=/usr/local/bin --filename=composer >/dev/null 2>&1; then
      rm -f "$installer"
      return 1
    fi
    rm -f "$installer"
  fi
  mark_installed "$selection"
}

uninstall_php() {
  local selection="$1" version="$2" link target had_shared=0 legacy=0
  case "$version" in
    ""|*[!0-9.]*|*..*) version="$(php_current)" ;;
  esac
  case "$version" in
    ""|*[!0-9.]*|*..*) log "invalid PHP version to remove: ${version:-none}"; return 1 ;;
  esac
  log "removing PHP $version and Composer"

  # Shared core selection: remove only this workspace's wrapper links.
  for link in /usr/local/bin/php "/usr/local/bin/php${version}"; do
    [ -L "$link" ] || continue
    target="$(readlink "$link" 2>/dev/null || true)"
    case "$target" in
      /opt/n8code/core/toolchains/php/*)
        rm -f "$link"
        had_shared=1
        ;;
    esac
  done
  if [ -f /usr/local/bin/composer ] \
    && grep -q '/opt/n8code/core/toolchains/php/composer/composer.phar' \
      /usr/local/bin/composer 2>/dev/null; then
    rm -f /usr/local/bin/composer
    had_shared=1
  fi

  # Legacy rootfs packages may still exist on old workspaces.
  if grep -q "install ok installed" <<< "$(dpkg-query -W -f='${Status}' "php${version}-cli" 2>/dev/null)"; then
    legacy=1
    update-alternatives --remove php "/usr/bin/php${version}" >/dev/null 2>&1 || true
    local packages=()
    while IFS= read -r package; do packages+=("$package"); done < <(php_packages "$version")
    purge_packages "${packages[@]}" || return 1
    rm -f /usr/local/bin/composer
  fi

  if [ "$had_shared" = "1" ] && [ "$legacy" = "0" ]; then
    return 0
  fi
  [ ! -e "/usr/bin/php${version}" ] && [ ! -e /usr/local/bin/php ]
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

# Service bundles only pull the image once on this server. Each workspace
# still runs its own private service container (own volume, own port) from the
# pulled image, so teammates cannot reach another workspace's data or port.
bundle_service() {
  local selection="$1" base="$2" version="$3" image=""
  case "$version" in
    ""|*[!A-Za-z0-9._-]*) log "invalid service version: ${version}"; return 1 ;;
  esac
  case "$base" in
    postgres) image="postgres:${version:-16}-alpine" ;;
    mysql) image="mysql:${version:-8.4}" ;;
    mongo) image="mongo:${version:-8}" ;;
    redis) image="redis:${version:-8}-alpine" ;;
    minio) image="minio/minio:latest" ;;
    *) log "unknown service bundle: $base"; return 1 ;;
  esac
  bundle_docker || return 1
  if is_installed "$selection" && docker image inspect "$image" >/dev/null 2>&1; then
    return 0
  fi
  log "pulling $image"
  docker pull "$image" >/dev/null 2>&1 || return 1
  mark_installed "$selection"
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
  local deb
  deb="$(mktemp "${TMPDIR:-/tmp}/kasmvncserver.XXXXXX.deb")"
  if ! curl --proto '=https' --tlsv1.2 -fL --retry 3 -o "$deb" \
    "https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb" \
    >/dev/null 2>&1 || ! apt-get install -y "$deb" >/dev/null 2>&1; then
    rm -f "$deb"
    return 1
  fi
  rm -f "$deb"
  [ -x /usr/local/bin/n8code-session ] && {
    systemctl enable n8code-kasmvnc.service >/dev/null 2>&1 || true
  }
  mark_installed desktop
}

uninstall_docker() {
  local selection="$1"
  log "removing Docker and CRIU"
  systemctl disable --now docker >/dev/null 2>&1 || true
  # /var/lib/docker (images/data) is deliberately left behind so a later
  # re-selection does not lose project containers' writable layers.
  purge_packages docker.io criu docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin || return 1
  ! have docker
}

uninstall_service() {
  local selection="$1" base="$2" version="$3" image=""
  case "$version" in
    ""|*[!A-Za-z0-9._-]*) log "invalid service version: ${version}"; return 1 ;;
  esac
  case "$base" in
    postgres) image="postgres:${version:-16}-alpine" ;;
    mysql) image="mysql:${version:-8.4}" ;;
    mongo) image="mongo:${version:-8}" ;;
    redis) image="redis:${version:-8}-alpine" ;;
    minio) image="minio/minio:latest" ;;
    *) log "unknown service bundle: $base"; return 1 ;;
  esac
  log "removing service image $image (data volumes are untouched)"
  if have docker && docker image inspect "$image" >/dev/null 2>&1; then
    # Best effort: an image still used by a project container must stay.
    docker rmi "$image" >/dev/null 2>&1 \
      || log "warning: $image is still in use by a container and was left in place"
  fi
  return 0
}

uninstall_desktop() {
  local selection="$1"
  log "removing the XFCE desktop and KasmVNC"
  systemctl disable --now n8code-kasmvnc.service >/dev/null 2>&1 || true
  # Generic fonts installed alongside stay: other apps use them too.
  purge_packages xfce4 xfce4-session xfce4-terminal xterm dbus-x11 \
    x11-xserver-utils x11-utils kasmvncserver || return 1
  ! have xfce4-session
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
    curl --proto '=https' --tlsv1.2 -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg \
      -o /etc/apt/keyrings/packages.mozilla.org.asc >/dev/null 2>&1 \
      || { unmark_installed firefox; return 1; }
  fi
  printf 'deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main\n' \
    >/etc/apt/sources.list.d/mozilla.list
  cat > /etc/apt/preferences.d/mozilla <<'MOZILLA_PIN'
Package: *
Pin: origin packages.mozilla.org
Pin-Priority: 1000
MOZILLA_PIN
  # Ubuntu's firefox deb is a snap transition package; remove it first so the
  # Mozilla deb can take over, and allow the epoch downgrade.
  if command -v snap >/dev/null 2>&1 && snap list firefox >/dev/null 2>&1; then
    snap remove --terminate firefox >/dev/null 2>&1 || true
  fi
  case "$(dpkg-query -W -f='${Version}' firefox 2>/dev/null || true)" in
    1:*snap*) apt-get purge -y firefox >/dev/null 2>&1 || true ;;
  esac
  N8CODE_APT_UPDATED=0
  apt_update_once || true
  if ! apt-get install -y --no-install-recommends --allow-downgrades firefox >/dev/null 2>&1; then
    unmark_installed firefox
    return 1
  fi
  if [ -x /usr/local/bin/n8code-workspace-profile ]; then
    # --force so the browser policies and the xdg-open wrapper are applied even
    # when the profile version marker already matches.
    /usr/local/bin/n8code-workspace-profile --force >/dev/null 2>&1 || true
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
    curl --proto '=https' --tlsv1.2 -fsSL https://dl.google.com/linux/linux_signing_key.pub \
      | gpg --dearmor --yes -o /etc/apt/keyrings/google-chrome.gpg >/dev/null 2>&1 \
      || { unmark_installed chrome; return 1; }
  fi
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main\n' \
    >/etc/apt/sources.list.d/google-chrome.list
  N8CODE_APT_UPDATED=0
  apt_update_once || true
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

bundle_edge() {
  if have microsoft-edge; then
    mark_installed edge
    return 0
  fi
  log "installing Microsoft Edge"
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/microsoft-edge.gpg ]; then
    curl --proto '=https' --tlsv1.2 -fsSL https://packages.microsoft.com/keys/microsoft.asc \
      | gpg --dearmor --yes -o /etc/apt/keyrings/microsoft-edge.gpg >/dev/null 2>&1 \
      || { unmark_installed edge; return 1; }
  fi
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/microsoft-edge.gpg] https://packages.microsoft.com/repos/edge stable main\n' \
    >/etc/apt/sources.list.d/microsoft-edge.list
  N8CODE_APT_UPDATED=0
  apt_update_once || true
  if ! pkg microsoft-edge-stable >/dev/null 2>&1; then
    log "could not install Microsoft Edge"
    return 1
  fi
  if ! have microsoft-edge; then
    log "Microsoft Edge binary is missing after install"
    return 1
  fi
  mark_installed edge
}

bundle_opera() {
  if have opera; then
    mark_installed opera
    return 0
  fi
  log "installing Opera"
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/opera.gpg ]; then
    curl --proto '=https' --tlsv1.2 -fsSL https://deb.opera.com/archive.key \
      | gpg --dearmor --yes -o /etc/apt/keyrings/opera.gpg >/dev/null 2>&1 \
      || { unmark_installed opera; return 1; }
  fi
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/opera.gpg] https://deb.opera.com/opera-stable/ stable non-free\n' \
    >/etc/apt/sources.list.d/opera-stable.list
  N8CODE_APT_UPDATED=0
  apt_update_once || true
  if ! pkg opera-stable >/dev/null 2>&1; then
    log "could not install Opera"
    return 1
  fi
  if ! have opera; then
    log "Opera binary is missing after install"
    return 1
  fi
  mark_installed opera
}

bundle_android() {
  local selection="${1:-android}"
  local version="${2:-15}"
  if is_installed "$selection" && [ -d /opt/android-sdk ] && [ -d /home/dev/.android/avd ]; then
    return 0
  fi
  log "installing Android ${version} (Redroid package)"
  if [ -x /usr/local/bin/n8code-android-bake ]; then
    /usr/local/bin/n8code-android-bake >/dev/null 2>&1 || return 1
  else
    log "the Android bake script is not installed in this image"
    return 1
  fi
  mark_installed "$selection"
}

bundle_browser_scrcpy() {
  local selection="${1:-browser-scrcpy}"
  if is_installed "$selection"; then
    return 0
  fi
  log "installing browser-scrcpy viewer package"
  bundle_docker || return 1
  if ! docker image inspect ghcr.io/edoardopauletto/ws-scrcpy-plus:latest >/dev/null 2>&1; then
    docker pull ghcr.io/edoardopauletto/ws-scrcpy-plus:latest >/dev/null 2>&1 || return 1
  fi
  mark_installed "$selection"
}

uninstall_browser_scrcpy() {
  local selection="$1"
  log "removing browser-scrcpy viewer package"
  docker rm -f n8code-android-browser-scrcpy >/dev/null 2>&1 || true
  return 0
}

uninstall_firefox() {
  local selection="$1"
  log "removing Firefox"
  purge_packages firefox || return 1
  rm -f /etc/apt/sources.list.d/mozilla.list \
    /etc/apt/preferences.d/mozilla \
    /etc/apt/keyrings/packages.mozilla.org.asc
  ! have firefox
}

uninstall_chrome() {
  local selection="$1"
  log "removing Google Chrome"
  purge_packages google-chrome-stable || return 1
  rm -f /etc/apt/sources.list.d/google-chrome.list \
    /etc/apt/keyrings/google-chrome.gpg
  ! have google-chrome && ! have google-chrome-stable
}

uninstall_edge() {
  local selection="$1"
  log "removing Microsoft Edge"
  purge_packages microsoft-edge-stable || return 1
  rm -f /etc/apt/sources.list.d/microsoft-edge.list \
    /etc/apt/keyrings/microsoft-edge.gpg
  ! have microsoft-edge
}

uninstall_opera() {
  local selection="$1"
  log "removing Opera"
  purge_packages opera-stable || return 1
  rm -f /etc/apt/sources.list.d/opera-stable.list \
    /etc/apt/keyrings/opera.gpg
  ! have opera
}

uninstall_android() {
  local selection="$1"
  log "removing the Android SDK and AVD"
  rm -rf /opt/android-sdk /home/dev/.android/avd
  [ ! -d /opt/android-sdk ] && [ ! -d /home/dev/.android/avd ]
}

failed=""

if [ "${1:-}" = "--server-toolchains" ]; then
  sync_server_toolchains
  exit 0
fi

# Declarative removal first: selections recorded in the state file but not
# in the wanted list are uninstalled, then unmarked. Callers always pass
# the full normalized selection, so required bundles (git, docker) never
# appear here; the git/docker guard is defence in depth for direct runs.
# A snapshot is read because unmarking rewrites the state file in place.
installed_tmp="$(mktemp "${STATE_FILE}.XXXXXX")"
cp "$STATE_FILE" "$installed_tmp"
while IFS= read -r installed_selection; do
  [ -n "$installed_selection" ] || continue
  wanted=0
  for selection in "$@"; do
    [ "$selection" = "$installed_selection" ] && wanted=1
  done
  [ "$wanted" = 1 ] && continue
  base="${installed_selection%%@*}"
  version="${installed_selection#*@}"
  [ "$version" = "$installed_selection" ] && version=""
  case "$base" in
    git|docker) log "keeping required bundle: $installed_selection"; continue ;;
    build) uninstall_build "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    node) uninstall_node "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    python) uninstall_python "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    php) uninstall_php "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    java) uninstall_java "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    go) uninstall_go "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    rust) uninstall_rust "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    dotnet) uninstall_dotnet "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    postgres|mysql|mongo|redis|minio) uninstall_service "$installed_selection" "$base" "$version" || failed="$failed $installed_selection" ;;
    desktop) uninstall_desktop "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    firefox) uninstall_firefox "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    chrome) uninstall_chrome "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    edge) uninstall_edge "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    opera) uninstall_opera "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    android) uninstall_android "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    browser-scrcpy) uninstall_browser_scrcpy "$installed_selection" || failed="$failed $installed_selection" ;;
    *) log "no uninstaller for $base; leaving $installed_selection installed"; continue ;;
  esac
  case "$failed" in
    *" $installed_selection"*) ;;
    *) unmark_installed "$installed_selection" ;;
  esac
done <"$installed_tmp"
rm -f "$installed_tmp"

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
    postgres|mysql|mongo|redis|minio) bundle_service "$selection" "$base" "$version" || failed="$failed $selection" ;;
    desktop) bundle_desktop || failed="$failed $selection" ;;
    firefox) bundle_firefox || failed="$failed $selection" ;;
    chrome) bundle_chrome || failed="$failed $selection" ;;
    edge) bundle_edge || failed="$failed $selection" ;;
    opera) bundle_opera || failed="$failed $selection" ;;
    android) bundle_android "$selection" "${version:-15}" || failed="$failed $selection" ;;
    browser-scrcpy) bundle_browser_scrcpy "$selection" || failed="$failed $selection" ;;
    *) log "unknown bundle: $selection" ;;
  esac
done

if [ -n "$failed" ]; then
  log "failed:$failed"
  exit 1
fi
log "installed: $(tr '\n' ',' <"$STATE_FILE" | sed 's/,$//')"
