# ---------------------------------------------------------------------------
# Distribution support
# ---------------------------------------------------------------------------
# Three package families are supported. The storage pool is LVM-thin with
# ext4 volumes on every family by default: workspace filesystems then report
# ext4 (which the Android emulator's file-backed quickboot requires) and df
# agrees with per-volume free space. btrfs stays available as an explicit
# opt-in via --pool-driver btrfs / N8CODE_POOL_DRIVER=btrfs.
DISTRO_FAMILY=""
case "${ID:-}" in
  ubuntu|debian|linuxmint|pop) DISTRO_FAMILY=debian ;;
  fedora|rhel|centos|almalinux|rocky|ol) DISTRO_FAMILY=rhel ;;
  arch|manjaro) DISTRO_FAMILY=arch ;;
  *)
    case " ${ID_LIKE:-} " in
      *" ubuntu "*|*" debian "*) DISTRO_FAMILY=debian ;;
      *" fedora "*|*" rhel "*) DISTRO_FAMILY=rhel ;;
      *" arch "*) DISTRO_FAMILY=arch ;;
      *) die "Unsupported distribution '${ID:-unknown}'. Supported: Ubuntu, Debian, Fedora, CentOS Stream/Alma/Rocky, Arch." ;;
    esac
    ;;
esac
case "$POOL_DRIVER" in
  lvm|btrfs) ;;
  *) die "Unsupported pool driver '$POOL_DRIVER' (expected lvm or btrfs)" ;;
esac
# Volume group the LVM pool lives in; created by this installer when missing.
LVM_VG="${N8CODE_LVM_VG:-n8code}"
log "Installing N8code Incus host on ${PRETTY_NAME:-Linux} ($(uname -r)): ${DISTRO_FAMILY} packages, ${POOL_DRIVER} pool"

pkg_update() {
  case "$DISTRO_FAMILY" in
    debian) apt-get update ;;
    rhel) if command -v dnf >/dev/null 2>&1; then dnf -y makecache; else yum -y makecache; fi ;;
    arch) pacman -Sy --noconfirm ;;
  esac
}

pkg_install() {
  case "$DISTRO_FAMILY" in
    debian) DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@" ;;
    rhel) if command -v dnf >/dev/null 2>&1; then dnf install -y "$@"; else yum install -y "$@"; fi ;;
    arch) pacman -S --noconfirm --needed "$@" ;;
  esac
}

pkg_exists() {
  case "$DISTRO_FAMILY" in
    debian) dpkg -s "$1" >/dev/null 2>&1 ;;
    rhel) rpm -q "$1" >/dev/null 2>&1 ;;
    arch) pacman -Q "$1" >/dev/null 2>&1 ;;
  esac
}

if [ -n "$SSH_PUBKEY_FILE" ]; then
  [ -r "$SSH_PUBKEY_FILE" ] || die "Cannot read $SSH_PUBKEY_FILE"
  SSH_PUBKEY="$(tr -d '\r\n' < "$SSH_PUBKEY_FILE")"
fi
if [ -z "$SSH_PUBKEY" ] && [ -s "/home/${SSH_USER}/.ssh/authorized_keys" ]; then
  SSH_PUBKEY="$(head -1 "/home/${SSH_USER}/.ssh/authorized_keys")"
fi
if [ -z "$SSH_PUBKEY" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
  SUDO_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  if [ -n "$SUDO_HOME" ] && [ -s "$SUDO_HOME/.ssh/authorized_keys" ]; then
    SSH_PUBKEY="$(head -1 "$SUDO_HOME/.ssh/authorized_keys")"
  fi
fi
# Do not harvest keys from every /home/*/.ssh/authorized_keys: that silently
# copies unrelated users' credentials into the Incus-admin host user. Only the
# app user's key and the invoking sudo user's key are valid sources.
[ -n "$SSH_PUBKEY" ] || die "Provide --ssh-pubkey-file or --ssh-pubkey for the ${SSH_USER} user."

# Incus create-type commands (storage create, profile create, launch, ... )
# read their configuration from stdin when it is a pipe, and block until EOF.
# Under scripted ssh the channel stdin is an open pipe that never EOFs, which
# hung installs indefinitely (proven on a cx23 test server, 2026-12-16:
# storage create and profile create both stuck in pipe_read). Non-interactive
# runs therefore detach stdin; an interactive terminal keeps its prompts.
if [ "$ASSUME_YES" = "1" ] || [ ! -t 0 ]; then
  exec </dev/null
fi

if [ "$ASSUME_YES" != "1" ]; then
  if [ "$UPDATE" = "1" ]; then
    warn "This will re-apply the ${PROFILE_NAME} profile, units and ${SSH_USER} user on this host."
  else
    if [ "$NO_IMAGE" = "1" ]; then
      warn "This will install Incus, create ${POOL_PATH} (${POOL_SIZE}), and modify SSH/fail2ban."
    else
      warn "This will install Incus, create ${POOL_PATH} (${POOL_SIZE}), import ${IMAGE_NAME}, and modify SSH/fail2ban."
    fi
  fi
  read -r -p "Continue? [y/N] " answer
  case "$answer" in y|Y|yes|YES) ;; *) die "Aborted." ;; esac
fi
