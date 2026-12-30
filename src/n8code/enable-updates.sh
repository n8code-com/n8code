run_enable_updates() {
  [ "$(id -u)" -eq 0 ] || die "Run as root: sudo n8code enable-updates"
  local user=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --user) user="${2:-}"; shift 2 ;;
      --user=*) user="${1#*=}"; shift ;;
      *) die "Unknown option: $1 (use --help)" ;;
    esac
  done
  if [ -z "$user" ]; then
    local host_env
    host_env="$(find_host_env)"
    if [ -f "$host_env" ]; then
      user="$(grep -E '^N8CODE_SSH_USER=' "$host_env" 2>/dev/null | head -1 | cut -d= -f2- || true)"
    fi
  fi
  user="${user:-${SUDO_USER:-n8code}}"
  [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] \
    || die "Invalid host user name: ${user}"
  id -u "$user" >/dev/null 2>&1 || die "The host user ${user} does not exist."
  install -d -m 0755 /etc/sudoers.d
  # Without an explicit argument list sudoers allows ANY arguments after the
  # command. List the exact update scopes the control plane calls, the one
  # detached teardown command and reboot, validate the file before installing it, and
  # install it atomically in the same directory (visudo checks the temp file in
  # place, so a syntax error can never remove the working rule).
  local temp_rule
  temp_rule="$(mktemp /etc/sudoers.d/n8code-update.XXXXXX)"
  # sudo-rs only allows a trailing wildcard in command arguments. The
  # features-wildcard rules also cover feature+browser+swap invocations; the
  # browser and swap rules cover invocations without features.
  cat >"$temp_rule" <<EOF
# Managed by n8code: passwordless host updates, teardown and reboot for the
# key-only host user. All commands only run code the control plane publishes.
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope host
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope image
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope all
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --rollback
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope host --features *
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope image --features *
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope all --features *
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope host --browsers *
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope image --browsers *
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope all --browsers *
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope host --swap-gb *
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope image --swap-gb *
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code update --scope all --swap-gb *
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code reboot
${user} ALL=(root) NOPASSWD: /usr/local/bin/n8code uninstall --force --yes --detached
EOF
  chmod 0440 "$temp_rule"
  if ! visudo -cqf "$temp_rule" >/dev/null 2>&1; then
    rm -f "$temp_rule"
    die "Invalid sudoers rule for ${user}"
  fi
  mv -f "$temp_rule" /etc/sudoers.d/n8code-update
  log "n8code update is now passwordless for ${user}"
}

