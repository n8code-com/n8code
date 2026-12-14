# ---------------------------------------------------------------------------
# Logging: journald only, volatile, small
# ---------------------------------------------------------------------------
install -d -m 0755 /etc/systemd/journald.conf.d
journald_conf=/etc/systemd/journald.conf.d/99-n8code-lean.conf
if [ ! -f "$journald_conf" ] || ! grep -qx 'Storage=volatile' "$journald_conf" 2>/dev/null; then
  cat > "$journald_conf" <<'JOURNALD'
[Journal]
Storage=volatile
RuntimeMaxUse=32M
JOURNALD
  systemctl restart systemd-journald 2>/dev/null || true
fi
