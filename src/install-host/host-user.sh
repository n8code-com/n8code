# ---------------------------------------------------------------------------
# Key-only app user
# ---------------------------------------------------------------------------
if ! id -u "$SSH_USER" >/dev/null 2>&1; then
  useradd -m -s /bin/bash "$SSH_USER"
fi
passwd -l "$SSH_USER" >/dev/null 2>&1 || true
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
  if declare -F n8code_ui_step >/dev/null 2>&1; then
    n8code_ui_step docker "Installing Docker 27.x + CRIU"
  fi
  DOCKER_SETUP="$ENGINE_DIR/scripts/docker-host-setup.sh"
  if [ -f "$DOCKER_SETUP" ]; then
    log "Installing the Docker workspace runtime (docker 27.x + CRIU)"
    if [ -n "$SWAP_GB" ]; then
      N8CODE_SSH_USER="$SSH_USER" N8CODE_SWAP_GB="$SWAP_GB" bash "$DOCKER_SETUP" \
        || die "The Docker workspace runtime could not be installed"
    else
      N8CODE_SSH_USER="$SSH_USER" bash "$DOCKER_SETUP" \
        || die "The Docker workspace runtime could not be installed"
    fi
  else
    warn "scripts/docker-host-setup.sh not found in the engine; skipping the Docker runtime"
  fi
  if has_feature android; then
    if declare -F n8code_ui_step >/dev/null 2>&1; then
      n8code_ui_step binder "Configuring Android binder"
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
fi

# ---------------------------------------------------------------------------
# n8code core directory mounted read-only into every workspace container.
# ---------------------------------------------------------------------------
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step core "Installing n8code core"
fi
CORE_SETUP="$ENGINE_DIR/scripts/n8code-core-setup.sh"
if [ -f "$CORE_SETUP" ]; then
  log "Installing the n8code core directory"
  N8CODE_ENGINE_DIR="$ENGINE_DIR" bash "$CORE_SETUP"
else
  warn "scripts/n8code-core-setup.sh not found in the engine; skipping n8code core setup"
fi

# ---------------------------------------------------------------------------
# Shared core containers and optional Sites runtime. Only the features chosen
# for this server are built/started; disabled shared containers are removed.
# User workspace containers (n8code-ws-*) are never touched here.
# ---------------------------------------------------------------------------
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step shared "Preparing shared features (${FEATURES:-none})"
fi
SHARED_CONTAINERS_SETUP="$ENGINE_DIR/scripts/n8code-shared-containers.sh"
if [ -f "$SHARED_CONTAINERS_SETUP" ]; then
  log "Ensuring selected shared n8code containers (${FEATURES:-none})"
  N8CODE_ENGINE_DIR="$ENGINE_DIR" N8CODE_FEATURES="$FEATURES" \
    N8CODE_BROWSERS="$BROWSERS" \
    N8CODE_SITE_EDGE_PORT="$SITE_EDGE_PORT" N8CODE_EDGE_MODE="$EDGE_MODE" \
    N8CODE_EDGE_CONTAINER="$EDGE_CONTAINER" \
    bash "$SHARED_CONTAINERS_SETUP" || warn "Shared n8code features could not be fully prepared; check Docker on this host"
else
  warn "scripts/n8code-shared-containers.sh not found in the engine; skipping shared core containers"
fi

# Root-owned checkpoint restore helper: Docker 27's checkpoint commit to
# containerd is racy and an orphaned blob blocks every retry.
if [ -f "$ENGINE_DIR/scripts/n8code-checkpoint-restore.sh" ]; then
  install -m 0755 "$ENGINE_DIR/scripts/n8code-checkpoint-restore.sh" /usr/local/bin/n8code-checkpoint-restore
  printf '%s\n' "${SSH_USER} ALL=(root) NOPASSWD: /usr/local/bin/n8code-checkpoint-restore" \
    > /etc/sudoers.d/n8code-checkpoint-restore
  chmod 0440 /etc/sudoers.d/n8code-checkpoint-restore
fi

# ---------------------------------------------------------------------------
# fail2ban: 3 failed SSH passwords per IP per 24h, ban for 24h
# ---------------------------------------------------------------------------
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step security "Configuring SSH protection"
fi
if [ "$ENABLE_FAIL2BAN" = "1" ] && command -v fail2ban-client >/dev/null 2>&1; then
  CLIENT_IP="${SSH_CLIENT:-}"
  CLIENT_IP="${CLIENT_IP%% *}"
  if [ -z "$CLIENT_IP" ]; then
    CLIENT_IP="$(who am i 2>/dev/null | sed -n 's/.*(\([0-9a-fA-F:.]*\)).*/\1/p' | head -1)"
  fi
  IGNOREIP="127.0.0.1/8 ::1"
  [ -n "$CLIENT_IP" ] && IGNOREIP="${IGNOREIP} ${CLIENT_IP}"
  [ -n "$ADMIN_CIDR" ] && IGNOREIP="${IGNOREIP} ${ADMIN_CIDR}"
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
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step finalize "Recording host configuration"
fi
install -d -m 0755 /etc/n8code
EDGE_MODE_ACTUAL="off"
if [ -f /etc/n8code/sites.env ]; then
  # shellcheck disable=SC1091
  . /etc/n8code/sites.env
  EDGE_MODE_ACTUAL="${N8CODE_EDGE_MODE:-off}"
  SITE_EDGE_PORT="${N8CODE_SITE_EDGE_PORT:-$SITE_EDGE_PORT}"
fi
DOCKER_VERSION=""
if command -v docker >/dev/null 2>&1; then
  DOCKER_VERSION="$(docker --version 2>/dev/null | sed -n 's/^Docker version \([^,]*\).*/\1/p' || true)"
fi
CORE_FINGERPRINT="$(readlink "$CORE_ROOT/current" 2>/dev/null || true)"
PREVIOUS_INSTALLED_AT=""
if [ -f /etc/n8code/host.env ]; then
  PREVIOUS_INSTALLED_AT="$(grep -E '^N8CODE_INSTALLED_AT=' /etc/n8code/host.env 2>/dev/null \
    | head -1 | cut -d= -f2- | tr -d "'\"")"
fi
[ -n "$PREVIOUS_INSTALLED_AT" ] || PREVIOUS_INSTALLED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SWAP_EFFECTIVE_GB="${SWAP_GB:-}"
SWAP_ZRAM="0"
if [ -f /etc/n8code/swap.env ]; then
  # shellcheck disable=SC1091
  . /etc/n8code/swap.env
  SWAP_EFFECTIVE_GB="${N8CODE_SWAP_GB:-$SWAP_EFFECTIVE_GB}"
  SWAP_ZRAM="${N8CODE_ZRAM:-0}"
fi
HOST_ENV_TMP="$(mktemp /etc/n8code/host.env.XXXXXX)"
host_env_line() { printf '%s=%q\n' "$1" "$2" >>"$HOST_ENV_TMP"; }
host_env_line N8CODE_SSH_USER "$SSH_USER"
host_env_line N8CODE_DOCKER_RUNTIME "$DOCKER_RUNTIME"
host_env_line N8CODE_DOCKER_VERSION "$DOCKER_VERSION"
host_env_line N8CODE_FEATURES "$FEATURES"
host_env_line N8CODE_BROWSERS "$BROWSERS"
host_env_line N8CODE_SWAP_GB "$SWAP_EFFECTIVE_GB"
host_env_line N8CODE_ZRAM "$SWAP_ZRAM"
host_env_line N8CODE_ENGINE_VERSION "$ENGINE_VERSION"
host_env_line N8CODE_ENGINE_COMMIT "$ENGINE_COMMIT"
host_env_line N8CODE_IMAGE_VERSION "$IMAGE_VERSION"
host_env_line N8CODE_IMAGE_PRESENT 0
host_env_line N8CODE_IMAGE_FINGERPRINT "$CORE_FINGERPRINT"
host_env_line N8CODE_IMAGE_SHA256 ""
host_env_line N8CODE_IMAGE_URL ""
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

# Keep the CLI and the passwordless update rule in sync.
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
if [ -d /etc/cloud9 ] && [ -f /etc/n8code/host.env ]; then
  rm -rf /etc/cloud9
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
log "n8code host ready"
[ -n "$DOCKER_VERSION" ] && echo "Docker ${DOCKER_VERSION}"
[ -n "$FEATURES" ] && echo "Features: ${FEATURES}" || echo "Features: none"
[ -n "$BROWSERS" ] && echo "Browsers: ${BROWSERS}"
if [ -n "$SWAP_EFFECTIVE_GB" ]; then
  echo "Swap: ${SWAP_EFFECTIVE_GB} GiB shared host swap (zram: ${SWAP_ZRAM:-0})"
else
  echo "Swap: automatic (shared host swap)"
fi
if [ -n "$EDGE_MODE_ACTUAL" ] && [ "$EDGE_MODE_ACTUAL" != "off" ]; then
  echo "Sites edge: ${EDGE_MODE_ACTUAL} (${EDGE_CONTAINER})"
fi
[ "$ENABLE_FAIL2BAN" = "1" ] && fail2ban-client status sshd || true
getent passwd "$SSH_USER"
cat <<EOF

Next:
  Add this host in the n8code fleet dashboard:
    host=$(hostname -I | awk '{print $1}')
    ssh_user=${SSH_USER}

  Core release:
    readlink ${CORE_ROOT:-/opt/n8code/core}/current 2>/dev/null || echo "(not staged)"
EOF
