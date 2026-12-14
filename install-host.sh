#!/usr/bin/env bash
# Install a N8code Incus host on a clean Ubuntu server.
#
# This script is intentionally host-only: it installs and configures Incus,
# the btrfs storage pool, the n8code-ws profile, the key-only n8code SSH user,
# fail2ban and the boot-persistence units. It imports the golden workspace
# image from a local tarball (or an Incus remote) and never installs Docker on
# the host.
#
# The script is public so operators can review everything it changes. It is
# idempotent: existing pools, profiles, users, images and units are updated
# rather than duplicated. `n8code update` re-runs it with --update.
#
# Run as root on the target host:
#
#   sudo ./install-host.sh \
#     --image-file /var/lib/n8code/n8code.tar.gz \
#     --ssh-pubkey-file /root/n8code.pub \
#     --admin-cidr 203.0.113.0/24
set -euo pipefail

DEBIAN_FRONTEND=noninteractive
export DEBIAN_FRONTEND
export NEEDRESTART_MODE=l
export NEEDRESTART_SUSPEND=1

IMAGE_NAME="${N8CODE_IMAGE:-n8code}"
LEGACY_IMAGE_NAME="${N8CODE_LEGACY_IMAGE:-n8code-workspace}"
# Directory holding the public engine (this repository). The image is built from
# it; nothing is downloaded as a prebuilt artifact.
ENGINE_DIR="${N8CODE_ENGINE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
PROFILE_NAME="${N8CODE_PROFILE:-n8code-ws}"
POOL_NAME="${N8CODE_POOL:-fast}"
POOL_SIZE="${N8CODE_POOL_SIZE:-30G}"
POOL_RESERVE_GB="${N8CODE_POOL_RESERVE_GB:-10}"
POOL_PATH="${N8CODE_POOL_PATH:-/var/lib/incus/fast.img}"
SSH_USER="${N8CODE_SSH_USER:-n8code}"
SSH_PUBKEY_FILE="${N8CODE_SSH_PUBKEY_FILE:-}"
SSH_PUBKEY="${N8CODE_SSH_PUBKEY:-}"
ADMIN_CIDR="${N8CODE_ADMIN_CIDR:-}"
ENABLE_FAIL2BAN="${N8CODE_FAIL2BAN:-1}"
ENABLE_FORWARD_UNIT="${N8CODE_FORWARD_UNIT:-1}"
ASSUME_YES="${N8CODE_ASSUME_YES:-0}"
UPDATE="${N8CODE_UPDATE:-0}"
IMAGE_VERSION="${N8CODE_IMAGE_VERSION:-}"
IMAGE_FINGERPRINT="${N8CODE_IMAGE_FINGERPRINT:-}"
IMAGE_SHA256="${N8CODE_IMAGE_SHA256:-}"
ENGINE_VERSION="$(jq -r '.version // empty' "$ENGINE_DIR/../engine.json" 2>/dev/null || true)"
# Host runtime without any golden image. The control plane can install the
# workspace image later with `n8code update`, so a VPS can be prepared before a
# verified image exists.
NO_IMAGE="${N8CODE_NO_IMAGE:-0}"
CONTROL_PLANE="${N8CODE_CONTROL_PLANE:-https://api.sg.n8code.com}"
SITE_IMAGE_NAME="${N8CODE_SITE_IMAGE:-n8code-site}"
SITE_IMAGE_FILE="${N8CODE_SITE_IMAGE_FILE:-}"
SITE_IMAGE_REMOTE="${N8CODE_SITE_IMAGE_REMOTE:-}"
SITE_IMAGE_VERSION="${N8CODE_SITE_IMAGE_VERSION:-}"
SITE_IMAGE_FINGERPRINT="${N8CODE_SITE_IMAGE_FINGERPRINT:-}"
SITE_IMAGE_SHA256="${N8CODE_SITE_IMAGE_SHA256:-}"
SITE_IMAGE_URL="${N8CODE_SITE_IMAGE_URL:-}"
SITE_PROFILE="${N8CODE_SITE_PROFILE:-n8code-site}"
SITE_EDGE_PORT="${N8CODE_SITE_EDGE_PORT:-8090}"
EDGE_CONTAINER="${N8CODE_EDGE_CONTAINER:-n8code-edge}"
EDGE_MODE="${N8CODE_EDGE_MODE:-auto}"
SITE_IMAGE_AVAILABLE=0
EDGE_MODE_ACTUAL="off"

log() { printf '\n\033[1;34m[n8code]\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[n8code]\033[0m %s\n' "$*" >&2; }
die() { printf '\n\033[1;31m[n8code]\033[0m %s\n' "$*" >&2; exit 1; }

# Create an instance from an image, but do not wait forever on the init client.
# Some Incus builds leave `incus init` blocked after the instance already
# exists (the unpack operation reports 100% and the container is usable). Poll
# for the instance, then stop the lingering client so the installer can
# configure and start it.
create_instance_from_image() {
  local image="$1"
  local name="$2"
  local profile="$3"
  local log_file="/tmp/n8code-create-${name}.log"
  local pid i
  rm -f "$log_file"
  ( incus init "$image" "$name" -p "$profile" --quiet >"$log_file" 2>&1 ) &
  pid=$!
  i=0
  while [ "$i" -lt 600 ]; do
    if incus info "$name" >/dev/null 2>&1; then
      # The database row can exist just before the rootfs is complete.
      sleep 1
      break
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
    i=$((i + 1))
  done
  if ! incus info "$name" >/dev/null 2>&1; then
    wait "$pid" 2>/dev/null || true
    [ -s "$log_file" ] && cat "$log_file" >&2
    return 1
  fi
  for i in 1 2 3 4 5; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  return 0
}

usage() {
  cat <<'EOF'
Usage: install-incus-host.sh [options]

Options:
  --engine-dir PATH       Public engine checkout used to build the image
  --image-name NAME       Image alias (default: n8code)
  --image-version VERSION Published image version (written to host.env)
  --image-fingerprint FP   Published image fingerprint (written to host.env)
  --image-sha256 SHA      Published image tarball sha256
  --image-url URL         Published image URL for future updates
  --no-image              Install the host runtime without a golden image
  --site-image-file PATH  Optional n8code-site image tarball
  --site-image-remote REM Incus remote image for n8code-site
  --site-image-name NAME  Site/edge image alias (default: n8code-site)
  --site-image-version V  Published site image version
  --site-image-fingerprint FP  Published site image fingerprint
  --site-image-sha256 SHA Published site image sha256
  --site-image-url URL    Published site image URL
  --site-profile NAME     Site/edge profile (default: n8code-site)
  --site-edge-port PORT   Host port for the shared-mode edge (default: 8090)
  --edge-mode MODE        auto, direct, shared or off (default: auto)
  --edge-container NAME   Edge container name (default: n8code-edge)
  --control-plane URL     Control plane URL (default: https://api.sg.n8code.com)
  --profile NAME          Instance profile (default: n8code-ws)
  --pool NAME             Storage pool (default: fast)
  --pool-size SIZE        Initial loop image size (default: 30G)
  --pool-path PATH        Loop image path (default: /var/lib/incus/fast.img)
  --ssh-user NAME         App SSH user (default: n8code)
  --ssh-pubkey-file PATH  Public key for the app user
  --ssh-pubkey KEY        Public key text (alternative to --ssh-pubkey-file)
  --admin-cidr CIDR       Extra fail2ban ignoreip entry (repeatable with commas)
  --skip-fail2ban         Do not install/configure fail2ban
  --no-forward-unit       Do not install the Incus bridge FORWARD unit
  --update                Re-apply the profile/units/user to an existing host
  --yes                   Non-interactive
  -h, --help              Show this help

Environment equivalents use the N8CODE_ prefix, for example N8CODE_POOL_SIZE=40G.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --engine-dir) ENGINE_DIR="$2"; shift 2 ;;
    --image-name) IMAGE_NAME="$2"; shift 2 ;;
    --image-version) IMAGE_VERSION="$2"; shift 2 ;;
    --image-fingerprint) IMAGE_FINGERPRINT="$2"; shift 2 ;;
    --image-sha256) IMAGE_SHA256="$2"; shift 2 ;;
    --no-image) NO_IMAGE=1; shift ;;
    --site-image-file) SITE_IMAGE_FILE="$2"; shift 2 ;;
    --site-image-remote) SITE_IMAGE_REMOTE="$2"; shift 2 ;;
    --site-image-name) SITE_IMAGE_NAME="$2"; shift 2 ;;
    --site-image-version) SITE_IMAGE_VERSION="$2"; shift 2 ;;
    --site-image-fingerprint) SITE_IMAGE_FINGERPRINT="$2"; shift 2 ;;
    --site-image-sha256) SITE_IMAGE_SHA256="$2"; shift 2 ;;
    --site-image-url) SITE_IMAGE_URL="$2"; shift 2 ;;
    --site-profile) SITE_PROFILE="$2"; shift 2 ;;
    --site-edge-port) SITE_EDGE_PORT="$2"; shift 2 ;;
    --edge-mode) EDGE_MODE="$2"; shift 2 ;;
    --edge-container) EDGE_CONTAINER="$2"; shift 2 ;;
    --control-plane) CONTROL_PLANE="$2"; shift 2 ;;
    --profile) PROFILE_NAME="$2"; shift 2 ;;
    --pool) POOL_NAME="$2"; shift 2 ;;
    --pool-size) POOL_SIZE="$2"; shift 2 ;;
    --pool-path) POOL_PATH="$2"; shift 2 ;;
    --ssh-user) SSH_USER="$2"; shift 2 ;;
    --ssh-pubkey-file) SSH_PUBKEY_FILE="$2"; shift 2 ;;
    --ssh-pubkey) SSH_PUBKEY="$2"; shift 2 ;;
    --admin-cidr) ADMIN_CIDR="$2"; shift 2 ;;
    --skip-fail2ban) ENABLE_FAIL2BAN=0; shift ;;
    --no-forward-unit) ENABLE_FORWARD_UNIT=0; shift ;;
    --update) UPDATE=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

# `api.n8code.com` was the pre-regional alias. Map it to the canonical
# Singapore API so a host update rewrites /etc/n8code/host.env.
CONTROL_PLANE="${CONTROL_PLANE/https:\/\/api.n8code.com/https:\/\/api.sg.n8code.com}"

# The golden image alias is now `n8code`. Existing host.env files still carry
# `n8code-workspace`; migrate the name here so a first update rolls forward.
if [ "$IMAGE_NAME" = "$LEGACY_IMAGE_NAME" ]; then
  log "Migrating legacy image alias ${LEGACY_IMAGE_NAME} to n8code"
  IMAGE_NAME="n8code"
fi

[ "$(id -u)" -eq 0 ] || die "Run as root (sudo)."
. /etc/os-release

# ---------------------------------------------------------------------------
# Distribution support
# ---------------------------------------------------------------------------
# Three package families are supported. The storage pool picks btrfs where the
# kernel has it and LVM-thin where it does not (the RHEL family dropped btrfs).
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
case "$DISTRO_FAMILY" in
  rhel) POOL_DRIVER="lvm" ;;
  *) POOL_DRIVER="btrfs" ;;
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
if [ -z "$SSH_PUBKEY" ]; then
  LEGACY_KEY_FILE="$(find /home -mindepth 3 -maxdepth 3 -path '*/.ssh/authorized_keys' -type f 2>/dev/null | head -1)"
  if [ -n "$LEGACY_KEY_FILE" ]; then
    SSH_PUBKEY="$(head -1 "$LEGACY_KEY_FILE")"
  fi
fi
[ -n "$SSH_PUBKEY" ] || die "Provide --ssh-pubkey-file or --ssh-pubkey for the ${SSH_USER} user."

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
    pkg_install ca-certificates curl gnupg lsb-release jq python3-minimal \
      btrfs-progs util-linux iptables iproute2 \
      openssh-server fail2ban systemd
    ;;
  rhel)
    # No btrfs in the RHEL kernel: the pool is LVM-thin, so lvm2 is required.
    pkg_install ca-certificates curl gnupg2 jq util-linux lvm2 \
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
    pkg_install ca-certificates curl gnupg jq btrfs-progs util-linux lvm2 \
      iptables iproute2 openssh fail2ban systemd \
      || die "Could not install the base packages with pacman."
    ;;
esac
case "$DISTRO_FAMILY" in
  debian)
    install -d -m 0755 /etc/apt/keyrings
    if [ ! -s /etc/apt/keyrings/zabbly.gpg ]; then
      curl -fsSL https://pkgs.zabbly.com/key.asc \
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
# N8code uses fail2ban only; firewalls are managed by the host operator.
systemctl disable --now ufw 2>/dev/null || true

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

# ---------------------------------------------------------------------------
# Incus init (bridge + default profile)
# ---------------------------------------------------------------------------
if ! incus network show incusbr0 >/dev/null 2>&1; then
  log "Initializing Incus (minimal: incusbr0 + default profile)"
  incus admin init --minimal
else
  log "Incus network incusbr0 already exists; leaving default config alone"
fi

# ---------------------------------------------------------------------------
# Storage pool: btrfs loop where the kernel has btrfs, LVM-thin otherwise
# ---------------------------------------------------------------------------
mkdir -p "$(dirname "$POOL_PATH")"
if [ ! -f "$POOL_PATH" ]; then
  # Never create a loop file bigger than the host can hold: a 30G default on a
  # 20G disk is a sparse file that fills the root filesystem the moment the pool
  # is used. Clamp to the same ceiling grow_pool uses.
  pool_size_kb() {
    case "$POOL_SIZE" in
      *[Gg]) echo $(( ${POOL_SIZE%[Gg]} * 1024 * 1024 )) ;;
      *[Mm]) echo $(( ${POOL_SIZE%[Mm]} * 1024 )) ;;
      *) echo $(( POOL_SIZE * 1024 * 1024 )) ;;
    esac
  }
  initial_kb="$(pool_size_kb)"
  disk_total_kb="$(df -Pk / | awk 'NR==2 {print $2}')"
  disk_avail_kb="$(df -Pk / | awk 'NR==2 {print $4}')"
  cap_kb=$(( disk_total_kb * 80 / 100 ))
  headroom_kb=$(( disk_avail_kb - POOL_RESERVE_GB * 1024 * 1024 ))
  [ "$headroom_kb" -lt "$cap_kb" ] && cap_kb="$headroom_kb"
  if [ "$cap_kb" -lt "$initial_kb" ]; then
    warn "Disk is small: capping the workspace pool at $((cap_kb / 1024 / 1024))G instead of ${POOL_SIZE}"
    initial_kb="$cap_kb"
  fi
  if [ "$initial_kb" -lt $(( 5 * 1024 * 1024 )) ]; then
    die "Not enough free disk for a workspace pool: $((initial_kb / 1024 / 1024))G available after the ${POOL_RESERVE_GB}G host reserve."
  fi
  log "Creating $((initial_kb / 1024 / 1024))G sparse ${POOL_DRIVER} image at ${POOL_PATH}"
  truncate -s "${initial_kb}K" "$POOL_PATH"
fi

if losetup -j "$POOL_PATH" | grep -q .; then
  LOOP_DEVICE="$(losetup -j "$POOL_PATH" | cut -d: -f1 | head -1)"
else
  LOOP_DEVICE="$(losetup --find --show "$POOL_PATH")"
fi
log "Loop device: ${LOOP_DEVICE} -> ${POOL_PATH}"

if incus storage list --format csv -c n | grep -qx "$POOL_NAME"; then
  log "Storage pool ${POOL_NAME} already exists"
else
  # Wait for the daemon to finish `admin init` before adding a second pool: a
  # fresh host is still creating its default profile and pool, and a create that
  # races the init fails with a transient error. `storage show default` only
  # succeeds once that transaction is committed.
  for _ in $(seq 1 90); do
    incus storage show default >/dev/null 2>&1 && break
    sleep 1
  done
  log "Creating ${POOL_DRIVER} pool ${POOL_NAME}"
  create_error=""
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    # The Incus storage-create CLI can stay attached after the pool is created;
    # tolerate a timeout and verify the result afterwards.
    if [ "$POOL_DRIVER" = "lvm" ]; then
      # Incus 6.x mishandles a raw block device for the LVM driver ("Failed to
      # wipe headers from disk \"<pool>\""), so create the volume group here and
      # let Incus own the thin pool inside it.
      pvcreate -y "$LOOP_DEVICE" >/dev/null 2>&1 || true
      vgcreate "$LVM_VG" "$LOOP_DEVICE" >/dev/null 2>&1 || true
      create_error="$(timeout 300 incus storage create "$POOL_NAME" lvm \
        "source=${LVM_VG}" lvm.thinpool_name=n8code 2>&1)" || true
    else
      create_error="$(timeout 300 incus storage create "$POOL_NAME" btrfs \
        "source=${LOOP_DEVICE}" source.wipe=true 2>&1)" || true
    fi
    if incus storage list --format csv -c n | grep -qx "$POOL_NAME"; then
      create_error=""
      break
    fi
    warn "Pool ${POOL_NAME} create attempt ${attempt}/3 did not land: ${create_error##*$'\n'}"
    sleep 5
  done
  incus storage list --format csv -c n | grep -qx "$POOL_NAME" \
    || die "Storage pool ${POOL_NAME} was not created: ${create_error:-unknown error}. Check: incus storage list; journalctl -u incus"
fi
# Thin pools need a volume size ceiling so Incus can allocate workspace rootfs
# volumes; the btrfs driver sizes them from the filesystem instead.
if [ "$POOL_DRIVER" = "lvm" ]; then
  incus storage set "$POOL_NAME" volume.size 20GiB >/dev/null 2>&1 || true
  incus storage set "$POOL_NAME" volume.block.filesystem ext4 >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------------------
# Grow the btrfs loop pool into the host's unused disk
# ---------------------------------------------------------------------------
# The original 30G loop image left most VPS disks unused. Grow it on every
# install and update, always leaving a host reserve and never shrinking.
# `truncate` only extends the sparse loop file; btrfs allocates the new blocks
# as they are written. Existing containers and their data are untouched.
grow_pool() {
  local loopdev mountpoint current_kb avail_kb total_kb reserve_kb grow_kb target_kb cap_kb
  [ -f "$POOL_PATH" ] || return 0
  loopdev="$(losetup -j "$POOL_PATH" | cut -d: -f1 | head -1)"
  [ -n "$loopdev" ] || return 0
  mountpoint="/var/lib/incus/storage-pools/${POOL_NAME}"
  [ -d "$mountpoint" ] || return 0
  current_kb=$(( $(stat -c%s "$POOL_PATH") / 1024 ))
  avail_kb=$(df -Pk / | awk 'NR==2 {print $4}')
  total_kb=$(df -Pk / | awk 'NR==2 {print $2}')
  reserve_kb=$(( POOL_RESERVE_GB * 1024 * 1024 ))
  grow_kb=$(( avail_kb - reserve_kb ))
  if [ "$grow_kb" -le 0 ]; then
    warn "Storage pool growth skipped: $((avail_kb / 1024 / 1024))G free on /, reserve ${POOL_RESERVE_GB}G"
    return 0
  fi
  target_kb=$(( current_kb + grow_kb ))
  cap_kb=$(( total_kb * 80 / 100 ))
  [ "$target_kb" -gt "$cap_kb" ] && target_kb="$cap_kb"
  if [ "$target_kb" -le "$current_kb" ]; then
    return 0
  fi
  log "Growing storage pool ${POOL_NAME} from $((current_kb / 1024 / 1024))G to $((target_kb / 1024 / 1024))G"
  truncate -s "${target_kb}K" "$POOL_PATH" || { warn "Could not extend ${POOL_PATH}"; return 0; }
  losetup -c "$loopdev" 2>/dev/null || true
  if [ "$POOL_DRIVER" = "lvm" ]; then
    # Extend the backing PV, then the thin pool the pool uses.
    pvresize "$loopdev" >/dev/null 2>&1 || { warn "Could not resize the LVM PV on ${loopdev}"; return 0; }
    local vg thin
    vg="$(incus storage get "$POOL_NAME" source 2>/dev/null || echo "$LVM_VG")"
    thin="$(incus storage get "$POOL_NAME" lvm.thinpool_name 2>/dev/null || echo n8code)"
    if [ -n "$vg" ]; then
      lvextend -l +100%FREE "/dev/${vg}/${thin}" >/dev/null 2>&1 \
        || warn "Could not grow the ${vg}/${thin} thin pool"
    fi
    df -h "$mountpoint" 2>/dev/null | tail -1 || true
    return 0
  fi
  if ! btrfs filesystem resize max "$mountpoint" >/dev/null 2>&1; then
    warn "Could not grow btrfs on ${mountpoint}"
    return 0
  fi
  df -h "$mountpoint" | tail -1
}
grow_pool || warn "Storage pool growth failed; continuing with the current size"

# ---------------------------------------------------------------------------
# n8code-ws profile
# ---------------------------------------------------------------------------
if ! incus profile show "$PROFILE_NAME" >/dev/null 2>&1; then
  incus profile create "$PROFILE_NAME"
fi
# No process/thread ceiling. The old 1024-task cap made fork()/posix_spawn
# fail with EAGAIN once a desktop, a Next dev server and an agent overlapped.
# Unset rather than a larger number so the workspace follows the host limit.
incus profile unset "$PROFILE_NAME" limits.processes 2>/dev/null || true
# Workspaces created before the profile rename still use cloud9-ws. Clear the
# legacy ceiling too so re-running the installer fixes them, not only new ones.
if [ "$PROFILE_NAME" != "cloud9-ws" ] && incus profile show cloud9-ws >/dev/null 2>&1; then
  incus profile unset cloud9-ws limits.processes 2>/dev/null || true
fi
incus profile set "$PROFILE_NAME" security.nesting=true
# CRIU checkpoint/restore needs CAP_SYS_ADMIN in the host user namespace and
# no seccomp filter on the CRIU process. This makes workspace root effectively
# host root; only enable it on single-tenant hosts whose workspaces are trusted
# with the VPS. See plans/project-agents.md.
incus profile set "$PROFILE_NAME" security.privileged=true
incus profile set "$PROFILE_NAME" security.syscalls.deny_default=false
# Do not set security.syscalls.intercept.* here: any interception rule forces
# Incus to install a seccomp profile, which blocks CRIU checkpoint/restore.

if incus profile device get "$PROFILE_NAME" root pool >/dev/null 2>&1; then
  incus profile device set "$PROFILE_NAME" root pool="$POOL_NAME"
else
  incus profile device add "$PROFILE_NAME" root disk path=/ pool="$POOL_NAME"
fi
if incus profile device get "$PROFILE_NAME" eth0 network >/dev/null 2>&1; then
  incus profile device set "$PROFILE_NAME" eth0 network=incusbr0
  incus profile device set "$PROFILE_NAME" eth0 name=eth0 2>/dev/null || true
else
  incus profile device add "$PROFILE_NAME" eth0 nic network=incusbr0 name=eth0
fi

# Android AVDs need /dev/kvm. The device is added only when the host actually
# exposes it: a profile referencing a missing unix-char node makes every
# workspace on that host fail to start. Nested virtualization is not available
# on every VPS (the Contabo host is itself a KVM guest without vmx/svm), so the
# Android panel falls back to an explicitly-labelled software mode there.
if [ -c /dev/kvm ]; then
  if incus profile device get "$PROFILE_NAME" kvm path >/dev/null 2>&1; then
    incus profile device set "$PROFILE_NAME" kvm source=/dev/kvm 2>/dev/null || true
    incus profile device set "$PROFILE_NAME" kvm path=/dev/kvm 2>/dev/null || true
    incus profile device set "$PROFILE_NAME" kvm mode=0666 2>/dev/null || true
  else
    incus profile device add "$PROFILE_NAME" kvm unix-char path=/dev/kvm source=/dev/kvm mode=0666
  fi
  log "Passing /dev/kvm into the ${PROFILE_NAME} profile"
else
  warn "No /dev/kvm on this host. Android AVDs will be limited to slow software emulation."
fi

# ---------------------------------------------------------------------------
# Boot persistence: btrfs loop before Incus, bridge forwarding after Docker
# ---------------------------------------------------------------------------
cat > /etc/systemd/system/n8code-incus-fast-loop.service <<EOF
[Unit]
Description=Attach the ${POOL_DRIVER} loop image for the Incus ${POOL_NAME} storage pool
DefaultDependencies=no
After=local-fs.target
Before=incus.socket incus.service incus-startup.service
Requires=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
# Incus stores the filesystem or LVM UUID as the pool source, so any free loop
# device is fine. Do not pin /dev/loopN across reboots.
ExecStart=/bin/bash -c 'if losetup -j ${POOL_PATH} | grep -q .; then exit 0; fi; exec losetup --find --show ${POOL_PATH}'

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/sysctl.d/99-n8code-incus.conf <<'EOF'
net.ipv4.ip_forward = 1
EOF
sysctl --system >/dev/null

if [ "$ENABLE_FORWARD_UNIT" = "1" ]; then
  cat > /etc/systemd/system/n8code-incus-forward.service <<'EOF'
[Unit]
Description=Allow forwarding for the Incus bridge (Docker sets FORWARD policy DROP)
After=network-online.target docker.service incus.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash -c 'IPT=$(command -v iptables || echo /usr/sbin/iptables); $IPT -C FORWARD -i incusbr0 -j ACCEPT 2>/dev/null || $IPT -I FORWARD 1 -i incusbr0 -j ACCEPT; $IPT -C FORWARD -o incusbr0 -j ACCEPT 2>/dev/null || $IPT -I FORWARD 1 -o incusbr0 -j ACCEPT'

[Install]
WantedBy=multi-user.target
EOF
fi

systemctl daemon-reload
systemctl enable --now n8code-incus-fast-loop.service
if [ "$ENABLE_FORWARD_UNIT" = "1" ]; then
  systemctl enable --now n8code-incus-forward.service
  systemd-analyze verify n8code-incus-fast-loop.service n8code-incus-forward.service 2>/dev/null || true
else
  systemd-analyze verify n8code-incus-fast-loop.service 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Golden image
# ---------------------------------------------------------------------------
CURRENT_FP=""
IMAGE_PRESENT=0
if incus image alias list --format csv | cut -d, -f1 | grep -qx "$IMAGE_NAME"; then
  CURRENT_FP="$(incus image alias list --format csv | awk -F, -v n="$IMAGE_NAME" '$1==n{print $2; exit}')"
  IMAGE_PRESENT=1
  log "Image alias ${IMAGE_NAME} already exists (${CURRENT_FP:0:12})"
elif incus image alias list --format csv | cut -d, -f1 | grep -Eq -- '-workspace$'; then
  # Rename compatibility: adopt a pre-rename alias instead of rebuilding.
  OLD_FINGERPRINT="$(incus image alias list --format csv | awk -F, '$1 ~ /-workspace$/ {print $2; exit}')"
  [ -n "$OLD_FINGERPRINT" ] || die "A legacy workspace image alias exists but has no fingerprint"
  log "Creating ${IMAGE_NAME} alias for existing image ${OLD_FINGERPRINT}"
  incus image alias create "$IMAGE_NAME" "$OLD_FINGERPRINT"
  CURRENT_FP="$OLD_FINGERPRINT"
  IMAGE_PRESENT=1
fi

# ---------------------------------------------------------------------------
# Golden image: built on this host from official upstream sources
# ---------------------------------------------------------------------------
# There is no downloadable image. The build script installs every package from
# its own upstream repository and the workspace files from this repository, so
# the customer can read exactly what runs. `n8code update` rebuilds it explicitly
# before calling this script with --update.
if [ "$NO_IMAGE" = "1" ]; then
  log "Skipping the workspace image (--no-image)"
elif [ "$IMAGE_PRESENT" = "1" ]; then
  log "Image ${IMAGE_NAME} is already built; skipping the build"
else
  [ -x "$ENGINE_DIR/scripts/build-image.sh" ]     || die "Image build script missing at ${ENGINE_DIR}/scripts/build-image.sh"
  log "Building the workspace image from official sources (this takes a few minutes)"
  N8CODE_IMAGE_ALIAS="$IMAGE_NAME"   N8CODE_EXPORT_PATH=""     bash "$ENGINE_DIR/scripts/build-image.sh" >&2
  incus image alias list --format csv | cut -d, -f1 | grep -qx "$IMAGE_NAME"     || die "The image build did not publish ${IMAGE_NAME}"
  CURRENT_FP="$(incus image alias list --format csv | awk -F, -v n="$IMAGE_NAME" '$1==n{print $2; exit}')"
  IMAGE_PRESENT=1
fi

if [ "$IMAGE_PRESENT" = "1" ]; then
  incus image list "$IMAGE_NAME" --format csv -c l,f,s
fi

# The source image carries an expiry date. A golden image must not disappear
# a few weeks after import.
if [ "$IMAGE_PRESENT" = "1" ] && incus image show "$IMAGE_NAME" | grep -q '^expires_at: [0-9]'; then
  log "Extending image expiry"
  incus image show "$IMAGE_NAME" \
    | sed 's/^expires_at:.*/expires_at: 2099-01-01T00:00:00Z/' \
    | incus image edit "$IMAGE_NAME" \
    || warn "Could not extend expires_at; run: incus image edit ${IMAGE_NAME}"
fi

# Remove the pre-rename alias after the new one exists. Deleting an alias does
# not delete the image or any container created from it.
if [ "$IMAGE_NAME" != "$LEGACY_IMAGE_NAME" ] \
  && incus image alias list --format csv | cut -d, -f1 | grep -qx "$LEGACY_IMAGE_NAME"; then
  log "Removing legacy image alias ${LEGACY_IMAGE_NAME}"
  incus image alias delete "$LEGACY_IMAGE_NAME" \
    || warn "Could not delete legacy alias ${LEGACY_IMAGE_NAME}"
fi

# Remove untagged image templates left behind by the alias migration. Containers
# keep their own rootfs volumes, so this never deletes a workspace or its data.
incus image list --format csv -c l,f 2>/dev/null \
  | awk -F, '$1 == "" && $2 != "" {print $2}' \
  | while read -r stale_fp; do
      [ -n "$stale_fp" ] && incus image delete "$stale_fp" >/dev/null 2>&1 || true
    done

# ---------------------------------------------------------------------------
# Site runtime image, profile and per-host edge router
# ---------------------------------------------------------------------------
# These are optional on a host update: a control plane that has not published
# the site image yet must still be able to update workspace hosts. When the
# image is present, the edge container and the site profile are created and
# kept current. Per-site containers are created by the private control plane
# from the same image.
if [ -n "$SITE_IMAGE_FILE" ] && [ -f "$SITE_IMAGE_FILE" ]; then
  CURRENT_SITE_FP="$(incus image list "$SITE_IMAGE_NAME" --format json 2>/dev/null | jq -r '.[0].fingerprint // empty' 2>/dev/null || true)"
  if [ -n "$SITE_IMAGE_FINGERPRINT" ] && [ "$CURRENT_SITE_FP" = "$SITE_IMAGE_FINGERPRINT" ]; then
    log "Site image ${SITE_IMAGE_NAME} is already installed"
  else
    log "Importing site image ${SITE_IMAGE_FILE}"
    timeout 900 incus image import "$SITE_IMAGE_FILE" --alias "$SITE_IMAGE_NAME" --reuse \
      || warn "Site image import failed; site hosting stays disabled on this host"
    incus image show "$SITE_IMAGE_NAME" 2>/dev/null \
      | sed 's/^expires_at:.*/expires_at: 2099-01-01T00:00:00Z/' \
      | incus image edit "$SITE_IMAGE_NAME" >/dev/null 2>&1 || true
  fi
elif [ -n "$SITE_IMAGE_REMOTE" ]; then
  if ! incus image alias list --format csv | cut -d, -f1 | grep -qx "$SITE_IMAGE_NAME"; then
    log "Copying site image from ${SITE_IMAGE_REMOTE}"
    incus image copy "$SITE_IMAGE_REMOTE" local: --alias "$SITE_IMAGE_NAME" \
      || warn "Could not copy the site image; site hosting stays disabled"
  fi
fi

if incus image alias list --format csv | cut -d, -f1 | grep -qx "$SITE_IMAGE_NAME"; then
  SITE_IMAGE_AVAILABLE=1
  ACTUAL_SITE_FP="$(incus image list "$SITE_IMAGE_NAME" --format json | jq -r '.[0].fingerprint // empty')"
  [ -n "$ACTUAL_SITE_FP" ] && SITE_IMAGE_FINGERPRINT="$ACTUAL_SITE_FP"
  log "Site runtime image ${SITE_IMAGE_NAME} ready (${SITE_IMAGE_FINGERPRINT:0:12})"

  if ! incus profile show "$SITE_PROFILE" >/dev/null 2>&1; then
    incus profile create "$SITE_PROFILE"
  fi
  # Site containers and the edge router are unprivileged. They do not need
  # Docker, KVM, CRIU or the workspace profile. The control plane may override
  # CPU/RAM per site container, but the default keeps a static site small.
  incus profile set "$SITE_PROFILE" limits.cpu=1
  incus profile set "$SITE_PROFILE" limits.memory=256MiB
  incus profile set "$SITE_PROFILE" security.nesting=false
  incus profile set "$SITE_PROFILE" security.privileged=false
  if incus profile device get "$SITE_PROFILE" root pool >/dev/null 2>&1; then
    incus profile device set "$SITE_PROFILE" root pool="$POOL_NAME"
    incus profile device set "$SITE_PROFILE" root size=2GB
  else
    incus profile device add "$SITE_PROFILE" root disk path=/ pool="$POOL_NAME" size=2GB
  fi
  if incus profile device get "$SITE_PROFILE" eth0 network >/dev/null 2>&1; then
    incus profile device set "$SITE_PROFILE" eth0 network=incusbr0
  else
    incus profile device add "$SITE_PROFILE" eth0 nic network=incusbr0 name=eth0
  fi

  if [ "$EDGE_MODE" = "auto" ]; then
    if ss -ltnH 'sport = :80' 2>/dev/null | grep -q . \
      || ss -ltnH 'sport = :443' 2>/dev/null | grep -q .; then
      EDGE_MODE="shared"
    else
      EDGE_MODE="direct"
    fi
  fi
  case "$EDGE_MODE" in
    direct|shared|off) ;;
    *) die "Invalid --edge-mode '${EDGE_MODE}' (use auto, direct, shared or off)" ;;
  esac
  EDGE_MODE_ACTUAL="$EDGE_MODE"

  if [ "$EDGE_MODE" = "off" ]; then
    log "Edge router disabled by --edge-mode off"
  else
    EDGE_EXISTED=0
    if incus info "$EDGE_CONTAINER" >/dev/null 2>&1; then
      EDGE_EXISTED=1
      EXISTING_EDGE_FP="$(incus config get "$EDGE_CONTAINER" user.n8code.site_image_fingerprint 2>/dev/null || true)"
      if [ -n "$SITE_IMAGE_FINGERPRINT" ] && [ -n "$EXISTING_EDGE_FP" ] && [ "$EXISTING_EDGE_FP" != "$SITE_IMAGE_FINGERPRINT" ]; then
        log "Recreating ${EDGE_CONTAINER} for site image ${SITE_IMAGE_FINGERPRINT:0:12}"
        incus file pull "$EDGE_CONTAINER/etc/n8code/routes.json" /tmp/n8code-edge-routes.json >/dev/null 2>&1 || true
        incus stop "$EDGE_CONTAINER" >/dev/null 2>&1 || true
        incus delete --force "$EDGE_CONTAINER" >/dev/null 2>&1 || true
        EDGE_EXISTED=0
      fi
    fi

    if [ "$EDGE_EXISTED" = "0" ]; then
      log "Creating ${EDGE_CONTAINER} from ${SITE_IMAGE_NAME} (${EDGE_MODE} mode)"
      create_instance_from_image "$SITE_IMAGE_NAME" "$EDGE_CONTAINER" "$SITE_PROFILE" \
        || die "Could not create ${EDGE_CONTAINER}"
      # The create helper returns as soon as the instance exists, but Incus can
      # still be committing the create operation. Wait before touching config
      # or starting it, otherwise the first call fails with "Instance is busy".
      for _ in $(seq 1 60); do
        incus config show "$EDGE_CONTAINER" >/dev/null 2>&1 && break
        sleep 2
      done
      incus config set "$EDGE_CONTAINER" boot.autostart=true >/dev/null 2>&1         || warn "Could not mark ${EDGE_CONTAINER} for autostart"
      incus config set "$EDGE_CONTAINER" user.n8code.role=edge >/dev/null 2>&1 || true
      incus config set "$EDGE_CONTAINER" user.n8code.site_image_fingerprint "$SITE_IMAGE_FINGERPRINT" >/dev/null 2>&1 || true
    fi

    for _ in $(seq 1 30); do
      incus start "$EDGE_CONTAINER" >/dev/null 2>&1 && break
      sleep 2
    done
    timeout 30 incus exec "$EDGE_CONTAINER" -- systemctl is-system-running --wait >/dev/null 2>&1 || true
    if [ -s /tmp/n8code-edge-routes.json ]; then
      incus file push /tmp/n8code-edge-routes.json "$EDGE_CONTAINER/etc/n8code/routes.json" >/dev/null 2>&1 || true
      rm -f /tmp/n8code-edge-routes.json
    fi

    EDGE_ASK_HOST="127.0.0.1"
    [ "$EDGE_MODE" = "shared" ] && EDGE_ASK_HOST="0.0.0.0"
    incus exec "$EDGE_CONTAINER" -- bash -c \
      "printf 'N8CODE_EDGE_ASK_HOST=%s\\n' '${EDGE_ASK_HOST}' > /etc/n8code/edge.env; chown root:n8code /etc/n8code/edge.env; chmod 0644 /etc/n8code/edge.env" \
      >/dev/null 2>&1 || true

    if [ "$EDGE_MODE" = "direct" ]; then
      incus exec "$EDGE_CONTAINER" -- systemctl enable --now n8code-edge.service n8code-edge-caddy.service >/dev/null 2>&1 || warn "Could not enable the edge services"
      if incus config device get "$EDGE_CONTAINER" http listen >/dev/null 2>&1; then
        incus config device set "$EDGE_CONTAINER" http listen=tcp:0.0.0.0:80 connect=tcp:127.0.0.1:80
      else
        incus config device add "$EDGE_CONTAINER" http proxy listen=tcp:0.0.0.0:80 connect=tcp:127.0.0.1:80
      fi
      if incus config device get "$EDGE_CONTAINER" https listen >/dev/null 2>&1; then
        incus config device set "$EDGE_CONTAINER" https listen=tcp:0.0.0.0:443 connect=tcp:127.0.0.1:443
      else
        incus config device add "$EDGE_CONTAINER" https proxy listen=tcp:0.0.0.0:443 connect=tcp:127.0.0.1:443
      fi
    else
      incus exec "$EDGE_CONTAINER" -- systemctl disable --now n8code-edge-caddy.service >/dev/null 2>&1 || true
      incus exec "$EDGE_CONTAINER" -- systemctl enable --now n8code-edge.service >/dev/null 2>&1 || warn "Could not enable the edge router"
      incus config device remove "$EDGE_CONTAINER" http >/dev/null 2>&1 || true
      incus config device remove "$EDGE_CONTAINER" https >/dev/null 2>&1 || true
    fi
    # Pick up edge.env changes (ask host, port) on an already-running container.
    incus exec "$EDGE_CONTAINER" -- systemctl restart n8code-edge.service >/dev/null 2>&1 || true

    EDGE_IP="$(incus list "$EDGE_CONTAINER" --format json 2>/dev/null | jq -r '.[0].state.network.eth0.addresses[]? | select(.family=="inet") | .address' | head -1 || true)"
    if [ "$EDGE_MODE" = "shared" ]; then
      log "Edge router is in shared mode on ${EDGE_IP:-<container ip>}:8080; point the host front proxy at it"
    else
      log "Edge router owns host 80/443 (direct mode)"
    fi

    # Stable front-proxy endpoints for the two shared hosts.
    # OVH Singapore: Caddy lives inside n8code-cp. An Incus proxy device on
    # that container exposes 127.0.0.1:8080 inside the container and forwards
    # to the host's edge router.
    if [ -n "$EDGE_IP" ] && incus info n8code-cp >/dev/null 2>&1; then
      if incus config device get n8code-cp n8code-sites listen >/dev/null 2>&1; then
        incus config device set n8code-cp n8code-sites listen=tcp:127.0.0.1:8080 connect=tcp:${EDGE_IP}:8080 bind=instance \
          || warn "Could not update the n8code-cp site-edge proxy device"
      else
        incus config device add n8code-cp n8code-sites proxy listen=tcp:127.0.0.1:8080 connect=tcp:${EDGE_IP}:8080 bind=instance \
          || warn "Could not add the n8code-cp site-edge proxy device"
      fi
    fi

    # Contabo Europe: Caddy runs in the apiraven Docker network and reaches the
    # host through that network's gateway. Docker's default bridge (docker0)
    # already uses 8080 for the apiraven gateway, so the edge gets its own port
    # and the Caddy catch-all points there.
    CADDY_GATEWAY=""
    if command -v docker >/dev/null 2>&1 && docker inspect apiraven-caddy >/dev/null 2>&1; then
      CADDY_GATEWAY="$(docker inspect apiraven-caddy --format '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' 2>/dev/null | head -1)"
    fi
    if [ -z "$CADDY_GATEWAY" ]; then
      CADDY_GATEWAY="$(ip -4 addr show docker0 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1 || true)"
    fi
    if [ -n "$EDGE_IP" ] && [ -n "${CADDY_GATEWAY:-}" ]; then
      if incus config device get "$EDGE_CONTAINER" sites-proxy listen >/dev/null 2>&1; then
        incus config device set "$EDGE_CONTAINER" sites-proxy listen=tcp:${CADDY_GATEWAY}:${SITE_EDGE_PORT} connect=tcp:127.0.0.1:8080 \
          || warn "Could not update the Docker-gateway site proxy"
      else
        incus config device add "$EDGE_CONTAINER" sites-proxy proxy listen=tcp:${CADDY_GATEWAY}:${SITE_EDGE_PORT} connect=tcp:127.0.0.1:8080 \
          || warn "Could not add the Docker-gateway site proxy"
      fi
    fi

    # Contabo's shared apiraven Caddy has an n8code catch-all block for
    # previews. Point that block at the edge router so customer domains reach
    # their site containers. The preview wildcard has its own block and keeps
    # proxying to 8788. Validate before reloading; restore on failure.
    if [ -f /opt/apiraven/Caddyfile ] && command -v docker >/dev/null 2>&1 \
      && docker inspect apiraven-caddy >/dev/null 2>&1; then
      CADDYFILE=/opt/apiraven/Caddyfile
      CADDY_BACKUP="${CADDYFILE}.bak-sites-$(date +%Y%m%d-%H%M%S)"
      cp -a "$CADDYFILE" "$CADDY_BACKUP"
      SITE_EDGE_TARGET="${CADDY_GATEWAY}:${SITE_EDGE_PORT}"
      if python3 - "$CADDYFILE" "$SITE_EDGE_TARGET" <<'PY'
import re
import sys

path = sys.argv[1]
target = sys.argv[2]
text = open(path, encoding="utf-8").read()
marker = "# n8code preview on-demand"
start = text.find(marker)
if start < 0:
    sys.exit(0)
block_start = text.find("https:// {", start)
if block_start < 0:
    sys.exit(1)
block_end = text.find("\n}", block_start)
if block_end < 0:
    sys.exit(1)
block = text[block_start : block_end + 2]
if f"reverse_proxy {target}" in block:
    sys.exit(0)
new, count = re.subn(
    r"(?m)^(\s*)reverse_proxy\s+\S+",
    lambda match: f"{match.group(1)}reverse_proxy {target}",
    block,
    count=1,
)
if count == 0:
    sys.exit(1)
open(path, "w", encoding="utf-8", newline="\n").write(
    text[:block_start] + new + text[block_end + 2 :]
)
PY
      then
        if docker exec apiraven-caddy caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
          docker exec apiraven-caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 \
            || docker restart apiraven-caddy >/dev/null 2>&1 || true
          log "Pointed the Contabo n8code Caddy catch-all at the edge router"
        else
          cp -a "$CADDY_BACKUP" "$CADDYFILE"
          warn "Caddy rejected the site-edge fallback; restored the previous Caddyfile"
        fi
      else
        log "Contabo n8code Caddy catch-all already targets the edge router (or was not found)"
      fi
    fi
  fi
else
  warn "No ${SITE_IMAGE_NAME} image; site hosting and the edge router are disabled on this host"
fi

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
if ! grep -qxF "$SSH_PUBKEY" "${SSH_HOME}/.ssh/authorized_keys"; then
  printf '%s\n' "$SSH_PUBKEY" >> "${SSH_HOME}/.ssh/authorized_keys"
fi
# Adopt keys from a pre-rename host user without hardcoding its product name.
for legacy_keys in /home/*/.ssh/authorized_keys; do
  [ -s "$legacy_keys" ] || continue
  [ "$legacy_keys" = "/home/${SSH_USER}/.ssh/authorized_keys" ] && continue
  while IFS= read -r legacy_key; do
    [ -n "$legacy_key" ] || continue
    if ! grep -qxF "$legacy_key" "${SSH_HOME}/.ssh/authorized_keys"; then
      printf '%s\n' "$legacy_key" >> "${SSH_HOME}/.ssh/authorized_keys"
    fi
  done < "$legacy_keys"
done
if [ -s "/home/${SSH_USER}/.ssh/authorized_keys" ] && [ "${SSH_HOME}" != "/home/${SSH_USER}" ]; then
  while IFS= read -r old_key; do
    [ -n "$old_key" ] || continue
    if ! grep -qxF "$old_key" "${SSH_HOME}/.ssh/authorized_keys"; then
      printf '%s\n' "$old_key" >> "${SSH_HOME}/.ssh/authorized_keys"
    fi
  done < "/home/${SSH_USER}/.ssh/authorized_keys"
fi
chown "$SSH_USER:$SSH_USER" "${SSH_HOME}/.ssh/authorized_keys"
chmod 0600 "${SSH_HOME}/.ssh/authorized_keys"
if [ "$SSH_HOME" = "/home/${SSH_USER}" ]; then
  chmod 0755 "$SSH_HOME"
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
  sleep 2
  fail2ban-client status sshd || warn "sshd jail is not active yet; check journalctl -u fail2ban"
fi

# ---------------------------------------------------------------------------
# Record host facts for operators and future scripts
# ---------------------------------------------------------------------------
install -d -m 0755 /etc/n8code
IMAGE_FP_FULL="$(incus image list "$IMAGE_NAME" --format json 2>/dev/null | jq -r '.[0].fingerprint // empty' 2>/dev/null || true)"
[ -n "$IMAGE_FINGERPRINT" ] || IMAGE_FINGERPRINT="$IMAGE_FP_FULL"
cat > /etc/n8code/host.env <<EOF
N8CODE_IMAGE=${IMAGE_NAME}
N8CODE_IMAGE_PRESENT=${IMAGE_PRESENT}
N8CODE_PROFILE=${PROFILE_NAME}
N8CODE_POOL=${POOL_NAME}
N8CODE_POOL_PATH=${POOL_PATH}
N8CODE_LOOP_DEVICE=${LOOP_DEVICE}
N8CODE_SSH_USER=${SSH_USER}
N8CODE_IMAGE_FILE=
N8CODE_IMAGE_VERSION=${IMAGE_VERSION:-built}
N8CODE_ENGINE_VERSION=${ENGINE_VERSION}
N8CODE_IMAGE_FINGERPRINT=${IMAGE_FINGERPRINT}
N8CODE_IMAGE_SHA256=${IMAGE_SHA256}
N8CODE_IMAGE_URL=
N8CODE_SITE_IMAGE=${SITE_IMAGE_NAME}
N8CODE_SITE_PROFILE=${SITE_PROFILE}
N8CODE_SITE_IMAGE_VERSION=${SITE_IMAGE_VERSION}
N8CODE_SITE_IMAGE_FINGERPRINT=${SITE_IMAGE_FINGERPRINT}
N8CODE_SITE_IMAGE_SHA256=${SITE_IMAGE_SHA256}
N8CODE_SITE_IMAGE_URL=${SITE_IMAGE_URL}
N8CODE_EDGE_CONTAINER=${EDGE_CONTAINER}
N8CODE_EDGE_MODE=${EDGE_MODE_ACTUAL}
N8CODE_SITE_EDGE_PORT=${SITE_EDGE_PORT}
N8CODE_CONTROL_PLANE=${CONTROL_PLANE}
N8CODE_ADMIN_CIDR=${ADMIN_CIDR}
N8CODE_INSTALLER_URL=${N8CODE_INSTALLER_URL:-https://get.n8code.com/install-host.sh}
N8CODE_INSTALLED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
N8CODE_UPDATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
chmod 0644 /etc/n8code/host.env
# Keep the CLI and the passwordless update rule in sync. The rule lets the
# control-plane Update button run `sudo -n /usr/local/bin/n8code update` as the
# key-only host user; the CLI is served from the same public control plane.
# The CLI comes from the public engine mirror, not the control plane, so a push
# to n8code-com/n8code updates every host on its next `n8code update`.
N8CODE_CLI_URL="${N8CODE_CLI_URL:-https://get.n8code.com/n8code}"
if curl -fsSL --retry 3 --connect-timeout 20 "$N8CODE_CLI_URL" -o /usr/local/bin/n8code.new 2>/dev/null; then
  install -m 0755 /usr/local/bin/n8code.new /usr/local/bin/n8code
  rm -f /usr/local/bin/n8code.new
  if ! /usr/local/bin/n8code enable-updates --user "$SSH_USER"; then
    warn "Could not enable passwordless updates for ${SSH_USER}; run n8code enable-updates as root once."
  fi
else
  warn "Could not fetch the n8code CLI from ${N8CODE_CLI_URL}; updates will install it on the next successful run."
fi
# The new /etc/n8code/host.env is authoritative; remove the pre-rename config.
rm -rf /etc/cloud9

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
log "N8code Incus host ready"
incus version
incus storage list
incus profile show "$PROFILE_NAME"
incus image list "$IMAGE_NAME" --format csv -c l,f,s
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
    image=${IMAGE_NAME}
    profile=${PROFILE_NAME}

  Smoke test:
    ssh -i <key> ${SSH_USER}@<host> 'incus list'
EOF
