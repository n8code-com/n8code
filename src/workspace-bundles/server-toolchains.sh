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
