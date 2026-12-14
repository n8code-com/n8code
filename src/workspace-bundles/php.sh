# --- PHP (ondrej PPA supports multiple Ubuntu 24.04 PHP majors) -------------

php_current() {
  php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null
}

bundle_php() {
  local selection="$1" version="$2"
  case "$version" in
    ""|*[!0-9.]*|*..*) log "invalid PHP version: ${version}"; return 1 ;;
  esac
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
    local installer expected actual
    installer="$(mktemp "${TMPDIR:-/tmp}/composer-setup.XXXXXX.php")"
    expected="$(curl --proto '=https' --tlsv1.2 -fsSL https://composer.github.io/installer.sig 2>/dev/null || true)"
    if ! curl --proto '=https' --tlsv1.2 -fsSL https://getcomposer.org/installer -o "$installer" >/dev/null 2>&1; then
      rm -f "$installer"
      return 1
    fi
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
