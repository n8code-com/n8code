# ---------------------------------------------------------------------------
# Distribution support
# ---------------------------------------------------------------------------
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
      *) die "Unsupported distribution '${ID:-unknown}'. Supported: Ubuntu, Debian, Fedora, CentOS Stream/Alma/Rocky and Arch." ;;
    esac
    ;;
esac
log "Installing n8code host on ${PRETTY_NAME:-Linux} ($(uname -r)): ${DISTRO_FAMILY} packages, features: ${FEATURES:-none}"

pkg_update() {
  case "$DISTRO_FAMILY" in
    debian)
      if declare -F n8code_apt_update >/dev/null 2>&1; then
        n8code_apt_update "Refreshing package lists" || return $?
      elif declare -F n8code_apt_get >/dev/null 2>&1; then
        n8code_apt_get update
      else
        apt-get -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT:-1800}" update
      fi
      ;;
    rhel) if command -v dnf >/dev/null 2>&1; then dnf -y makecache; else yum -y makecache; fi ;;
    arch) pacman -Sy --noconfirm ;;
  esac
}

pkg_install() {
  case "$DISTRO_FAMILY" in
    debian)
      if declare -F n8code_apt_install >/dev/null 2>&1; then
        n8code_apt_install "Installing packages" "$@"
      elif declare -F n8code_apt_get >/dev/null 2>&1; then
        n8code_apt_get install -y --no-install-recommends "$@"
      else
        DEBIAN_FRONTEND=noninteractive apt-get \
          -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT:-1800}" \
          install -y --no-install-recommends "$@"
      fi
      ;;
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
  # --ssh-pubkey-file may point at authorized_keys, which can hold several
  # keys. Taking only the first non-empty line keeps the installer from
  # collapsing the whole file into one giant invalid line (and appending it
  # back, doubling authorized_keys on every update).
  SSH_PUBKEY="$(awk 'NF { sub(/\r$/, ""); print; exit }' "$SSH_PUBKEY_FILE")"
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
[ -n "$SSH_PUBKEY" ] || die "Provide --ssh-pubkey-file or --ssh-pubkey for the ${SSH_USER} user."

# Non-interactive runs detach stdin so package managers cannot block on a pipe.
if [ "$ASSUME_YES" = "1" ] || [ ! -t 0 ]; then
  exec </dev/null
fi

if [ "$ASSUME_YES" != "1" ]; then
  if [ "$UPDATE" = "1" ]; then
    warn "This will re-apply host services and the ${SSH_USER} user on this host."
  else
    warn "This will install Docker, n8code core and the selected features (${FEATURES:-none}), and modify SSH/fail2ban."
  fi
  read -r -p "Continue? [y/N] " answer
  case "$answer" in y|Y|yes|YES) ;; *) die "Aborted." ;; esac
fi
