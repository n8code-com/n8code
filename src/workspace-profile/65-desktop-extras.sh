# ---------------------------------------------------------------------------
# Desktop extras: hide Evolution's alarm/source registry autostart
# ---------------------------------------------------------------------------
if id -u dev >/dev/null 2>&1; then
  install -d -m 0700 -o dev -g dev /home/dev/.config/autostart
  cat > /home/dev/.config/autostart/org.gnome.Evolution-alarm-notify.desktop <<'EVOLUTION'
[Desktop Entry]
Type=Application
Name=Evolution Alarm Notify
Exec=/bin/true
Hidden=true
X-GNOME-Autostart-enabled=false
EVOLUTION
  chown -R dev:dev /home/dev/.config/autostart

  DEV_UID="$(id -u dev)"
  if [ -d "/run/user/${DEV_UID}" ]; then
    runuser -u dev -- env XDG_RUNTIME_DIR="/run/user/${DEV_UID}" \
      systemctl --user mask evolution-source-registry.service evolution-alarm-notify.service 2>/dev/null || true
  fi
  pkill -u dev -f evolution-alarm-notify 2>/dev/null || true
  pkill -u dev -f evolution-source-registry 2>/dev/null || true
  pkill -u dev -f evolution-calendar-factory 2>/dev/null || true
fi
