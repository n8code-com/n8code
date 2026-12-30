#!/usr/bin/env bash
# Ensure one persistent, host-shared swapfile and an optional zram tier exist
# for n8code hosts.
#
# Workspace/Docker hosts and control-plane hosts share one host swap pool:
# Docker containers, host services and every workspace use the host kernel's
# swap (containers never run their own swapon or create per-workspace swap).
# Called by install-host.sh (and therefore every `n8code update`) and by
# docker-host-setup.sh; idempotent and safe to re-run.
#
# Sizing:
#   N8CODE_SWAP_GB=0     disable n8code-managed disk swap and zram
#   N8CODE_SWAP_GB=N     target total host disk swap in GiB
#   unset                half of RAM, clamped to 2..8 GiB
#
# Design:
# - One managed swapfile, /swapfile.n8code, sized so total disk swap (including
#   any unrelated admin-created swapfile such as /swapfile) matches the target.
# - Older /swapfile.n8code.* fragments are removed from fstab immediately and
#   retired safely (swapoff only when MemAvailable has enough headroom).
# - zram is added automatically when the kernel supports it, at 25% of RAM
#   clamped to 512 MiB..2 GiB, with higher swap priority than disk.
# - The file/device is reduced or skipped when it would leave less than
#   2 GiB and 10% of the root filesystem (capped at 8 GiB) free on /.
set -euo pipefail

log() { printf '[n8code-swap] %s\n' "$*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
  log "must run as root; skipping"
  exit 0
fi

STATE_DIR="/etc/n8code"
STATE_FILE="$STATE_DIR/swap.env"
MAIN_SWAPFILE="/swapfile.n8code"
TEMP_SWAPFILE="/swapfile.n8code.new"
FSTAB="/etc/fstab"
ZRAM_SERVICE="/etc/systemd/system/n8code-zram.service"
ZRAM_MODULES="/etc/modules-load.d/n8code-zram.conf"
ZRAM_SCRIPT="/usr/local/lib/n8code/n8code-zram-setup.sh"
SAFETY_MARGIN_KB=$(( 256 * 1024 ))

ram_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || true)"
if ! [[ "${ram_kb:-}" =~ ^[0-9]+$ ]] || [ "$ram_kb" -le 0 ]; then
  log "cannot read MemTotal; skipping"
  exit 0
fi
ram_mb=$(( ram_kb / 1024 ))
if [ "$ram_mb" -le 0 ]; then ram_mb=1; fi
ram_gb=$(( (ram_kb + 1048575) / 1048576 ))

target_gb="${N8CODE_SWAP_GB:-}"
if [ -z "$target_gb" ]; then
  target_gb=$(( ram_gb / 2 ))
  [ "$target_gb" -lt 2 ] && target_gb=2
  [ "$target_gb" -gt 8 ] && target_gb=8
fi
if ! [[ "$target_gb" =~ ^[0-9]+$ ]] || [ "$target_gb" -gt 256 ]; then
  log "invalid N8CODE_SWAP_GB='${target_gb}'; skipping"
  exit 0
fi

write_state() {
  local swap_gb="$1" zram_enabled="$2" tmp
  install -d -m 0755 "$STATE_DIR" 2>/dev/null || true
  tmp="$(mktemp "$STATE_DIR/swap.env.XXXXXX" 2>/dev/null || true)"
  [ -n "$tmp" ] || return 0
  {
    printf 'N8CODE_SWAP_GB=%s\n' "$swap_gb"
    printf 'N8CODE_ZRAM=%s\n' "$zram_enabled"
  } >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

swap_size_kb() {
  local path="$1"
  awk -v p="$path" 'NR>1 && $1==p {print $3; found=1; exit} END{if(!found) print ""}' \
    /proc/swaps 2>/dev/null || true
}

swap_used_kb() {
  local path="$1"
  awk -v p="$path" 'NR>1 && $1==p {print $4; found=1; exit} END{if(!found) print ""}' \
    /proc/swaps 2>/dev/null || true
}

swap_is_active() {
  local path="$1" size
  size="$(swap_size_kb "$path")"
  [ -n "$size" ]
}

mem_available_kb() {
  local value
  value="$(awk '/^MemAvailable:/{print $2; found=1; exit} /^MemFree:/{free=$2} END{if(!found && free) print free}' \
    /proc/meminfo 2>/dev/null || true)"
  if [[ "${value:-}" =~ ^[0-9]+$ ]]; then
    printf '%s' "$value"
  else
    printf '0'
  fi
}

safe_swapoff() {
  local path="$1" used avail
  used="$(swap_used_kb "$path")"
  if ! [[ "${used:-}" =~ ^[0-9]+$ ]]; then used=0; fi
  avail="$(mem_available_kb)"
  if [ "$used" -gt 0 ] && [ "$avail" -lt $(( used + SAFETY_MARGIN_KB )) ]; then
    log "keeping ${path} active (${used} KiB in swap, only ${avail} KiB available)"
    return 1
  fi
  if swapoff "$path" 2>/dev/null; then
    log "swapped off ${path}"
    return 0
  fi
  log "could not swap off ${path}; leaving it active for a later attempt"
  return 1
}

disk_total_kb() {
  df -Pk / 2>/dev/null | awk 'NR==2 {print $2}' || true
}

disk_free_kb() {
  df -Pk / 2>/dev/null | awk 'NR==2 {print $4}' || true
}

disk_reserve_kb() {
  local total="${1:-0}" reserve=$(( 2 * 1048576 )) ten_pct
  if [[ "$total" =~ ^[0-9]+$ ]] && [ "$total" -gt 0 ]; then
    # Keep at least 2 GiB and 10% of the root filesystem (capped at 8 GiB) free.
    ten_pct=$(( total / 10 ))
    [ "$ten_pct" -gt "$reserve" ] && reserve="$ten_pct"
    [ "$reserve" -gt $(( 8 * 1048576 )) ] && reserve=$(( 8 * 1048576 ))
  fi
  printf '%s' "$reserve"
}

usable_disk_kb() {
  local free total reserve usable
  free="$(disk_free_kb)"
  total="$(disk_total_kb)"
  if ! [[ "${free:-}" =~ ^[0-9]+$ ]]; then
    printf '0'
    return 0
  fi
  reserve="$(disk_reserve_kb "${total:-0}")"
  usable=$(( free - reserve ))
  [ "$usable" -lt 0 ] && usable=0
  printf '%s' "$usable"
}

create_swapfile() {
  local path="$1" size_mb="$2" fstype
  fstype="$(stat -f -c %T / 2>/dev/null || echo unknown)"
  rm -f "$path" 2>/dev/null || true
  if [ "$fstype" = "btrfs" ]; then
    if ! command -v btrfs >/dev/null 2>&1 || ! btrfs filesystem mkswapfile --help >/dev/null 2>&1; then
      log "btrfs root without mkswapfile support; skipping swap"
      return 1
    fi
    if ! btrfs filesystem mkswapfile --size "${size_mb}M" "$path" >/dev/null 2>&1; then
      rm -f "$path" 2>/dev/null || true
      log "failed to create btrfs swapfile ${path}"
      return 1
    fi
    chmod 600 "$path"
    return 0
  fi
  if ! fallocate -l "${size_mb}M" "$path" 2>/dev/null; then
    rm -f "$path" 2>/dev/null || true
    if ! dd if=/dev/zero of="$path" bs=1M count="$size_mb" status=none; then
      rm -f "$path" 2>/dev/null || true
      log "failed to allocate ${size_mb} MiB swapfile at ${path}"
      return 1
    fi
  fi
  chmod 600 "$path"
  if ! mkswap "$path" >/dev/null 2>&1; then
    rm -f "$path" 2>/dev/null || true
    log "mkswap failed for ${path}"
    return 1
  fi
  return 0
}

# Create a swapfile and prove that swapon accepts it before touching any
# existing active swap. Some filesystems reject fallocate'd swapfiles, so retry
# once with a zero-filled file, matching the old helper's safety behaviour.
create_and_validate_swapfile() {
  local path="$1" size_mb="$2" fstype
  fstype="$(stat -f -c %T / 2>/dev/null || echo unknown)"
  if ! create_swapfile "$path" "$size_mb"; then
    return 1
  fi
  if swapon "$path" 2>/dev/null; then
    if safe_swapoff "$path"; then
      return 0
    fi
    # safe_swapoff refused because memory is tight; leave the validated file
    # active rather than forcing swapoff and risking an OOM kill.
    log "leaving ${path} active because safe swapoff was refused"
    return 1
  fi
  rm -f "$path" 2>/dev/null || true
  if [ "$fstype" = "btrfs" ]; then
    log "swapon rejected ${path}"
    return 1
  fi
  log "swapon rejected ${path}; retrying with a zero-filled file"
  if ! dd if=/dev/zero of="$path" bs=1M count="$size_mb" status=none 2>/dev/null; then
    rm -f "$path" 2>/dev/null || true
    return 1
  fi
  chmod 600 "$path"
  if ! mkswap "$path" >/dev/null 2>&1 || ! swapon "$path" 2>/dev/null; then
    rm -f "$path" 2>/dev/null || true
    log "could not enable swap ${path}"
    return 1
  fi
  if safe_swapoff "$path"; then
    return 0
  fi
  log "leaving ${path} active because safe swapoff was refused"
  return 1
}

activate_swapfile() {
  local path="$1"
  if swapon "$path" 2>/dev/null; then
    return 0
  fi
  log "swapon ${path} failed; retrying with a zero-filled file"
  local size_mb
  size_mb="$(stat -c %s "$path" 2>/dev/null | awk '{printf "%d", ($1 + 1048575) / 1048576}' || echo 0)"
  if [ "${size_mb:-0}" -gt 0 ]; then
    rm -f "$path"
    dd if=/dev/zero of="$path" bs=1M count="$size_mb" status=none 2>/dev/null || return 1
    chmod 600 "$path"
    mkswap "$path" >/dev/null 2>&1 || return 1
    swapon "$path" 2>/dev/null || return 1
    return 0
  fi
  return 1
}

ensure_fstab() {
  local main_present="$1" keep_legacy="${2:-0}" tmp line first
  [ -f "$FSTAB" ] || return 0
  tmp="$(mktemp /etc/fstab.n8code.XXXXXX)" || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    first="${line%%[[:space:]]*}"
    case "$first" in
      "$MAIN_SWAPFILE") continue ;;
      /swapfile.n8code.*)
        # When disk/RAM headroom prevented reaching the target, keep active
        # legacy fragments in fstab so a reboot does not lose swap capacity.
        if [ "$keep_legacy" = "1" ] && [ -e "$first" ]; then
          printf '%s\n' "$line" >>"$tmp"
        fi
        continue
        ;;
    esac
    printf '%s\n' "$line" >>"$tmp"
  done <"$FSTAB"
  if [ "$main_present" = "1" ]; then
    printf '%s none swap sw 0 0\n' "$MAIN_SWAPFILE" >>"$tmp"
  fi
  if cmp -s "$tmp" "$FSTAB"; then
    rm -f "$tmp"
    return 0
  fi
  chmod 0644 "$tmp"
  mv -f "$tmp" "$FSTAB"
}

legacy_swapfiles() {
  local path
  for path in /swapfile.n8code.*; do
    [ -e "$path" ] || continue
    [ "$path" = "$TEMP_SWAPFILE" ] && continue
    printf '%s\n' "$path"
  done
}

cleanup_legacy_swapfiles() {
  local removed=0 left_active=0 path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if swap_is_active "$path"; then
      if safe_swapoff "$path"; then
        rm -f "$path" 2>/dev/null || true
        removed=$(( removed + 1 ))
      else
        left_active=$(( left_active + 1 ))
      fi
    else
      rm -f "$path" 2>/dev/null || true
      removed=$(( removed + 1 ))
    fi
  done < <(legacy_swapfiles)
  if [ "$removed" -gt 0 ] || [ "$left_active" -gt 0 ]; then
    log "legacy swap fragments: removed ${removed}, still active ${left_active}"
  fi
}

disable_zram() {
  local managed=0
  [ -f "$ZRAM_SERVICE" ] || [ -f "$ZRAM_SCRIPT" ] && managed=1
  systemctl disable --now n8code-zram.service >/dev/null 2>&1 || true
  if [ "$managed" = "1" ]; then
    if swap_is_active /dev/zram0; then
      safe_swapoff /dev/zram0 || true
    fi
    if [ -e /sys/block/zram0/disksize ]; then
      echo 1 > /sys/block/zram0/reset 2>/dev/null || echo 0 > /sys/block/zram0/disksize 2>/dev/null || true
    fi
  fi
  rm -f "$ZRAM_SERVICE" "$ZRAM_MODULES" "$ZRAM_SCRIPT" 2>/dev/null || true
  rmdir /usr/local/lib/n8code 2>/dev/null || true
  systemctl daemon-reload >/dev/null 2>&1 || true
}

setup_zram() {
  local size_mb algo_file algo zram_active=0
  if ! command -v modprobe >/dev/null 2>&1 && [ ! -e /sys/block/zram0/disksize ]; then
    disable_zram
    log "zram is not supported by this kernel"
    printf '0'
    return 0
  fi
  modprobe zram num_devices=1 >/dev/null 2>&1 || true
  if [ ! -e /sys/block/zram0/disksize ]; then
    disable_zram
    log "zram module is unavailable; using disk swap only"
    printf '0'
    return 0
  fi

  size_mb=$(( ram_mb / 4 ))
  [ "$size_mb" -lt 512 ] && size_mb=512
  [ "$size_mb" -gt 2048 ] && size_mb=2048

  install -d -m 0755 /usr/local/lib/n8code "$(dirname "$ZRAM_MODULES")" >/dev/null 2>&1 || true
  cat >"$ZRAM_SCRIPT" <<'ZRAM_EOF'
#!/usr/bin/env bash
set -euo pipefail
DEV="/dev/zram0"
SYS="/sys/block/zram0"
action="${1:-start}"
if [ "$action" = "stop" ]; then
  if [ -b "$DEV" ] && swapon --show=NAME --noheadings 2>/dev/null | awk '{print $1}' | grep -qx "$DEV"; then
    swapoff "$DEV" 2>/dev/null || true
  fi
  if [ -e "$SYS/disksize" ]; then
    echo 1 > "$SYS/reset" 2>/dev/null || echo 0 > "$SYS/disksize" 2>/dev/null || true
  fi
  exit 0
fi
size_mb="${2:-}"
if ! [[ "$size_mb" =~ ^[0-9]+$ ]] || [ "$size_mb" -le 0 ]; then
  echo "n8code-zram-setup: invalid size" >&2
  exit 1
fi
modprobe zram num_devices=1 >/dev/null 2>&1 || true
[ -e "$SYS/disksize" ] || { echo "n8code-zram-setup: zram unavailable" >&2; exit 1; }
if swapon --show=NAME --noheadings 2>/dev/null | awk '{print $1}' | grep -qx "$DEV"; then
  exit 0
fi
current_size="$(cat "$SYS/disksize" 2>/dev/null || echo 0)"
if [ "$current_size" != "0" ]; then
  echo 1 > "$SYS/reset" 2>/dev/null || echo 0 > "$SYS/disksize" 2>/dev/null || true
fi
if [ -r "$SYS/comp_algorithm" ]; then
  for algo in zstd lz4 lzo; do
    if grep -qw "$algo" "$SYS/comp_algorithm" 2>/dev/null; then
      echo "$algo" > "$SYS/comp_algorithm" 2>/dev/null && break
    fi
  done
fi
echo $(( size_mb * 1024 * 1024 )) > "$SYS/disksize"
mkswap "$DEV" >/dev/null
swapon -p 100 "$DEV"
ZRAM_EOF
  chmod 0755 "$ZRAM_SCRIPT"
  printf 'zram\n' >"$ZRAM_MODULES"

  cat >"$ZRAM_SERVICE" <<EOF
[Unit]
Description=n8code compressed RAM swap (zram)
Documentation=file:///opt/n8code/core/current/README.md
After=systemd-modules-load.service
Before=swap.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$ZRAM_SCRIPT start $size_mb
ExecStop=$ZRAM_SCRIPT stop

[Install]
WantedBy=swap.target multi-user.target
EOF
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable n8code-zram.service >/dev/null 2>&1 || true

  if ! swap_is_active /dev/zram0; then
    if ! systemctl start n8code-zram.service >/dev/null 2>&1; then
      log "zram service could not start; using disk swap only"
    fi
  fi
  if swap_is_active /dev/zram0; then
    zram_active=1
    algo_file="/sys/block/zram0/comp_algorithm"
    if [ -r "$algo_file" ]; then
      algo="$(tr ' ' '\n' <"$algo_file" 2>/dev/null | tr -d '[]' | awk 'NF {print; exit}' || true)"
      [ -n "${algo:-}" ] && log "zram active: ${size_mb} MiB compressed swap (${algo}, priority 100)"
    else
      log "zram active: ${size_mb} MiB compressed swap (priority 100)"
    fi
  else
    log "zram is supported but could not be activated; using disk swap only"
  fi
  printf '%s' "$zram_active"
}

swap_total_kb() {
  awk 'NR>1 && $3 ~ /^[0-9]+$/ {sum+=$3} END{print sum+0}' /proc/swaps 2>/dev/null || echo 0
}

# ---------------------------------------------------------------------------
# Target 0: disable everything n8code manages (but leave unrelated swap alone).
# ---------------------------------------------------------------------------
if [ "$target_gb" -eq 0 ]; then
  if [ -f "$MAIN_SWAPFILE" ] || swap_is_active "$MAIN_SWAPFILE"; then
    if swap_is_active "$MAIN_SWAPFILE"; then
      safe_swapoff "$MAIN_SWAPFILE" || true
    fi
    if ! swap_is_active "$MAIN_SWAPFILE"; then
      rm -f "$MAIN_SWAPFILE" 2>/dev/null || true
    fi
  fi
  cleanup_legacy_swapfiles
  ensure_fstab 0
  disable_zram
  write_state 0 0
  log "disabled by N8CODE_SWAP_GB=0"
  exit 0
fi

# Compute the bytes needed for the managed swapfile after counting unrelated
# active swap (for example a pre-existing /swapfile owned by the admin).
target_kb=$(( target_gb * 1048576 ))
other_kb="$(awk -v main="$MAIN_SWAPFILE" '
  NR > 1 {
    if ($1 == main || $1 ~ /^\/swapfile\.n8code\./ || $1 ~ /^\/dev\/zram/) next
    if ($3 ~ /^[0-9]+$/) total += $3
  }
  END { print total + 0 }
' /proc/swaps 2>/dev/null || echo 0)"
desired_kb=$(( target_kb - other_kb ))
desired_mb=0
if [ "$desired_kb" -ge $(( 32 * 1024 )) ]; then
  desired_mb=$(( (desired_kb + 1023) / 1024 ))
fi

# Another (admin-owned) swapfile already meets the target: retire ours so the
# host converges on one shared swap pool instead of doubling up.
if [ "$desired_mb" -eq 0 ] && { [ -f "$MAIN_SWAPFILE" ] || swap_is_active "$MAIN_SWAPFILE"; }; then
  if swap_is_active "$MAIN_SWAPFILE"; then
    safe_swapoff "$MAIN_SWAPFILE" || true
  fi
  if ! swap_is_active "$MAIN_SWAPFILE"; then
    rm -f "$MAIN_SWAPFILE" 2>/dev/null || true
  fi
fi

# Remove inactive legacy fragments before computing free disk space.
while IFS= read -r legacy; do
  [ -n "$legacy" ] || continue
  if ! swap_is_active "$legacy"; then
    rm -f "$legacy" 2>/dev/null || true
  fi
done < <(legacy_swapfiles)

main_present=0
if [ "$desired_mb" -gt 0 ]; then
  desired_bytes=$(( desired_mb * 1048576 ))
  main_size_bytes=0
  if [ -f "$MAIN_SWAPFILE" ]; then
    main_size_bytes="$(stat -c %s "$MAIN_SWAPFILE" 2>/dev/null || echo 0)"
  fi
  main_active=0
  swap_is_active "$MAIN_SWAPFILE" && main_active=1

  if [ "$main_active" = "1" ] && [ "$main_size_bytes" = "$desired_bytes" ]; then
    main_present=1
    log "swapfile ${MAIN_SWAPFILE} already active at $(( desired_mb / 1024 )) GiB"
  elif [ "$main_active" = "1" ]; then
    # Replace the active file safely: create + validate a new complete file
    # first, then swap off the old one only when RAM can absorb its pages.
    usable_kb="$(usable_disk_kb)"
    if [ "$usable_kb" -lt "$(( desired_mb * 1024 ))" ]; then
      main_present=1
      log "keeping existing ${MAIN_SWAPFILE}; not enough disk headroom to resize to ${desired_mb} MiB"
    elif create_and_validate_swapfile "$TEMP_SWAPFILE" "$desired_mb"; then
      if safe_swapoff "$MAIN_SWAPFILE"; then
        rm -f "$MAIN_SWAPFILE" 2>/dev/null || true
        mv -f "$TEMP_SWAPFILE" "$MAIN_SWAPFILE"
        if activate_swapfile "$MAIN_SWAPFILE"; then
          main_present=1
          log "resized ${MAIN_SWAPFILE} to ${desired_mb} MiB"
        else
          rm -f "$MAIN_SWAPFILE" 2>/dev/null || true
          log "could not activate resized ${MAIN_SWAPFILE}"
        fi
      else
        rm -f "$TEMP_SWAPFILE" 2>/dev/null || true
        main_present=1
        log "keeping existing ${MAIN_SWAPFILE}; not enough RAM headroom to swap it off safely"
      fi
    else
      rm -f "$TEMP_SWAPFILE" 2>/dev/null || true
      main_present=1
      log "could not create resized swapfile; keeping existing ${MAIN_SWAPFILE}"
    fi
  else
    # No active managed main file: create fresh, staying within the disk reserve.
    usable_kb="$(usable_disk_kb)"
    if [ "$usable_kb" -lt $(( 64 * 1024 )) ]; then
      log "not enough free space on / to create swap (keeping $(( $(disk_reserve_kb "$(disk_total_kb)") / 1024 )) MiB reserve)"
    else
      max_mb=$(( usable_kb / 1024 ))
      size_mb="$desired_mb"
      if [ "$size_mb" -gt "$max_mb" ]; then
        size_mb="$max_mb"
        log "reducing swapfile from ${desired_mb} MiB to ${size_mb} MiB to keep disk reserve free"
      fi
      if [ "$size_mb" -ge 64 ]; then
        rm -f "$MAIN_SWAPFILE" 2>/dev/null || true
        if create_and_validate_swapfile "$MAIN_SWAPFILE" "$size_mb"; then
          if activate_swapfile "$MAIN_SWAPFILE"; then
            main_present=1
            log "activated ${MAIN_SWAPFILE} (${size_mb} MiB)"
          else
            rm -f "$MAIN_SWAPFILE" 2>/dev/null || true
            log "could not activate ${MAIN_SWAPFILE}"
          fi
        fi
      fi
    fi
  fi
fi

# Retire legacy fragments after the new main file is active so reclaim pressure
# can spill to it. If the target could not be reached (disk or RAM headroom),
# keep the active fragments in fstab so reboot does not lose swap capacity.
main_size_now=0
if [ -f "$MAIN_SWAPFILE" ]; then
  main_size_now="$(stat -c %s "$MAIN_SWAPFILE" 2>/dev/null || echo 0)"
fi
if [ "$desired_mb" -eq 0 ]; then
  # Admin-owned swap already meets the target; our file retires on reboot if
  # it could not be swapped off safely right now.
  main_present=0
elif swap_is_active "$MAIN_SWAPFILE"; then
  main_present=1
else
  main_present=0
fi
legacy_cleanup=1
if [ "$desired_mb" -gt 0 ]; then
  if [ "$main_present" != "1" ] || [ "$main_size_now" -lt "$(( desired_mb * 1048576 ))" ]; then
    legacy_cleanup=0
  fi
fi
if [ "$legacy_cleanup" = "1" ]; then
  cleanup_legacy_swapfiles
else
  log "keeping legacy swap fragments until ${MAIN_SWAPFILE} reaches the ${desired_mb} MiB target"
fi
ensure_fstab "$main_present" "$(( 1 - legacy_cleanup ))"

zram_active="$(setup_zram)"
write_state "$target_gb" "$zram_active"

total_swap_kb="$(swap_total_kb)"
log "host swap configured: target ${target_gb} GiB, total active $(( total_swap_kb / 1024 )) MiB, zram ${zram_active}"
