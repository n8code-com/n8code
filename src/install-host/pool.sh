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
# Storage pool: LVM-thin loop by default (ext4 volumes), btrfs on request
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
  read -r disk_total_kb disk_avail_kb <<EOF
$(df -Pk / | awk 'NR==2 {print $2, $4}')
EOF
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
    # tolerate a timeout and verify the result afterwards. Stdin comes from
    # /dev/null: the lvm create can block forever reading a confirmation
    # prompt from an inherited pipe (proven on Ubuntu 24.04 cx23, 2026-12-16;
    # each retry then burned the full 300s timeout).
    if [ "$POOL_DRIVER" = "lvm" ]; then
      # Incus 6.x mishandles a raw block device for the LVM driver ("Failed to
      # wipe headers from disk \"<pool>\""), so create the volume group here and
      # let Incus own the thin pool inside it.
      pvcreate -y "$LOOP_DEVICE" >/dev/null 2>&1 || true
      vgcreate "$LVM_VG" "$LOOP_DEVICE" >/dev/null 2>&1 || true
      create_error="$(timeout 300 incus storage create "$POOL_NAME" lvm \
        "source=${LVM_VG}" lvm.thinpool_name=n8code </dev/null 2>&1)" || true
    else
      create_error="$(timeout 300 incus storage create "$POOL_NAME" btrfs \
        "source=${LOOP_DEVICE}" source.wipe=true </dev/null 2>&1)" || true
    fi
    if incus storage list --format csv -c n | grep -qx "$POOL_NAME"; then
      create_error=""
      break
    fi
    warn "Pool ${POOL_NAME} create attempt ${attempt}/10 did not land: ${create_error##*$'\n'}"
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
# Grow the loop pool into the host's unused disk
# ---------------------------------------------------------------------------
# The original 30G loop image left most VPS disks unused. Grow it on every
# install and update, always leaving a host reserve and never shrinking.
# `truncate` only extends the sparse loop file; the pool allocates blocks as
# they are written (btrfs subvolumes, or the LVM thin pool). Existing
# containers and their data are untouched.
grow_pool() {
  local loopdev mountpoint current_kb avail_kb total_kb reserve_kb grow_kb target_kb cap_kb
  [ -f "$POOL_PATH" ] || return 0
  loopdev="$(losetup -j "$POOL_PATH" | cut -d: -f1 | head -1)"
  [ -n "$loopdev" ] || return 0
  mountpoint="/var/lib/incus/storage-pools/${POOL_NAME}"
  [ -d "$mountpoint" ] || return 0
  current_kb=$(( $(stat -c%s "$POOL_PATH") / 1024 ))
  read -r total_kb avail_kb <<EOF
$(df -Pk / | awk 'NR==2 {print $2, $4}')
EOF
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
