run_reboot() {
  mkdir -p /run/lock
  exec 9>/run/lock/n8code-host.lock
  flock -n 9 || die "Another n8code host operation is already running"
  [ "$(id -u)" -eq 0 ] || die "Run as root: sudo n8code reboot"
  [ "$#" -eq 0 ] || die "Unknown option: $1 (use --help)"
  log "Rebooting this server in 2 seconds"
  # Detached transient unit: survives this SSH session closing (and the
  # control plane, when it runs on this host, going down with it). This
  # command exits before the machine does, so callers get a clean success
  # and can poll for the host to return.
  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --no-block --collect --unit=n8code-reboot \
      /bin/bash -c 'sleep 2; systemctl reboot' >/dev/null 2>&1 \
      || die "Could not schedule the reboot"
  else
    setsid /bin/bash -c 'sleep 2; systemctl reboot' >/dev/null 2>&1 </dev/null &
  fi
  echo "reboot scheduled"
}
