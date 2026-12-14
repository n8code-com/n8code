# ---------------------------------------------------------------------------
# Shared workspace helpers (included in workspace-inplace.sh and
# workspace-bundles.sh by scripts/build-standalone.sh).
# ---------------------------------------------------------------------------

version_matches() {
  local current="$1" wanted="$2"
  [ -n "$current" ] || return 1
  case "$current" in
    "$wanted" | "$wanted".*) return 0 ;;
    *) return 1 ;;
  esac
}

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

apt_install_quiet() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@" >/dev/null 2>&1
}
