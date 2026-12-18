# ---------------------------------------------------------------------------
# Key-only app user
# ---------------------------------------------------------------------------
if ! id -u "$SSH_USER" >/dev/null 2>&1; then
  useradd -m -s /bin/bash "$SSH_USER"
fi
getent group incus-admin >/dev/null 2>&1 || groupadd --system incus-admin
usermod -aG incus-admin "$SSH_USER"
passwd -l "$SSH_USER" >/dev/null 2>&1 || true
# The cloud/API deployment may have created the same system user with a
# nologin shell and /opt/n8code home. Keep that home (the service uses it) but
# allow key-only SSH and install authorized_keys where sshd will read it.
SSH_HOME="$(getent passwd "$SSH_USER" | cut -d: -f6)"
[ -n "$SSH_HOME" ] || SSH_HOME="/home/${SSH_USER}"
if [ "$(getent passwd "$SSH_USER" | cut -d: -f7)" = "/usr/sbin/nologin" ]; then
  usermod -s /bin/bash "$SSH_USER"
fi
install -d -m 0700 -o "$SSH_USER" -g "$SSH_USER" "${SSH_HOME}/.ssh"
touch "${SSH_HOME}/.ssh/authorized_keys"
# authorized_keys on long-lived hosts can hold hundreds of keys (well over
# 100 KB, sometimes glued into one enormous line); passing a key as a grep
# argument fails with "Argument list too long". Match through a pattern file.
SSH_KEY_TMP="$(mktemp)"
printf '%s\n' "$SSH_PUBKEY" >"$SSH_KEY_TMP"
if ! grep -qxF -f "$SSH_KEY_TMP" "${SSH_HOME}/.ssh/authorized_keys"; then
  cat "$SSH_KEY_TMP" >> "${SSH_HOME}/.ssh/authorized_keys"
fi
# Only migrate the same app user's key from its previous home. Do not copy keys
# from every /home/* user into the Incus-admin account: that turns any local
# account's key into host control.
if [ -s "/home/${SSH_USER}/.ssh/authorized_keys" ] && [ "${SSH_HOME}" != "/home/${SSH_USER}" ]; then
  while IFS= read -r old_key; do
    [ -n "$old_key" ] || continue
    printf '%s\n' "$old_key" >"$SSH_KEY_TMP"
    if ! grep -qxF -f "$SSH_KEY_TMP" "${SSH_HOME}/.ssh/authorized_keys"; then
      cat "$SSH_KEY_TMP" >> "${SSH_HOME}/.ssh/authorized_keys"
    fi
  done < "/home/${SSH_USER}/.ssh/authorized_keys"
fi
rm -f "$SSH_KEY_TMP"
chown "$SSH_USER:$SSH_USER" "${SSH_HOME}/.ssh/authorized_keys"
chmod 0600 "${SSH_HOME}/.ssh/authorized_keys"
if [ "$SSH_HOME" = "/home/${SSH_USER}" ]; then
  chmod 0755 "$SSH_HOME"
fi

# ---------------------------------------------------------------------------
# Docker workspace runtime (docker 27.x + CRIU on the host)
# ---------------------------------------------------------------------------
if [ "$DOCKER_RUNTIME" = "1" ]; then
  DOCKER_SETUP="$ENGINE_DIR/scripts/docker-host-setup.sh"
  if [ -f "$DOCKER_SETUP" ]; then
    log "Installing the Docker workspace runtime (docker 27.x + CRIU)"
    N8CODE_SSH_USER="$SSH_USER" bash "$DOCKER_SETUP"
  else
    warn "scripts/docker-host-setup.sh not found in the engine; skipping the Docker runtime (workspaces stay on the Incus runtime until the next update from a full engine checkout)."
  fi
  BINDER_SETUP="$ENGINE_DIR/scripts/n8code-android-binder.sh"
  if [ -f "$BINDER_SETUP" ]; then
    log "Configuring Android binder support for Redroid"
    if ! bash "$BINDER_SETUP"; then
      warn "Android binder setup failed; Redroid Android will be unavailable on this host until binderfs is available"
    fi
  else
    warn "scripts/n8code-android-binder.sh not found in the engine; skipping Android binder setup"
  fi
fi

# n8code core directory mounted read-only into every workspace container.
# Updating core refreshes helpers and shared toolchains here; every workspace
# sees the changes live through the bind mount and stays running.
CORE_SETUP="$ENGINE_DIR/scripts/n8code-core-setup.sh"
if [ -f "$CORE_SETUP" ]; then
  log "Installing the n8code core directory"
  N8CODE_ENGINE_DIR="$ENGINE_DIR" bash "$CORE_SETUP"
else
  warn "scripts/n8code-core-setup.sh not found in the engine; skipping n8code core setup"
fi

# Shared core containers (display + Android) belong to server create/update,
# not workspace creation. Build/refresh them here; user n8code-ws-* containers
# stay running and are never touched.
SHARED_CONTAINERS_SETUP="$ENGINE_DIR/scripts/n8code-shared-containers.sh"
if [ -f "$SHARED_CONTAINERS_SETUP" ]; then
  log "Ensuring shared n8code containers (display, Android)"
  N8CODE_ENGINE_DIR="$ENGINE_DIR" bash "$SHARED_CONTAINERS_SETUP" || \
    warn "Shared n8code containers could not be fully prepared; check Docker on this host"
else
  warn "scripts/n8code-shared-containers.sh not found in the engine; skipping shared core containers"
fi

# Root-owned checkpoint restore helper: Docker 27's checkpoint commit to
# containerd is racy and an orphaned blob blocks every retry, so restoring
# needs a root step that prunes it. The host user gets this one command only.
if [ -f "$ENGINE_DIR/scripts/n8code-checkpoint-restore.sh" ]; then
  install -m 0755 "$ENGINE_DIR/scripts/n8code-checkpoint-restore.sh" /usr/local/bin/n8code-checkpoint-restore
  printf '%s\n' "${SSH_USER} ALL=(root) NOPASSWD: /usr/local/bin/n8code-checkpoint-restore" \
    > /etc/sudoers.d/n8code-checkpoint-restore
  chmod 0440 /etc/sudoers.d/n8code-checkpoint-restore
fi

# ---------------------------------------------------------------------------
# fail2ban: 3 failed SSH passwords per IP per 24h, ban for 24h
# ---------------------------------------------------------------------------
if [ "$ENABLE_FAIL2BAN" = "1" ] && command -v fail2ban-client >/dev/null 2>&1; then
  CLIENT_IP="${SSH_CLIENT:-}"
  CLIENT_IP="${CLIENT_IP%% *}"
  if [ -z "$CLIENT_IP" ]; then
    # sudo usually strips SSH_CLIENT; utmp still knows the login address.
    CLIENT_IP="$(who am i 2>/dev/null | sed -n 's/.*(\([0-9a-fA-F:.]*\)).*/\1/p' | head -1)"
  fi
  IGNOREIP="127.0.0.1/8 ::1"
  [ -n "$CLIENT_IP" ] && IGNOREIP="${IGNOREIP} ${CLIENT_IP}"
  [ -n "$ADMIN_CIDR" ] && IGNOREIP="${IGNOREIP} ${ADMIN_CIDR}"
  # The control plane reaches this host from inside an Incus container on the
  # bridge. A few failed SSH auths (for example after a host user rename) used
  # to ban the control plane's own IP for 24h and every host action failed
  # with ECONNREFUSED.
  BRIDGE_CIDR="$(incus network get incusbr0 ipv4.address 2>/dev/null || true)"
  [ -n "$BRIDGE_CIDR" ] && IGNOREIP="${IGNOREIP} ${BRIDGE_CIDR}"
  cat > /etc/fail2ban/jail.d/n8code-sshd.local <<EOF
[sshd]
enabled = true
backend = systemd
maxretry = 3
findtime = 24h
bantime = 24h
ignoreip = ${IGNOREIP}
EOF
  systemctl enable fail2ban
  systemctl restart fail2ban
  for _ in $(seq 1 20); do
    fail2ban-client status sshd >/dev/null 2>&1 && break
    sleep 0.5
  done
  fail2ban-client status sshd || warn "sshd jail is not active yet; check journalctl -u fail2ban"
fi

# ---------------------------------------------------------------------------
# Record host facts for operators and future scripts
# ---------------------------------------------------------------------------
install -d -m 0755 /etc/n8code
IMAGE_FP_FULL="$(incus image list "$IMAGE_NAME" --format json 2>/dev/null | jq -r '.[0].fingerprint // empty' 2>/dev/null || true)"
[ -n "$IMAGE_FINGERPRINT" ] || IMAGE_FINGERPRINT="$IMAGE_FP_FULL"
# host.env is sourced by `n8code update` as root. Write it atomically and use
# %q so a path or CIDR can never turn into shell code; keep the original
# install timestamp across updates.
PREVIOUS_INSTALLED_AT=""
if [ -f /etc/n8code/host.env ]; then
  PREVIOUS_INSTALLED_AT="$(grep -E '^N8CODE_INSTALLED_AT=' /etc/n8code/host.env 2>/dev/null \
    | head -1 | cut -d= -f2- | tr -d "'\"")"
fi
[ -n "$PREVIOUS_INSTALLED_AT" ] || PREVIOUS_INSTALLED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
HOST_ENV_TMP="$(mktemp /etc/n8code/host.env.XXXXXX)"
host_env_line() { printf '%s=%q\n' "$1" "$2" >>"$HOST_ENV_TMP"; }
host_env_line N8CODE_IMAGE "$IMAGE_NAME"
host_env_line N8CODE_IMAGE_PRESENT "$IMAGE_PRESENT"
host_env_line N8CODE_PROFILE "$PROFILE_NAME"
host_env_line N8CODE_POOL "$POOL_NAME"
host_env_line N8CODE_POOL_PATH "$POOL_PATH"
host_env_line N8CODE_LOOP_DEVICE "$LOOP_DEVICE"
host_env_line N8CODE_SSH_USER "$SSH_USER"
host_env_line N8CODE_DOCKER_RUNTIME "$DOCKER_RUNTIME"
host_env_line N8CODE_IMAGE_FILE ""
host_env_line N8CODE_IMAGE_VERSION "${IMAGE_VERSION:-built}"
host_env_line N8CODE_ENGINE_VERSION "$ENGINE_VERSION"
host_env_line N8CODE_IMAGE_FINGERPRINT "$IMAGE_FINGERPRINT"
host_env_line N8CODE_IMAGE_SHA256 ""
host_env_line N8CODE_IMAGE_URL ""
host_env_line N8CODE_SITE_IMAGE "$SITE_IMAGE_NAME"
host_env_line N8CODE_SITE_PROFILE "$SITE_PROFILE"
host_env_line N8CODE_SITE_IMAGE_VERSION ""
host_env_line N8CODE_SITE_IMAGE_FINGERPRINT ""
host_env_line N8CODE_SITE_IMAGE_SHA256 ""
host_env_line N8CODE_SITE_IMAGE_URL ""
host_env_line N8CODE_EDGE_CONTAINER "$EDGE_CONTAINER"
host_env_line N8CODE_EDGE_MODE "$EDGE_MODE_ACTUAL"
host_env_line N8CODE_SITE_EDGE_PORT "$SITE_EDGE_PORT"
host_env_line N8CODE_CONTROL_PLANE "$CONTROL_PLANE"
host_env_line N8CODE_ADMIN_CIDR "$ADMIN_CIDR"
host_env_line N8CODE_INSTALLER_URL "${N8CODE_INSTALLER_URL:-https://get.n8code.com/install-host.sh}"
host_env_line N8CODE_INSTALLED_AT "$PREVIOUS_INSTALLED_AT"
host_env_line N8CODE_UPDATED_AT "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
chmod 0644 "$HOST_ENV_TMP"
mv -f "$HOST_ENV_TMP" /etc/n8code/host.env
# Keep the CLI and the passwordless update rule in sync. The rule lets the
# control-plane Update button run `sudo -n /usr/local/bin/n8code update` as the
# key-only host user. Prefer the CLI from the engine checkout we already have:
# one less network fetch and no version skew with this installer.
if [ -x "$ENGINE_DIR/n8code" ]; then
  install -m 0755 "$ENGINE_DIR/n8code" /usr/local/bin/n8code
else
  N8CODE_CLI_URL="${N8CODE_CLI_URL:-https://get.n8code.com/n8code}"
  if curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 20 \
    "$N8CODE_CLI_URL" -o /usr/local/bin/n8code.new 2>/dev/null; then
    install -m 0755 /usr/local/bin/n8code.new /usr/local/bin/n8code
    rm -f /usr/local/bin/n8code.new
  else
    warn "Could not fetch the n8code CLI from ${N8CODE_CLI_URL}; updates will install it on the next successful run."
  fi
fi
if [ -x /usr/local/bin/n8code ]; then
  if ! /usr/local/bin/n8code enable-updates --user "$SSH_USER"; then
    warn "Could not enable passwordless updates for ${SSH_USER}; run n8code enable-updates as root once."
  fi
fi
# The new /etc/n8code/host.env is authoritative; remove the pre-rename config.
if [ -d /etc/cloud9 ] && [ -f /etc/n8code/host.env ]; then
  rm -rf /etc/cloud9
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
log "N8code host ready"
incus version
incus storage list
if [ "$SITE_IMAGE_AVAILABLE" = "1" ]; then
  incus image list "$SITE_IMAGE_NAME" --format csv -c l,f,s
  incus profile show "$SITE_PROFILE" >/dev/null 2>&1 || true
  if incus info "$EDGE_CONTAINER" >/dev/null 2>&1; then
    incus list "$EDGE_CONTAINER" -c n,s,4
  fi
fi
getent passwd "$SSH_USER"
getent group incus-admin
systemctl is-active n8code-incus-fast-loop.service
[ "$ENABLE_FORWARD_UNIT" = "1" ] && systemctl is-active n8code-incus-forward.service || true
[ "$ENABLE_FAIL2BAN" = "1" ] && fail2ban-client status sshd || true
ip -4 addr show incusbr0 | grep inet || true
cat <<EOF

Next:
  Add this host in the N8code fleet dashboard:
    host=$(hostname -I | awk '{print $1}')
    ssh_user=${SSH_USER}

  Core release:
    readlink ${CORE_ROOT:-/opt/n8code/core}/current 2>/dev/null || echo "(not staged)"
EOF
