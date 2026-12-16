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
# Boot persistence: pool loop device before Incus, bridge forwarding after Docker
# ---------------------------------------------------------------------------
UNIT_CHANGED=0
write_unit() {
  local path="$1" tmp
  tmp="$(mktemp)"
  cat >"$tmp"
  if cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
  else
    install -m 0644 "$tmp" "$path"
    rm -f "$tmp"
    UNIT_CHANGED=1
  fi
}

write_unit /etc/systemd/system/n8code-incus-fast-loop.service <<EOF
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

if [ ! -f /etc/sysctl.d/99-n8code-incus.conf ] \
  || ! grep -qx 'net.ipv4.ip_forward = 1' /etc/sysctl.d/99-n8code-incus.conf 2>/dev/null; then
  cat > /etc/sysctl.d/99-n8code-incus.conf <<'EOF'
net.ipv4.ip_forward = 1
EOF
  sysctl -p /etc/sysctl.d/99-n8code-incus.conf >/dev/null 2>&1 || sysctl --system >/dev/null
fi

if [ "$ENABLE_FORWARD_UNIT" = "1" ]; then
  write_unit /etc/systemd/system/n8code-incus-forward.service <<'EOF'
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

if [ "$UNIT_CHANGED" = "1" ]; then
  systemctl daemon-reload
fi
systemctl enable n8code-incus-fast-loop.service >/dev/null 2>&1 || true
systemctl start n8code-incus-fast-loop.service >/dev/null 2>&1 || true
if [ "$ENABLE_FORWARD_UNIT" = "1" ]; then
  systemctl enable n8code-incus-forward.service >/dev/null 2>&1 || true
  systemctl start n8code-incus-forward.service >/dev/null 2>&1 || true
  systemd-analyze verify n8code-incus-fast-loop.service n8code-incus-forward.service 2>/dev/null || true
else
  systemd-analyze verify n8code-incus-fast-loop.service 2>/dev/null || true
fi
