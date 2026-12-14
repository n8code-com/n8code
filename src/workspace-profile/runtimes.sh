# ---------------------------------------------------------------------------
# Agent CLIs: installed on demand, never baked into the image
# ---------------------------------------------------------------------------
# Older images shipped opencode-ai globally, so the Agent tab always used that
# stale release. Remove it so the control plane installs the current version on
# first use. User config and auth under /home/dev are left untouched.
systemctl stop n8code-opencode 2>/dev/null || true
if command -v opencode >/dev/null 2>&1; then
  log "removing image-baked opencode; it now installs on first use"
  npm uninstall -g opencode-ai >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------------------
# Agent runtimes: package managers only, never the agent CLIs
# ---------------------------------------------------------------------------
# The image carries Node/npm, Python/pipx, uv, git and curl. Every agent in the
# catalogue installs from its official source inside the workspace the first
# time the user selects it. Older rootfs copies may be missing a runtime, so
# repair the base tools here without installing any agent.
need_agent_runtimes=0
command -v node >/dev/null 2>&1 || need_agent_runtimes=1
command -v npm >/dev/null 2>&1 || need_agent_runtimes=1
command -v git >/dev/null 2>&1 || need_agent_runtimes=1
command -v curl >/dev/null 2>&1 || need_agent_runtimes=1
command -v python3 >/dev/null 2>&1 || need_agent_runtimes=1
command -v pipx >/dev/null 2>&1 || need_agent_runtimes=1
if [ "$need_agent_runtimes" = "1" ]; then
  log "repairing the agent runtime packages (node/npm/git/curl/python3/pipx)"
  if apt_update_once; then
    apt-get install -y --no-install-recommends git curl python3 python3-pip pipx >/dev/null 2>&1 \
      || log "warning: could not install one of the agent runtime packages"
  else
    log "warning: apt update failed; agent runtimes may stay incomplete"
  fi
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    log "warning: node/npm are missing; npm-based agents cannot install"
  fi
fi
ensure_uv || log "warning: uv install failed; uv-based agents cannot install"
if test -x /home/dev/.local/bin/uv && ! test -e /usr/local/bin/uv; then
  ln -sf /home/dev/.local/bin/uv /usr/local/bin/uv
fi
if test -x /home/dev/.local/bin/pipx && ! test -e /usr/local/bin/pipx; then
  ln -sf /home/dev/.local/bin/pipx /usr/local/bin/pipx
fi

# ---------------------------------------------------------------------------
# Workspace backup runtime
# ---------------------------------------------------------------------------
# Restic runs inside the workspace and writes to a customer-supplied S3 or
# SFTP destination. The helper is installed by the control plane at start (and
# pushed into the image bake); this block only guarantees the engine exists in
# old rootfs copies. `sshpass` is needed for SFTP password authentication;
# key-only destinations do not use it.
need_backup_packages=0
command -v restic >/dev/null 2>&1 || need_backup_packages=1
command -v sshpass >/dev/null 2>&1 || need_backup_packages=1
if [ "$need_backup_packages" = "1" ]; then
  log "installing the workspace backup runtime (restic, sshpass)"
  if apt_update_once; then
    apt-get install -y --no-install-recommends restic sshpass >/dev/null 2>&1 \
      || log "warning: could not install restic/sshpass; backups stay unavailable"
  else
    log "warning: apt update failed; backups stay unavailable"
  fi
fi
# The backup helper is installed by the image bake and pushed by the control
# plane directly to /usr/local/bin/n8code-backup. Never trust a copy staged in
# world-writable /tmp: any workspace user could plant one for root to execute.
if [ -x /usr/local/bin/n8code-backup ] && command -v restic >/dev/null 2>&1; then
  log "workspace backup helper ready"
fi

