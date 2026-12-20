#!/usr/bin/env bash
# Ensure a persistent host swapfile exists for n8code hosts.
#
# Workspace/Docker hosts and control-plane hosts share one host swapfile:
# Docker containers, Incus containers and host services all swap through the
# host kernel (containers never run their own swapon). Called by
# install-host.sh (and therefore every `n8code update`) and by
# docker-host-setup.sh; idempotent and safe to re-run.
#
# Sizing:
#   N8CODE_SWAP_GB=0     disable automatic swap setup
#   N8CODE_SWAP_GB=N     target total swap in GiB
#   unset                half of RAM, clamped to 2..8 GiB
#
# The file is reduced or skipped when creating it would leave less than 2 GiB
# (and 10% of the root filesystem, capped at 8 GiB) free on /, and existing
# swap is left untouched when total swap already meets the target. Never
# replaces or swapoffs active swap.
set -euo pipefail

log() { printf '[n8code-swap] %s\n' "$*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
  log "must run as root; skipping"
  exit 0
fi

ram_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || true)"
if ! [[ "${ram_kb:-}" =~ ^[0-9]+$ ]] || [ "$ram_kb" -le 0 ]; then
  log "cannot read MemTotal; skipping"
  exit 0
fi
swap_kb="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
if ! [[ "$swap_kb" =~ ^[0-9]+$ ]]; then swap_kb=0; fi

ram_gb=$(( (ram_kb + 1048575) / 1048576 ))
target_gb="${N8CODE_SWAP_GB:-}"
if [ -z "$target_gb" ]; then
  target_gb=$(( ram_gb / 2 ))
  [ "$target_gb" -lt 2 ] && target_gb=2
  [ "$target_gb" -gt 8 ] && target_gb=8
fi
if ! [[ "$target_gb" =~ ^[0-9]+$ ]]; then
  log "invalid N8CODE_SWAP_GB='${target_gb}'; skipping"
  exit 0
fi
if [ "$target_gb" -eq 0 ]; then
  log "disabled by N8CODE_SWAP_GB=0"
  exit 0
fi

target_kb=$(( target_gb * 1048576 ))
if [ "$swap_kb" -ge "$target_kb" ]; then
  log "existing swap $(( swap_kb / 1024 )) MiB meets target ${target_gb} GiB; leaving it unchanged"
  exit 0
fi

missing_kb=$(( target_kb - swap_kb ))
missing_mb=$(( (missing_kb + 1048575) / 1048576 ))
[ "$missing_mb" -lt 256 ] && missing_mb=256

free_kb="$(df -Pk / | awk 'NR==2 {print $4}')"
if ! [[ "${free_kb:-}" =~ ^[0-9]+$ ]]; then
  log "cannot read free space on /; skipping"
  exit 0
fi
total_disk_kb="$(df -Pk / | awk 'NR==2 {print $2}')"
reserve_kb=$(( 2 * 1048576 ))
if [[ "${total_disk_kb:-}" =~ ^[0-9]+$ ]]; then
  # Keep at least 2 GiB and 10% of the root filesystem (capped at 8 GiB) free.
  ten_pct_kb=$(( total_disk_kb / 10 ))
  [ "$ten_pct_kb" -gt "$reserve_kb" ] && reserve_kb="$ten_pct_kb"
  [ "$reserve_kb" -gt $(( 8 * 1048576 )) ] && reserve_kb=$(( 8 * 1048576 ))
fi
usable_kb=$(( free_kb - reserve_kb ))
if [ "$usable_kb" -lt $(( 256 * 1024 )) ]; then
  log "not enough free space on / (${free_kb} KiB free, keeping $(( reserve_kb / 1024 )) MiB reserve); skipping swap"
  exit 0
fi
max_mb=$(( usable_kb / 1024 ))
if [ "$missing_mb" -gt "$max_mb" ]; then
  log "reducing swapfile from ${missing_mb} MiB to ${max_mb} MiB to keep $(( reserve_kb / 1024 )) MiB free on /"
  missing_mb=$max_mb
fi

# Never overwrite an existing swapfile. Create a new n8code-named file beside
# active/unknown files instead (the kernel supports multiple swap files).
swapfile="/swapfile"
if [ -e "$swapfile" ]; then
  swapfile="/swapfile.n8code"
fi
if [ -e "$swapfile" ]; then
  n=1
  while [ -e "/swapfile.n8code.$n" ]; do n=$(( n + 1 )); done
  swapfile="/swapfile.n8code.$n"
fi

fstype="$(stat -f -c %T / 2>/dev/null || echo unknown)"
cleanup_partial() { rm -f "$swapfile" 2>/dev/null || true; }
trap cleanup_partial ERR

if [ "$fstype" = "btrfs" ]; then
  if ! command -v btrfs >/dev/null 2>&1 || ! btrfs filesystem mkswapfile --help >/dev/null 2>&1; then
    log "btrfs root without mkswapfile support; skipping swap (set N8CODE_SWAP_GB=0 to silence)"
    trap - ERR
    exit 0
  fi
  log "creating ${missing_mb} MiB swapfile at ${swapfile} (btrfs)"
  if ! btrfs filesystem mkswapfile --size "${missing_mb}M" "$swapfile" >/dev/null; then
    cleanup_partial
    log "failed to create btrfs swapfile; skipping"
    trap - ERR
    exit 0
  fi
  chmod 600 "$swapfile"
else
  log "creating ${missing_mb} MiB swapfile at ${swapfile} (${fstype})"
  if ! fallocate -l "${missing_mb}M" "$swapfile" 2>/dev/null; then
    rm -f "$swapfile"
    dd if=/dev/zero of="$swapfile" bs=1M count="$missing_mb" status=none
  fi
  chmod 600 "$swapfile"
  mkswap "$swapfile" >/dev/null
fi

if ! swapon "$swapfile" 2>/dev/null; then
  if [ "$fstype" = "btrfs" ]; then
    cleanup_partial
    log "swapon rejected the btrfs swapfile; skipping"
    trap - ERR
    exit 0
  fi
  # Some filesystems reject fallocate'd (unwritten/holey) files for swap; a
  # zero-filled file is always backed by real blocks.
  log "swapon rejected ${swapfile}; retrying with a zero-filled file"
  swapoff "$swapfile" 2>/dev/null || true
  rm -f "$swapfile"
  dd if=/dev/zero of="$swapfile" bs=1M count="$missing_mb" status=none
  chmod 600 "$swapfile"
  mkswap "$swapfile" >/dev/null
  if ! swapon "$swapfile"; then
    cleanup_partial
    log "could not enable swap ${swapfile}"
    trap - ERR
    exit 1
  fi
fi
trap - ERR

if ! awk -v p="$swapfile" 'NF && $1==p {found=1} END{exit(found?0:1)}' /etc/fstab 2>/dev/null; then
  printf '%s none swap sw 0 0\n' "$swapfile" >> /etc/fstab
fi

total_kb="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
log "swap active: ${swapfile} (${missing_mb} MiB added; $(( total_kb / 1024 )) MiB total)"
