# ---------------------------------------------------------------------------
# Base packages
# ---------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
pkg_update
case "$DISTRO_FAMILY" in
  debian)
    # Remove a conflicting pre-existing Zabbly Incus source before the first apt
    # update. Some hosts carry both a .sources file signed by zabbly.asc and the
    # .list file this installer writes with zabbly.gpg; APT rejects that mixture.
    for source_file in /etc/apt/sources.list.d/*; do
      [ -f "$source_file" ] || continue
      [ "$source_file" = "/etc/apt/sources.list.d/zabbly-incus-stable.list" ] && continue
      if grep -q 'pkgs.zabbly.com/incus/stable' "$source_file" 2>/dev/null; then
        log "Removing duplicate Zabbly Incus source ${source_file}"
        rm -f "$source_file"
      fi
    done
    pkg_install ca-certificates curl git gnupg lsb-release jq python3-minimal \
      btrfs-progs util-linux iptables iproute2 \
      openssh-server fail2ban systemd
    ;;
  rhel)
    # No btrfs in the RHEL kernel: the pool is LVM-thin, so lvm2 is required.
    pkg_install ca-certificates curl git gnupg2 jq util-linux lvm2 \
      iptables iproute openssh-server systemd \
      || die "Could not install the base packages. Enable the base and updates repositories first."
    # fail2ban lives in EPEL, not in the base repositories, so it is optional
    # here: a host without it still installs and the jail block is skipped.
    if ! pkg_exists fail2ban; then
      dnf -y install epel-release >/dev/null 2>&1 || true
      pkg_install fail2ban >/dev/null 2>&1 \
        || warn "fail2ban is not available on this distribution; skipping the SSH jail."
    fi
    ;;
  arch)
    pkg_install ca-certificates curl git gnupg jq btrfs-progs util-linux lvm2 \
      iptables iproute2 openssh fail2ban systemd \
      || die "Could not install the base packages with pacman."
    ;;
esac
case "$DISTRO_FAMILY" in
  debian)
    install -d -m 0755 /etc/apt/keyrings
    if [ ! -s /etc/apt/keyrings/zabbly.gpg ]; then
      curl --proto '=https' --tlsv1.2 -fsSL https://pkgs.zabbly.com/key.asc \
        | gpg --dearmor --yes -o /etc/apt/keyrings/zabbly.gpg
      chmod 0644 /etc/apt/keyrings/zabbly.gpg
    fi

    CODENAME="${VERSION_CODENAME:-noble}"
    if ! curl -fsI "https://pkgs.zabbly.com/incus/stable/dists/${CODENAME}/Release" >/dev/null; then
      die "Zabbly has no Incus repository for '${CODENAME}'. Use an Ubuntu LTS or Debian 12/13 release."
    fi
    # Hosts that already installed Incus may have another Zabbly source file with
    # a different signed-by key. APT treats that as a hard conflict, so remove
    # every other source that points at the same Incus stable repository before
    # writing the canonical file below.
    for source_file in /etc/apt/sources.list.d/*; do
      [ -f "$source_file" ] || continue
      [ "$source_file" = "/etc/apt/sources.list.d/zabbly-incus-stable.list" ] && continue
      if grep -q 'pkgs.zabbly.com/incus/stable' "$source_file" 2>/dev/null; then
        log "Removing duplicate Zabbly Incus source ${source_file}"
        rm -f "$source_file"
      fi
    done
    cat > /etc/apt/sources.list.d/zabbly-incus-stable.list <<EOF
deb [signed-by=/etc/apt/keyrings/zabbly.gpg] https://pkgs.zabbly.com/incus/stable ${CODENAME} main
EOF
    apt-get update
    pkg_install incus
    ;;
  rhel)
    if ! pkg_exists incus; then
      dnf -y install epel-release >/dev/null 2>&1 || true
      dnf -y install dnf-plugins-core >/dev/null 2>&1 || true
      if dnf -y install incus >/dev/null 2>&1; then
        log "Installed Incus from the distribution repositories"
      else
        # No Incus in the base repos on the RHEL family; the RHEL-compatible
        # builds live in community COPRs. Try the maintained ones in order.
        incus_installed=0
        for project in mrabek/incus jurav59/incus; do
          log "Enabling the ${project} COPR for Incus"
          dnf -y copr enable "$project" >/dev/null 2>&1 || continue
          if dnf -y install incus; then
            incus_installed=1
            break
          fi
        done
        [ "$incus_installed" = "1" ] || die "Incus is not available for ${PRETTY_NAME:-this distribution}. Enable EPEL/CRB and the mrabek/incus COPR, or install Incus manually."
      fi
    fi
    ;;
  arch)
    pkg_install incus
    ;;
esac

# LXD and Incus share ports/network names. This host is for Incus only.
if command -v snap >/dev/null 2>&1 && snap list 2>/dev/null | grep -q '^lxd '; then
  if lxc list --format csv -c n 2>/dev/null | grep -q .; then
    die "LXD is installed and has containers. Migrate/remove them before installing Incus."
  fi
  log "Removing unused LXD snap"
  snap remove --purge lxd || true
fi
systemctl disable --now lxd lxd-agent lxd-installer.socket 2>/dev/null || true
# N8code uses fail2ban only; firewalls are managed by the host operator. Do not
# silently tear down ufw: only do it when the operator explicitly opted in.
if [ "$DISABLE_UFW" = "1" ]; then
  log "Disabling ufw by request (--disable-ufw)"
  systemctl disable --now ufw 2>/dev/null || true
elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
  warn "ufw is active. N8code does not change it; open the workspace bridge yourself or pass --disable-ufw."
fi

# SELinux: Incus privileged containers need a policy we do not ship, so an
# enforcing host cannot run workspaces. Switch to permissive and say so once.
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
  warn "SELinux is enforcing; n8code workspaces need permissive mode. Setting SELINUX=permissive."
  setenforce 0 2>/dev/null || true
  if [ -f /etc/selinux/config ]; then
    sed -i 's/^SELINUX=.*/SELINUX=permissive/' /etc/selinux/config
  fi
fi

# Fedora and the RPM packages use an indirect unit triggered by incus.socket, so
# installing the package does not start the daemon. Enable it explicitly and wait
# for the API before the first incus command.
systemctl enable --now incus.socket >/dev/null 2>&1   || systemctl enable --now incus.service >/dev/null 2>&1   || systemctl enable --now snap.incus.incusd.daemon >/dev/null 2>&1   || true
for _ in $(seq 1 60); do
  incus version >/dev/null 2>&1 && break
  sleep 1
done
incus version >/dev/null 2>&1   || die "The incus daemon is not running. Check: systemctl status incus.socket incus.service"

incus --version
log "Incus installed: $(incus version | head -1)"
