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
