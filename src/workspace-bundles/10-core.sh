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
# ensure_mise, ensure_uv and version_matches come from
# src/shared/workspace-helpers.sh (included by scripts/build-standalone.sh).

mise_current() {
  runuser -u dev -- env HOME=/home/dev TOOL="$1" SHELL=/bin/bash bash -lc \
    'export PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"; /home/dev/.local/bin/mise current "$TOOL" 2>/dev/null' \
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
    'export PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH"; /home/dev/.local/bin/mise use -g "$TOOL@$TOOL_VERSION"' \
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
