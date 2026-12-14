# light-locker locks the screen when the KasmVNC client disconnects and adds a
# black overlay. Remove it from the session.
if id -u dev >/dev/null 2>&1; then
  pkill -u dev -x light-locker 2>/dev/null || true
fi
rm -f /etc/xdg/autostart/light-locker.desktop
systemctl disable --now light-locker 2>/dev/null || true

# Removed desktop transports: delete the old packages, helpers and units from
# existing workspaces. KasmVNC is the only desktop.
systemctl disable --now xrdp xrdp-sesman n8code-novnc n8code-selkies 2>/dev/null || true
rm -f /usr/local/bin/n8code-novnc /usr/local/bin/cloud9-novnc \
  /usr/local/bin/n8code-selkies /usr/local/bin/cloud9-selkies
rm -f /etc/systemd/system/n8code-novnc.service /etc/systemd/system/cloud9-novnc.service \
  /etc/systemd/system/n8code-selkies.service /etc/systemd/system/cloud9-selkies.service
systemctl daemon-reload
# One apt transaction for every removed desktop method, including the
# tigervnc/xorgxrdp/python-novnc packages the old metapackages left behind.
# Only run it when at least one of them is actually installed.
if [ "$(cat /etc/n8code/desktop-legacy-cleanup 2>/dev/null || true)" != "1" ]; then
  legacy_packages=""
  for pkg in light-locker novnc websockify x11vnc xrdp python3-novnc \
    python3-websockify xorgxrdp pipewire-module-xrdp libpipewire-0.3-modules-xrdp \
    tigervnc-standalone-server tigervnc-common tigervnc-tools; do
    dpkg -s "$pkg" >/dev/null 2>&1 && legacy_packages="$legacy_packages $pkg"
  done
  if [ -n "$legacy_packages" ]; then
    # shellcheck disable=SC2086
    apt-get purge -y $legacy_packages >/dev/null 2>&1 || true
  fi
  printf '1\n' > /etc/n8code/desktop-legacy-cleanup 2>/dev/null || true
fi
rm -rf /usr/share/novnc

# ---------------------------------------------------------------------------
# Remove pre-rename units, helpers and environment files
# ---------------------------------------------------------------------------
# The current image and the blocks above install only n8code-* names. A
# workspace created from an older image can still carry the old units and
# helpers; disable and remove them so nothing wakes up under the old name.
systemctl disable --now \
  cloud9-kasmvnc cloud9-xfdesktop cloud9-opencode cloud9-agent 2>/dev/null || true
rm -f /etc/ssh/sshd_config.d/99-cloud9-sessions.conf
rm -f /usr/local/bin/cloud9-kasmvnc /usr/local/bin/cloud9-session \
  /usr/local/bin/cloud9-xfdesktop /usr/local/bin/cloud9-opencode \
  /usr/local/bin/cloud9-agent /usr/local/bin/cloud9-workspace-profile \
  /usr/local/bin/cloud9-android
rm -f /etc/systemd/system/cloud9-kasmvnc.service \
  /etc/systemd/system/cloud9-xfdesktop.service \
  /etc/systemd/system/cloud9-opencode.service \
  /etc/systemd/system/cloud9-agent.service
if [ ! -f /etc/n8code/agent.env ] && [ -f /etc/cloud9/agent.env ]; then
  install -d -m 0755 /etc/n8code
  cp /etc/cloud9/agent.env /etc/n8code/agent.env
fi
rm -rf /etc/cloud9
systemctl daemon-reload

# Keep the session launcher out of boot; the app starts it explicitly.
systemctl disable n8code-kasmvnc n8code-xfdesktop n8code-opencode 2>/dev/null || true
