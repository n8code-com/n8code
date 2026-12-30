#!/usr/bin/env bash
# Make Android binder available on a Docker workspace host for Redroid.
#
# Redroid runs as a privileged container and needs the host kernel's binder
# driver with binderfs mounted at /dev/binderfs (visible through /dev in the
# privileged container). Ubuntu 22.04+ ships binder_linux in
# linux-modules-extra; Debian/Ubuntu cloud kernels that use the virtual flavour
# may need linux-modules-extra-virtual instead. This script loads the module,
# persists the module/binderfs configuration and mounts binderfs now.
#
# Idempotent: safe to run on every `n8code install` / `n8code update`.
set -uo pipefail

log() { printf '[n8code-binder] %s\n' "$*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
  log "must run as root"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/n8code-ui.sh" ]; then
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/n8code-ui.sh"
fi
if ! declare -F n8code_apt_get >/dev/null 2>&1; then
  N8CODE_APT_LOCK_TIMEOUT="${N8CODE_APT_LOCK_TIMEOUT:-1800}"
  n8code_apt_get() {
    DEBIAN_FRONTEND=noninteractive apt-get \
      -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT}" "$@"
  }
fi

# Standalone runs can warm the cached Ubuntu apt mirror; install-host already
# probed it. Keeps Docker builds accelerated without probing per build.
MIRROR_HELPER="$SCRIPT_DIR/n8code-mirrors.sh"
if [ -f "$MIRROR_HELPER" ] && [ ! -f /etc/n8code/mirror.env ] && command -v curl >/dev/null 2>&1; then
  bash "$MIRROR_HELPER" configure apt >/dev/null 2>&1 || true
fi

binder_available() {
  grep -qw binder /proc/filesystems 2>/dev/null
}

try_modprobe() {
  modprobe binder_linux devices=binder,hwbinder,vndbinder >/dev/null 2>&1 || true
  binder_available
}

load_binder() {
  binder_available && return 0
  try_modprobe && return 0

  if command -v apt-get >/dev/null 2>&1; then
    local kernel pkg
    kernel="$(uname -r)"
    export DEBIAN_FRONTEND=noninteractive
    n8code_apt_get update -qq >/dev/null 2>&1 || true
    for pkg in \
      "linux-modules-extra-${kernel}" \
      "linux-modules-extra-virtual" \
      "linux-image-extra-virtual"; do
      if command -v apt-cache >/dev/null 2>&1 && ! apt-cache show "$pkg" >/dev/null 2>&1; then
        continue
      fi
      log "installing kernel module package ${pkg}"
      n8code_apt_get install -y --no-install-recommends "$pkg" >/dev/null 2>&1 || continue
      depmod -a >/dev/null 2>&1 || true
      try_modprobe && return 0
    done
  fi
  return 1
}

if ! load_binder; then
  log "binder kernel support is unavailable for kernel $(uname -r)"
  log "Redroid Android needs binderfs (CONFIG_ANDROID_BINDERFS); install linux-modules-extra-$(uname -r) and reboot, or use a kernel with binder support."
  exit 1
fi

install -d -m 0755 /etc/modules-load.d /etc/modprobe.d /etc/tmpfiles.d
printf '%s\n' 'binder_linux' > /etc/modules-load.d/n8code-binder.conf
printf '%s\n' 'options binder_linux devices=binder,hwbinder,vndbinder' > /etc/modprobe.d/n8code-binder.conf
printf '%s\n' 'd /dev/binderfs 0755 root root -' > /etc/tmpfiles.d/n8code-binderfs.conf

cat > /etc/systemd/system/n8code-binderfs.service <<'EOF'
[Unit]
Description=Load Android binder and mount binderfs for n8code Redroid
After=systemd-modules-load.service
Before=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash -c 'modprobe binder_linux devices=binder,hwbinder,vndbinder 2>/dev/null || true; install -d -m 0755 /dev/binderfs; mountpoint -q /dev/binderfs || mount -t binder binder /dev/binderfs'

[Install]
WantedBy=multi-user.target
EOF

# Make sure dockerd (and the shared Android container it starts on boot) waits
# for binderfs before containers can start.
install -d -m 0755 /etc/systemd/system/docker.service.d
cat > /etc/systemd/system/docker.service.d/n8code-binder.conf <<'EOF'
[Unit]
Wants=n8code-binderfs.service
After=n8code-binderfs.service
EOF

if ! mountpoint -q /dev/binderfs; then
  install -d -m 0755 /dev/binderfs
  if ! mount -t binder binder /dev/binderfs; then
    log "failed to mount binderfs at /dev/binderfs"
    exit 1
  fi
fi

systemctl daemon-reload >/dev/null 2>&1 || true
systemctl enable n8code-binderfs.service >/dev/null 2>&1 || true
systemctl start n8code-binderfs.service >/dev/null 2>&1 || true

if [ ! -e /dev/binderfs/binder ]; then
  log "binderfs mounted at /dev/binderfs but binder device nodes are missing"
  exit 1
fi
log "binderfs ready at /dev/binderfs"
