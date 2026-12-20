# ---------------------------------------------------------------------------
# Base packages
# ---------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
if declare -F n8code_ui_step >/dev/null 2>&1; then
  n8code_ui_step packages "Installing base packages"
fi
MIRROR_HELPER="$ENGINE_DIR/scripts/n8code-mirrors.sh"
MIRROR_CONFIGURED=0
if [ -f "$MIRROR_HELPER" ] && [ "$DISTRO_FAMILY" = "debian" ] && command -v curl >/dev/null 2>&1; then
  log "Probing Ubuntu apt mirrors for the fastest valid mirror"
  if bash "$MIRROR_HELPER" configure apt; then
    MIRROR_CONFIGURED=1
  else
    warn "apt mirror probing failed; keeping default mirrors"
    MIRROR_CONFIGURED=1
  fi
fi
pkg_update
case "$DISTRO_FAMILY" in
  debian)
    pkg_install ca-certificates curl git gnupg lsb-release jq python3-minimal \
      iptables iproute2 openssh-server fail2ban systemd
    ;;
  rhel)
    pkg_install ca-certificates curl git gnupg2 jq util-linux iptables iproute \
      openssh-server systemd \
      || die "Could not install the base packages. Enable the base and updates repositories first."
    if ! pkg_exists fail2ban; then
      dnf -y install epel-release >/dev/null 2>&1 || true
      pkg_install fail2ban >/dev/null 2>&1 \
        || warn "fail2ban is not available on this distribution; skipping the SSH jail."
    fi
    ;;
  arch)
    pkg_install ca-certificates curl git gnupg jq util-linux iptables iproute2 \
      openssh fail2ban systemd \
      || die "Could not install the base packages with pacman."
    ;;
esac
if [ "$MIRROR_CONFIGURED" = "0" ] && [ -f "$MIRROR_HELPER" ] && command -v curl >/dev/null 2>&1; then
  log "Probing Ubuntu apt mirrors for the fastest valid mirror"
  if ! bash "$MIRROR_HELPER" configure apt; then
    warn "apt mirror probing failed; keeping default mirrors"
  fi
fi

# N8code uses fail2ban only; firewalls are managed by the host operator.
if [ "$DISABLE_UFW" = "1" ]; then
  log "Disabling ufw by request (--disable-ufw)"
  systemctl disable --now ufw 2>/dev/null || true
elif command -v ufw >/dev/null 2>&1 && grep -q 'Status: active' <<<"$(ufw status 2>/dev/null)"; then
  warn "ufw is active. N8code does not change it; open the workspace container ports yourself or pass --disable-ufw."
fi
