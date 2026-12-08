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
IMAGE_FILE="${N8CODE_IMAGE_FILE:-/var/lib/n8code/n8code.tar.gz}"
IMAGE_FILE_EXPLICIT="${N8CODE_IMAGE_FILE:+1}"
IMAGE_FILE_EXPLICIT="${IMAGE_FILE_EXPLICIT:-0}"
IMAGE_REMOTE="${N8CODE_IMAGE_REMOTE:-}"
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
IMAGE_URL="${N8CODE_IMAGE_URL:-}"
CONTROL_PLANE="${N8CODE_CONTROL_PLANE:-https://api.sg.n8code.com}"

log() { printf '\n\033[1;34m[n8code]\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[n8code]\033[0m %s\n' "$*" >&2; }
die() { printf '\n\033[1;31m[n8code]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: install-incus-host.sh [options]

Options:
  --image-file PATH       Golden image tarball (default: /var/lib/n8code/n8code.tar.gz)
  --image-remote REMOTE   Incus remote image, e.g. old:n8code
  --image-name NAME       Image alias (default: n8code)
  --image-version VERSION Published image version (written to host.env)
  --image-fingerprint FP   Published image fingerprint (written to host.env)
  --image-sha256 SHA      Published image tarball sha256
  --image-url URL         Published image URL for future updates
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
    --image-file) IMAGE_FILE="$2"; IMAGE_FILE_EXPLICIT=1; shift 2 ;;
    --image-remote) IMAGE_REMOTE="$2"; shift 2 ;;
    --image-name) IMAGE_NAME="$2"; shift 2 ;;
    --image-version) IMAGE_VERSION="$2"; shift 2 ;;
    --image-fingerprint) IMAGE_FINGERPRINT="$2"; shift 2 ;;
    --image-sha256) IMAGE_SHA256="$2"; shift 2 ;;
    --image-url) IMAGE_URL="$2"; shift 2 ;;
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
case "${ID:-}" in
  ubuntu) ;;
  *) die "This installer targets Ubuntu; found ${ID:-unknown}." ;;
esac
log "Installing N8code Incus host on ${PRETTY_NAME:-Ubuntu} ($(uname -r))"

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
    warn "This will install Incus, create ${POOL_PATH} (${POOL_SIZE}), import ${IMAGE_NAME}, and modify SSH/fail2ban."
  fi
  read -r -p "Continue? [y/N] " answer
  case "$answer" in y|Y|yes|YES) ;; *) die "Aborted." ;; esac
fi

# ---------------------------------------------------------------------------
# Packages and the Zabbly Incus repository
# ---------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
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
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates curl gnupg lsb-release jq \
  btrfs-progs util-linux iptables iproute2 \
  openssh-server fail2ban systemd

install -d -m 0755 /etc/apt/keyrings
if [ ! -s /etc/apt/keyrings/zabbly.gpg ]; then
  curl -fsSL https://pkgs.zabbly.com/key.asc \
    | gpg --dearmor --yes -o /etc/apt/keyrings/zabbly.gpg
  chmod 0644 /etc/apt/keyrings/zabbly.gpg
fi

CODENAME="${VERSION_CODENAME:-noble}"
if ! curl -fsI "https://pkgs.zabbly.com/incus/stable/dists/${CODENAME}/Release" >/dev/null; then
  die "Zabbly has no Incus repository for Ubuntu codename '${CODENAME}'. Use 24.04/26.04 or install Incus manually."
fi
# Hosts that already installed Incus may have another Zabbly source file with a
# different signed-by key. APT treats that as a hard conflict, so remove every
# other source that points at the same Incus stable repository before writing
# the canonical file below.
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
apt-get install -y incus

# LXD and Incus share ports/network names. This host is for Incus only.
if command -v snap >/dev/null 2>&1 && snap list 2>/dev/null | grep -q '^lxd '; then
  if lxc list --format csv -c n 2>/dev/null | grep -q .; then
    die "LXD is installed and has containers. Migrate/remove them before installing Incus."
  fi
  log "Removing unused LXD snap"
  snap remove --purge lxd || true
fi
systemctl disable --now lxd lxd-agent lxd-installer.socket 2>/dev/null || true
# N8code uses fail2ban only; UFW is not part of the host policy.
systemctl disable --now ufw 2>/dev/null || true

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
# btrfs loop pool
# ---------------------------------------------------------------------------
mkdir -p "$(dirname "$POOL_PATH")"
if [ ! -f "$POOL_PATH" ]; then
  log "Creating ${POOL_SIZE} sparse btrfs image at ${POOL_PATH}"
  truncate -s "$POOL_SIZE" "$POOL_PATH"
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
  log "Creating btrfs pool ${POOL_NAME}"
  # The Incus storage-create CLI can stay attached after the pool is created;
  # tolerate a timeout and verify the result.
  timeout 300 incus storage create "$POOL_NAME" btrfs "source=${LOOP_DEVICE}" source.wipe=true || true
  incus storage list --format csv -c n | grep -qx "$POOL_NAME" \
    || die "Storage pool ${POOL_NAME} was not created. Check: incus storage list; journalctl -u incus"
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
Description=Attach btrfs loop image for the Incus ${POOL_NAME} storage pool
DefaultDependencies=no
After=local-fs.target
Before=incus.socket incus.service incus-startup.service
Requires=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
# Incus stores the btrfs filesystem UUID as the pool source, so any free loop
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
ExecStart=/bin/bash -c '/usr/sbin/iptables -C FORWARD -i incusbr0 -j ACCEPT 2>/dev/null || /usr/sbin/iptables -I FORWARD 1 -i incusbr0 -j ACCEPT; /usr/sbin/iptables -C FORWARD -o incusbr0 -j ACCEPT 2>/dev/null || /usr/sbin/iptables -I FORWARD 1 -o incusbr0 -j ACCEPT'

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
if incus image alias list --format csv | cut -d, -f1 | grep -qx "$IMAGE_NAME"; then
  CURRENT_FP="$(incus image alias list --format csv | awk -F, -v n="$IMAGE_NAME" '$1==n{print $2; exit}')"
  log "Image alias ${IMAGE_NAME} already exists (${CURRENT_FP:0:12})"
elif incus image alias list --format csv | cut -d, -f1 | grep -Eq -- '-workspace$'; then
  # Rename compatibility: reuse a fingerprint imported under a pre-rename
  # product alias instead of uploading the 4 GB tarball again.
  OLD_FINGERPRINT="$(incus image alias list --format csv | awk -F, '$1 ~ /-workspace$/ {print $2; exit}')"
  [ -n "$OLD_FINGERPRINT" ] || die "A legacy workspace image alias exists but has no fingerprint"
  log "Creating ${IMAGE_NAME} alias for existing image ${OLD_FINGERPRINT}"
  incus image alias create "$IMAGE_NAME" "$OLD_FINGERPRINT"
  CURRENT_FP="$OLD_FINGERPRINT"
elif [ -n "$IMAGE_REMOTE" ]; then
  log "Copying image from ${IMAGE_REMOTE}"
  incus image copy "$IMAGE_REMOTE" local: --alias "$IMAGE_NAME"
elif [ -f "$IMAGE_FILE" ]; then
  log "Importing image ${IMAGE_FILE}"
  timeout 900 incus image import "$IMAGE_FILE" --alias "$IMAGE_NAME"
else
  die "No image: provide --image-file (${IMAGE_FILE}) or --image-remote."
fi

# `n8code update` passes a new tarball explicitly. Compare its sha256 with the
# active alias and import only when it changed. Without an explicit file, host
# updates never touch the image, so an old local tarball cannot downgrade it.
if [ -n "$CURRENT_FP" ] && [ "$IMAGE_FILE_EXPLICIT" = "1" ] && [ -f "$IMAGE_FILE" ]; then
  FILE_SHA="$(sha256sum "$IMAGE_FILE" | awk '{print $1}')"
  if [ "$FILE_SHA" != "$CURRENT_FP" ]; then
    log "Updating image ${IMAGE_NAME}: ${CURRENT_FP:0:12} -> ${FILE_SHA:0:12}"
    timeout 900 incus image import "$IMAGE_FILE" --alias "$IMAGE_NAME" --reuse
  else
    log "Image ${IMAGE_NAME} already at ${FILE_SHA:0:12}; skipping import"
  fi
fi
incus image list "$IMAGE_NAME" --format csv -c l,f,s

# The source image carries an expiry date. A golden image must not disappear
# a few weeks after import.
if incus image show "$IMAGE_NAME" | grep -q '^expires_at: [0-9]'; then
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
if [ "$ENABLE_FAIL2BAN" = "1" ]; then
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
[ -n "$IMAGE_URL" ] || IMAGE_URL="${CONTROL_PLANE%/}/api/fleet/image/n8code.tar.gz"
cat > /etc/n8code/host.env <<EOF
N8CODE_IMAGE=${IMAGE_NAME}
N8CODE_PROFILE=${PROFILE_NAME}
N8CODE_POOL=${POOL_NAME}
N8CODE_POOL_PATH=${POOL_PATH}
N8CODE_LOOP_DEVICE=${LOOP_DEVICE}
N8CODE_SSH_USER=${SSH_USER}
N8CODE_IMAGE_FILE=
N8CODE_IMAGE_VERSION=${IMAGE_VERSION}
N8CODE_IMAGE_FINGERPRINT=${IMAGE_FINGERPRINT}
N8CODE_IMAGE_SHA256=${IMAGE_SHA256}
N8CODE_IMAGE_URL=${IMAGE_URL}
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
N8CODE_CLI_URL="${CONTROL_PLANE%/}/api/fleet/installer.sh"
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
