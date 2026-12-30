# ---------------------------------------------------------------------------
# Never write core dumps into workspace project folders
# ---------------------------------------------------------------------------
# A crashing dev server can drop a multi-GB core.<pid> file on the shared home
# volume and fill the host disk. Disable core dumps for PAM sessions, login
# shells and interactive bash (the Docker image also sets the container limit).
install -d -m 0755 /etc/security/limits.d
printf '%s\n' '* soft core 0' '* hard core 0' > /etc/security/limits.d/99-n8code-nocore.conf
chmod 0644 /etc/security/limits.d/99-n8code-nocore.conf
if [ -f /etc/profile.d/n8code-core.sh ] && ! grep -qxF 'ulimit -c 0 2>/dev/null || true' /etc/profile.d/n8code-core.sh; then
  printf '%s\n' 'ulimit -c 0 2>/dev/null || true' >> /etc/profile.d/n8code-core.sh
fi
if [ -f /etc/bash.bashrc ] && ! grep -qxF 'ulimit -c 0 2>/dev/null || true' /etc/bash.bashrc; then
  printf '%s\n' 'ulimit -c 0 2>/dev/null || true' >> /etc/bash.bashrc
fi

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

# Git credential helper: the executable stays in the rootfs (baked into
# the image and refreshed by the control-plane materializer); its source
# copy on the persistent volume lets this profile reinstall it after a
# rootfs replace even before materialization runs. The source contains
# no credentials — it reads them from ~/.config/n8code/git-accounts.json.
if [ -f /home/dev/.config/n8code/git-credential.sh ] && [ ! -x /usr/local/bin/n8code-git-credential ]; then
  install -m 0755 /home/dev/.config/n8code/git-credential.sh /usr/local/bin/n8code-git-credential
fi

# GNU install -d applies owner/mode only to named leaf dirs. Name every home
# config parent and chown explicitly so a root-run profile can never leave
# /home/dev/.config or /home/dev/.local root-owned (OpenCode then fails with
# EACCES mkdir /home/dev/.config/opencode).
install -d -m 0755 -o dev -g dev /home/dev/.local /home/dev/.local/share /home/dev/.local/state /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d
chown dev:dev /home/dev/.local /home/dev/.local/share /home/dev/.local/state /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d 2>/dev/null || true
# Root team provisioning used to create /home/dev/.n8code root-owned 0711,
# which made dev file saves fail with EACCES mkdir /home/dev/.n8code/history.
# Repair ownership (keep 0711 for agent/member traversal to their persistent homes).
install -d -m 0711 -o dev -g dev /home/dev/.n8code
chown dev:dev /home/dev/.n8code 2>/dev/null || true
chmod 0711 /home/dev/.n8code 2>/dev/null || true

# Persistent PHP overrides: package php.ini defaults stay in the
# (replaceable) rootfs and are reinstalled with the bundle; user settings
# live on the persistent volume and are linked into every PHP scan dir,
# so image rebuilds and bundle reinstalls keep them. Name files with a
# 99- prefix so they win over package conf.d entries.
install -d -m 0755 -o dev -g dev /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d
chown dev:dev /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d 2>/dev/null || true
for php_conf_d in /etc/php/*/conf.d /etc/php/*/fpm/conf.d /etc/php/*/cli/conf.d /etc/php/*/apache2/conf.d; do
  [ -d "$php_conf_d" ] || continue
  for php_ini in /home/dev/.config/php/conf.d/*.ini; do
    [ -e "$php_ini" ] || continue
    php_target="$php_conf_d/$(basename "$php_ini")"
    if [ ! -e "$php_target" ] && [ ! -L "$php_target" ]; then
      ln -s "$php_ini" "$php_target"
    fi
  done
done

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

