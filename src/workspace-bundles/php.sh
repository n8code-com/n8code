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
