# ---------------------------------------------------------------------------
# Services that are not useful in a N8code workspace
# ---------------------------------------------------------------------------
SERVICES=(
  n8code-agent
  n8code-selkies
  n8code-novnc
  xrdp
  xrdp-sesman
  cups
  cups-browsed
  avahi-daemon
  apport
  unattended-upgrades
  rsyslog
  ModemManager
  wpa_supplicant
  NetworkManager
  NetworkManager-dispatcher
  NetworkManager-wait-online
  console-getty
  udisks2
  upower
  bluetooth
)
# One transaction instead of one D-Bus round-trip per unit.
systemctl disable --now "${SERVICES[@]}" 2>/dev/null || true
systemctl disable --now cups.socket avahi-daemon.socket 2>/dev/null || true
# Mask the socket/D-Bus-activated services so they cannot come back on demand.
# systemd-networkd owns eth0 in the Docker workspace; NetworkManager is
# unmanaged and unnecessary. Unmask if printing, mDNS or a desktop disk UI is
# needed again.
systemctl mask cups.service cups.socket cups-browsed.service \
  avahi-daemon.service avahi-daemon.socket apport.service \
  NetworkManager.service NetworkManager-dispatcher.service \
  NetworkManager-wait-online.service udisks2.service upower.service \
  2>/dev/null || true

# ---------------------------------------------------------------------------
# sshd: allow many concurrent channels over one workspace SSH connection
# ---------------------------------------------------------------------------
# The workbench keeps several terminal, SFTP, Git and agent channels open on
# the same SSH connection. OpenSSH defaults to MaxSessions 10 per connection;
# `MaxSessions 0` disables sessions entirely, so use a high finite value.
# This drop-in lives inside the workspace container and never touches the VPS
# host sshd.
install -d -m 0755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/99-n8code-sessions.conf <<'N8CODE_SSHD'
# N8code: multi-panel terminals + SFTP + Git over one connection.
MaxSessions 100
# Keep the transport alive while a terminal is idle. The API and desktop SSH
# clients also send keepalives; this server-side pair covers the other
# direction and lets sshd reap only a genuinely dead client after about ten
# minutes.
ClientAliveInterval 30
ClientAliveCountMax 20
TCPKeepAlive yes
N8CODE_SSHD
chmod 0644 /etc/ssh/sshd_config.d/99-n8code-sessions.conf
# Drop-ins are read only because Ubuntu enables Include in sshd_config.
if /usr/sbin/sshd -t >/dev/null 2>&1; then
  systemctl reload ssh 2>/dev/null || systemctl restart ssh 2>/dev/null || true
else
  log "sshd config validation failed; leaving the running sshd untouched"
fi
