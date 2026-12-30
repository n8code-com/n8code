#!/usr/bin/env bash
# Install one shared PHP runtime into n8code core's read-only toolchain store.
#
# Runs on the host side inside the temporary privileged Docker container that
# the control plane starts for `ensureCoreToolchains` (core mounted read-write
# only for this host-side build). Workspaces never run this script and never
# write /opt/n8code/core.
#
# The runtime is assembled from the same upstream Ubuntu/ondrej PHP packages
# the old workspace-rootfs bundle used, but installed into a self-contained
# prefix:
#
#   /opt/n8code/core/toolchains/php/<major.minor>/bin/php   wrapper
#   /opt/n8code/core/toolchains/php/<major.minor>/bin/php-real
#   /opt/n8code/core/toolchains/php/<major.minor>/lib/php/extensions/*.so
#   /opt/n8code/core/toolchains/php/<major.minor>/lib/*.so  bundled runtime libs
#   /opt/n8code/core/toolchains/php/composer/composer.phar  shared Composer
#
# Wrapper scripts set LD_LIBRARY_PATH/PHPRC/PHP_INI_SCAN_DIR so existing
# workspace containers with no PHP libraries in their rootfs can run PHP from
# the read-only core mount.
set -euo pipefail

VERSION="${N8CODE_PHP_VERSION:-}"
CORE_ROOT="${N8CODE_CORE_ROOT:-/opt/n8code/core}"
PHP_ROOT="$CORE_ROOT/toolchains/php"
FINAL="$PHP_ROOT/$VERSION"
COMPOSER_DIR="$PHP_ROOT/composer"
COMPOSER_PHAR="$COMPOSER_DIR/composer.phar"

case "$VERSION" in
  ""|*[!0-9.]*|*..*|.*|*.) echo "invalid PHP version selector: $VERSION" >&2; exit 1 ;;
esac
if ! grep -Eq '^[0-9]+\.[0-9]+$' <<< "$VERSION"; then
  echo "PHP version selector must be major.minor (got: $VERSION)" >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
log() { printf '[n8code-php] %s\n' "$*" >&2; }

install -d -m 0755 "$PHP_ROOT"
LOCK="$PHP_ROOT/.lock-$VERSION"
STAGE=""
STAGE_LOCKED=0
cleanup() {
  if [ -n "$STAGE" ] && [ -d "$STAGE" ]; then rm -rf "$STAGE"; fi
  if [ "$STAGE_LOCKED" = "1" ]; then rm -rf "$LOCK"; fi
}
trap cleanup EXIT

# Serialise concurrent installs for the same PHP version on this host. A second
# workspace-create job waits for the first and then reuses its result.
waited=0
while [ "$STAGE_LOCKED" != "1" ]; do
  if [ -x "$FINAL/bin/php" ] && [ -f "$FINAL/bin/php-real" ] && [ -s "$COMPOSER_PHAR" ]; then
    log "PHP $VERSION and Composer are already available in core"
    exit 0
  fi
  if mkdir "$LOCK" 2>/dev/null; then
    STAGE_LOCKED=1
    break
  fi
  # Reclaim a lock left behind by a crashed build container/update.
  if [ -d "$LOCK" ] && find "$LOCK" -maxdepth 0 -mmin +45 2>/dev/null | grep -q .; then
    log "reclaiming stale PHP $VERSION lock directory"
    rm -rf "$LOCK" 2>/dev/null || true
    continue
  fi
  waited=$((waited + 1))
  if [ "$waited" -ge 900 ]; then
    echo "timed out waiting for another PHP $VERSION install" >&2
    exit 1
  fi
  sleep 1
done

if [ -x "$FINAL/bin/php" ] && [ -f "$FINAL/bin/php-real" ]; then
  log "PHP $VERSION already staged in core; checking Composer"
else
  if [ -e "$FINAL" ]; then
    echo "PHP core prefix exists but is incomplete: $FINAL" >&2
    exit 1
  fi

  log "installing PHP $VERSION packages in the temporary build container"
  apt-get update -qq >/dev/null
  apt-get install -y --no-install-recommends software-properties-common ca-certificates curl >/dev/null
  add-apt-repository -y ppa:ondrej/php >/dev/null 2>&1
  apt-get update -qq >/dev/null

  packages=(
    "php${VERSION}-cli"
    "php${VERSION}-common"
    "php${VERSION}-mbstring"
    "php${VERSION}-xml"
    "php${VERSION}-curl"
    "php${VERSION}-zip"
    "php${VERSION}-sqlite3"
    "php${VERSION}-mysql"
    "php${VERSION}-gd"
    "php${VERSION}-intl"
    "php${VERSION}-bcmath"
  )
  if ! apt-get install -y --no-install-recommends "${packages[@]}" >/dev/null 2>&1; then
    echo "could not install PHP $VERSION packages from ondrej/php" >&2
    apt-get install -y --no-install-recommends "${packages[@]}" >&2 || true
    exit 1
  fi

  PHP_SYSTEM_BIN="/usr/bin/php${VERSION}"
  if [ ! -x "$PHP_SYSTEM_BIN" ]; then
    echo "PHP package did not install $PHP_SYSTEM_BIN" >&2
    exit 1
  fi
  EXT_SRC="$("$PHP_SYSTEM_BIN" -r 'echo ini_get("extension_dir");' 2>/dev/null || true)"
  if [ -z "$EXT_SRC" ] || [ ! -d "$EXT_SRC" ]; then
    echo "could not determine PHP $VERSION extension directory" >&2
    exit 1
  fi

  STAGE="$(mktemp -d "/tmp/n8code-php-${VERSION}.XXXXXX")"
  install -d -m 0755 "$STAGE/bin" "$STAGE/etc/conf.d" "$STAGE/lib/php/extensions"
  cp -L "$PHP_SYSTEM_BIN" "$STAGE/bin/php-real"
  chmod 0755 "$STAGE/bin/php-real"

  # Copy all installed extension modules and the enabled scan-dir ini files.
  cp -L "$EXT_SRC"/*.so "$STAGE/lib/php/extensions/" 2>/dev/null || true
  if [ -d "/etc/php/${VERSION}/cli/conf.d" ]; then
    for ini in "/etc/php/${VERSION}/cli/conf.d"/*.ini; do
      [ -e "$ini" ] || continue
      cp -L "$ini" "$STAGE/etc/conf.d/$(basename "$ini")"
    done
  fi

  cat > "$STAGE/etc/php.ini" <<EOF
extension_dir = "$FINAL/lib/php/extensions"
EOF

  cat > "$STAGE/bin/php" <<EOF
#!/bin/sh
PREFIX='$FINAL'
export LD_LIBRARY_PATH="\$PREFIX/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
PHP_INI_SCAN_DIR="\$PREFIX/etc/conf.d"
if [ -d /home/dev/.config/php/conf.d ]; then
  PHP_INI_SCAN_DIR="\$PHP_INI_SCAN_DIR:/home/dev/.config/php/conf.d"
fi
export PHP_INI_SCAN_DIR
exec "\$PREFIX/bin/php-real" -c "\$PREFIX/etc/php.ini" "\$@"
EOF
  chmod 0755 "$STAGE/bin/php"
  ln -s php "$STAGE/bin/php${VERSION}"

  # Bundle non-glibc shared libraries needed by PHP and its extensions so
  # workspaces without those apt libraries in their rootfs can run the core
  # runtime. Ubuntu 24.04 is the workspace and build-container base.
  copy_runtime_libs() {
    local file="$1" libs line lib base
    libs="$(ldd "$file" 2>/dev/null || true)"
    if grep -q 'not found' <<< "$libs"; then
      echo "missing runtime library dependency for $file:" >&2
      printf '%s\n' "$libs" >&2
      exit 1
    fi
    while IFS= read -r line; do
      case "$line" in
        *"=> /"*)
          lib="${line#*=> }"
          lib="${lib%% *}"
          ;;
        /*)
          lib="${line%% *}"
          ;;
        *)
          continue
          ;;
      esac
      [ -e "$lib" ] || continue
      base="$(basename "$lib")"
      case "$base" in
        linux-vdso.so.*|libc.so.*|ld-linux*.so.*|libm.so.*|libdl.so.*|libpthread.so.*|librt.so.*|libresolv.so.*|libutil.so.*|libnsl.so.*|libanl.so.*|libBrokenLocale.so.*|libmvec.so.*|libthread_db.so.*)
          continue
          ;;
      esac
      cp -L "$lib" "$STAGE/lib/$base"
      chmod 0644 "$STAGE/lib/$base"
    done <<< "$libs"
  }
  copy_runtime_libs "$STAGE/bin/php-real"
  for so in "$STAGE"/lib/php/extensions/*.so; do
    [ -e "$so" ] || continue
    copy_runtime_libs "$so"
  done

  # Move the complete staged prefix into place atomically. mktemp uses 0700;
  # workspaces read the core prefix as the non-root dev user.
  chmod 0755 "$STAGE"
  mv "$STAGE" "$FINAL"
  STAGE=""
  log "PHP $VERSION installed at $FINAL"
fi

# Shared Composer phar (one copy for every PHP workspace on the server).
if [ ! -s "$COMPOSER_PHAR" ]; then
  log "installing shared Composer"
  COMPOSER_TMP="$(mktemp -d "/tmp/n8code-composer.XXXXXX")"
  COMPOSER_INSTALLER="$COMPOSER_TMP/composer-setup.php"
  expected="$(curl --proto '=https' --tlsv1.2 -fsSL https://composer.github.io/installer.sig 2>/dev/null || true)"
  if ! curl --proto '=https' --tlsv1.2 -fsSL https://getcomposer.org/installer -o "$COMPOSER_INSTALLER" >/dev/null 2>&1; then
    rm -rf "$COMPOSER_TMP"
    echo "could not download the Composer installer" >&2
    exit 1
  fi
  # shellcheck disable=SC2016 # $argv is a PHP variable, not shell expansion.
  actual="$("$FINAL/bin/php" -r 'echo hash_file("sha384", $argv[1]);' -- "$COMPOSER_INSTALLER" 2>/dev/null || true)"
  if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
    rm -rf "$COMPOSER_TMP"
    echo "Composer installer checksum verification failed" >&2
    exit 1
  fi
  if ! HOME="$COMPOSER_TMP" "$FINAL/bin/php" "$COMPOSER_INSTALLER" \
    --install-dir="$COMPOSER_TMP" --filename=composer.phar --quiet >/dev/null 2>&1 \
    || [ ! -s "$COMPOSER_TMP/composer.phar" ]; then
    rm -rf "$COMPOSER_TMP"
    echo "Composer installer failed" >&2
    exit 1
  fi
  install -d -m 0755 "$COMPOSER_DIR"
  cp "$COMPOSER_TMP/composer.phar" "$COMPOSER_PHAR.tmp.$$"
  chmod 0644 "$COMPOSER_PHAR.tmp.$$"
  mv -f "$COMPOSER_PHAR.tmp.$$" "$COMPOSER_PHAR"
  rm -rf "$COMPOSER_TMP"
  log "Composer installed at $COMPOSER_PHAR"
fi

chown -R 1001:1001 "$PHP_ROOT" 2>/dev/null || true
log "PHP $VERSION and Composer ready in n8code core"
