#!/usr/bin/env bash
# Prepare n8code core's shared toolchain store on a workspace host.
#
# /opt/n8code/core is the stable core directory mounted read-only into every
# workspace container: releases/<id>/ engine checkouts, a relative `current`
# symlink switched atomically by `n8code update`, and a persistent shared
# toolchains/ store. Workspaces never write to core or toolchains; shared
# runtime installs are managed here on the host and visible immediately.
#
# Hosts run this from install-host.sh (and therefore `sudo n8code update`).
set -euo pipefail

log() { printf '[n8code-core] %s\n' "$*" >&2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/n8code-ui.sh" ]; then
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/n8code-ui.sh"
  n8code_ui_detail "Preparing core shared toolchains"
fi

CORE_DIR="${N8CODE_CORE_ROOT:-/opt/n8code/core}"
umask 022

# Container `dev` is uid/gid 1001 in workspace/dev/Dockerfile. Keeping the
# shared toolchain store owned by that numeric id lets workspace bundle/project
# installs add a version once while the rest of core stays read-only.
install -d -m 0755 "$CORE_DIR/toolchains"
install -d -m 0755 "$CORE_DIR/toolchains/bin" \
  "$CORE_DIR/toolchains/mise" \
  "$CORE_DIR/toolchains/mise/installs" \
  "$CORE_DIR/toolchains/mise/shims" \
  "$CORE_DIR/toolchains/mise/downloads"

MISE_BIN="$CORE_DIR/toolchains/bin/mise"
# One-time migration from the old generated core layout where the mise binary
# lived in core/bin.
if [ ! -x "$MISE_BIN" ] && [ -x "$CORE_DIR/bin/mise" ]; then
  mv "$CORE_DIR/bin/mise" "$MISE_BIN"
fi
if [ ! -x "$MISE_BIN" ]; then
  log "installing mise into n8code core toolchains"
  mise_home="$(mktemp -d)"
  if curl -fsSL https://mise.run \
    | HOME="$mise_home" MISE_INSTALL_PATH="$MISE_BIN" MISE_INSTALL_HELP=0 sh \
      >/dev/null 2>&1; then
    chmod 0755 "$MISE_BIN"
  else
    log "warning: could not install mise into ${MISE_BIN}"
  fi
  rm -rf "$mise_home"
fi

chown -R 1001:1001 "$CORE_DIR/toolchains" 2>/dev/null || true
chmod 0755 "$CORE_DIR/toolchains" "$CORE_DIR/toolchains/bin" 2>/dev/null || true

log "n8code core toolchains ready at $CORE_DIR/toolchains"
