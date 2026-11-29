#!/usr/bin/env bash
# N8code workspace in-place profile update.
#
# Phase 1 (conservative): one noVNC transport, no Incus agent, no printing,
# mDNS, crash reporting, unattended upgrades or desktop-indexing extras.
# Agent CLIs are installed on demand, so the image-baked opencode is removed.
# Idempotent; safe to run on an existing workspace while the desktop is up.
#
# Run as root inside the workspace:
#   bash /tmp/n8code-workspace-profile.sh
#
# It installs itself as /usr/local/bin/n8code-workspace-profile so the next
# workspace bootstrap can re-apply it.
#
# Fix propagation: the VERSION marker below is the in-place carrier for
# workspace fixes. After changing this script, bump VERSION, re-bake/publish the
# image, update data/stable-image.json, and roll both OVH and Contabo.
# Control-plane fixes belong in apps/api, not here.
set -u

VERSION="${N8CODE_PROFILE_VERSION:-2026.11.29-firefox}"

log() { printf '[n8code-profile] %s\n' "$*"; }

# ---------------------------------------------------------------------------
# noVNC: wait for the X display and supervise x11vnc
# ---------------------------------------------------------------------------
cat > /usr/local/bin/n8code-novnc <<'N8CODE_NOVNC'
#!/bin/bash
set -u
export HOME=/home/dev
export DISPLAY=:1

for _ in $(seq 1 30); do
  if xdpyinfo -display :1 >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

(
  while true; do
    x11vnc -display :1 -localhost -nopw -forever -shared -rfbport 5900 \
      -o /home/dev/.vnc/x11vnc.log
    sleep 2
  done
) &
X11VNC_SUPERVISOR=$!
trap 'kill "$X11VNC_SUPERVISOR" 2>/dev/null || true' EXIT

exec websockify --web=/usr/share/novnc 0.0.0.0:6081 127.0.0.1:5900
N8CODE_NOVNC
chmod 0755 /usr/local/bin/n8code-novnc

# ---------------------------------------------------------------------------
# Agent CLIs: installed on demand, never baked into the image
# ---------------------------------------------------------------------------
# Older images shipped opencode-ai globally, so the Agent tab always used that
# stale release. Remove it so the control plane installs the current version on
# first use. User config and auth under /home/dev are left untouched.
systemctl stop n8code-opencode 2>/dev/null || true
if command -v opencode >/dev/null 2>&1; then
  log "removing image-baked opencode; it now installs on first use"
  npm uninstall -g opencode-ai >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------------------
# Session launcher: lean by default, start-all for debugging
# ---------------------------------------------------------------------------
cat > /usr/local/bin/n8code-session <<'N8CODE_SESSION'
#!/usr/bin/env bash
set -uo pipefail

LEAN_UNITS=(n8code-kasmvnc n8code-novnc n8code-opencode)
ALL_UNITS=(n8code-kasmvnc n8code-selkies n8code-novnc n8code-opencode xrdp)

usage() {
  echo "usage: n8code-session start|start-all|stop|status" >&2
  exit 2
}

port_open() {
  local port="$1"
  ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
}

wait_for_kasmvnc() {
  for _ in $(seq 1 30); do
    if port_open 6080; then
      return 0
    fi
    sleep 1
  done
  return 1
}

case "${1:-}" in
  start)
    # KasmVNC is the X server and required. noVNC is always started; OpenCode
    # only starts once its CLI has been installed from the Agent tab.
    systemctl start n8code-kasmvnc || exit 1
    wait_for_kasmvnc || {
      echo "KasmVNC did not open port 6080" >&2
      exit 1
    }
    if command -v opencode >/dev/null 2>&1; then
      systemctl start n8code-opencode 2>/dev/null || true
    fi
    systemctl start n8code-novnc 2>/dev/null || true
    ;;
  start-all)
    systemctl start n8code-kasmvnc
    for unit in n8code-selkies n8code-novnc n8code-opencode xrdp; do
      if [ "$unit" = "n8code-opencode" ] && ! command -v opencode >/dev/null 2>&1; then
        continue
      fi
      systemctl start "$unit" 2>/dev/null || true
    done
    wait_for_kasmvnc || {
      echo "KasmVNC did not open port 6080" >&2
      exit 1
    }
    ;;
  stop)
    for unit in "${ALL_UNITS[@]}"; do
      systemctl stop "$unit" 2>/dev/null || true
    done
    ;;
  status)
    systemctl --no-pager --lines=0 status "${ALL_UNITS[@]}" || true
    ;;
  *)
    usage
    ;;
esac
N8CODE_SESSION
chmod 0755 /usr/local/bin/n8code-session

# ---------------------------------------------------------------------------
# Compatibility for images baked before the n8code rename. The current image
# still has cloud9-* units and /usr/local/bin/cloud9-* helpers. Alias the new
# names to the old ones so this profile can migrate a running workspace without
# a rebake; new images install the n8code-* files directly.
# ---------------------------------------------------------------------------
for helper in kasmvnc novnc selkies session; do
  if [ -x "/usr/local/bin/n8code-${helper}" ]; then
    ln -sf "/usr/local/bin/n8code-${helper}" "/usr/local/bin/cloud9-${helper}"
  fi
done
for unit in kasmvnc novnc selkies opencode agent; do
  if [ -f "/etc/systemd/system/cloud9-${unit}.service" ] && \
     [ ! -e "/etc/systemd/system/n8code-${unit}.service" ]; then
    ln -s "/etc/systemd/system/cloud9-${unit}.service" \
      "/etc/systemd/system/n8code-${unit}.service"
  fi
done
systemctl daemon-reload
if [ ! -f /etc/n8code/agent.env ] && [ -f /etc/cloud9/agent.env ]; then
  install -d -m 0755 /etc/n8code
  cp /etc/cloud9/agent.env /etc/n8code/agent.env
fi

# Keep the session launcher out of boot; the app starts it explicitly.
systemctl disable n8code-kasmvnc n8code-novnc n8code-opencode 2>/dev/null || true

# ---------------------------------------------------------------------------
# Logging: journald only, volatile, small
# ---------------------------------------------------------------------------
install -d -m 0755 /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-n8code-lean.conf <<'JOURNALD'
[Journal]
Storage=volatile
RuntimeMaxUse=32M
JOURNALD
systemctl restart systemd-journald 2>/dev/null || true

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

# ---------------------------------------------------------------------------
# Desktop browser: Firefox (Mozilla deb) + a display-aware xdg-open
# ---------------------------------------------------------------------------
# The image ships no browser, so any tool that auto-opens a URL (Vite --open,
# Storybook, Docusaurus, gh, OAuth helpers) dies with "spawn xdg-open ENOENT".
# Ubuntu 24.04's `firefox` package is a snap shim; install the Mozilla deb
# instead. The wrapper opens the URL in the KasmVNC desktop when it is running
# and otherwise prints it and succeeds, so dev servers keep going.
BROWSER_PROFILE_VERSION="1"

install_n8code_browser() {
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/packages.mozilla.org.asc ]; then
    curl -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg \
      -o /etc/apt/keyrings/packages.mozilla.org.asc || return 1
  fi
  cat > /etc/apt/sources.list.d/mozilla.list <<'MOZILLA_REPO'
deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main
MOZILLA_REPO
  cat > /etc/apt/preferences.d/mozilla <<'MOZILLA_PIN'
Package: *
Pin: origin packages.mozilla.org
Pin-Priority: 1000
MOZILLA_PIN
  export DEBIAN_FRONTEND=noninteractive
  apt-get update || return 1
  apt-get install -y --no-install-recommends firefox xdg-utils desktop-file-utils || return 1
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
  fi
  return 0
}

if [ "$(cat /etc/n8code/browser-profile 2>/dev/null || true)" != "$BROWSER_PROFILE_VERSION" ]; then
  if command -v firefox >/dev/null 2>&1 && [ -x /usr/bin/xdg-open ]; then
    printf '%s\n' "$BROWSER_PROFILE_VERSION" > /etc/n8code/browser-profile
    log "browser already installed"
  elif install_n8code_browser; then
    printf '%s\n' "$BROWSER_PROFILE_VERSION" > /etc/n8code/browser-profile
    log "installed Firefox and xdg-utils"
  else
    # Do not advance the browser marker: the control plane re-applies the
    # profile on the next start until the install succeeds.
    log "browser install failed; retrying on the next workspace start"
  fi
fi

install -d -m 0755 /etc/firefox/policies
cat > /etc/firefox/policies/policies.json <<'N8CODE_FIREFOX_POLICIES'
{
  "policies": {
    "DisableAppUpdate": true,
    "DisableTelemetry": true,
    "DisableFirefoxStudies": true,
    "DisablePocket": true,
    "DontCheckDefaultBrowser": true,
    "OverrideFirstRunPage": "",
    "OverridePostUpdatePage": "",
    "NoDefaultBookmarks": true
  }
}
N8CODE_FIREFOX_POLICIES

cat > /usr/local/bin/xdg-open <<'N8CODE_XDG_OPEN'
#!/usr/bin/env bash
# N8code workspace xdg-open:
# - inside the desktop (DISPLAY set) delegate to the real xdg-open;
# - from an SSH terminal with KasmVNC running, open in the desktop on :1;
# - with no desktop, print the URL and exit 0 so dev servers do not fail.
set -u
REAL=/usr/bin/xdg-open
url=""
for arg in "$@"; do
  case "$arg" in
    http://*|https://*) url="$arg" ;;
  esac
done

run_real() {
  if [ ! -x "$REAL" ]; then
    return 1
  fi
  if [ "$(id -u)" -eq 0 ]; then
    if [ -f /home/dev/.Xauthority ]; then
      exec runuser -u dev -- env HOME=/home/dev DISPLAY="${DISPLAY:-:1}" \
        XAUTHORITY=/home/dev/.Xauthority "$REAL" "$@"
    fi
    exec runuser -u dev -- env HOME=/home/dev DISPLAY="${DISPLAY:-:1}" "$REAL" "$@"
  fi
  if [ -z "${XAUTHORITY:-}" ] && [ -f /home/dev/.Xauthority ]; then
    export XAUTHORITY=/home/dev/.Xauthority
  fi
  exec "$REAL" "$@"
}

if [ -n "${DISPLAY:-}" ]; then
  run_real "$@" && exit 0
fi

if [ -S /tmp/.X11-unix/X1 ] && systemctl is-active --quiet n8code-kasmvnc 2>/dev/null; then
  export DISPLAY=:1
  run_real "$@" && exit 0
fi

if [ -n "$url" ]; then
  printf 'N8code: the desktop is not running. Start it, or open %s in the N8code Browser panel.\n' "$url"
else
  printf 'N8code: xdg-open needs the desktop (or a real display) in this workspace.\n' >&2
fi
exit 0
N8CODE_XDG_OPEN
chmod 0755 /usr/local/bin/xdg-open

if id -u dev >/dev/null 2>&1 && [ -f /usr/share/applications/firefox.desktop ]; then
  install -d -m 0755 -o dev -g dev /home/dev/.config
  if command -v xdg-mime >/dev/null 2>&1; then
    runuser -u dev -- env HOME=/home/dev xdg-mime default firefox.desktop \
      x-scheme-handler/http x-scheme-handler/https text/html >/dev/null 2>&1 || true
  fi
  if command -v xdg-settings >/dev/null 2>&1; then
    runuser -u dev -- env HOME=/home/dev xdg-settings set default-web-browser \
      firefox.desktop >/dev/null 2>&1 || true
  fi
fi

# ---------------------------------------------------------------------------
# Services that are not useful in a N8code workspace
# ---------------------------------------------------------------------------
SERVICES=(
  n8code-agent
  n8code-selkies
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
for unit in "${SERVICES[@]}"; do
  systemctl disable --now "$unit" 2>/dev/null || true
done
systemctl disable --now cups.socket avahi-daemon.socket 2>/dev/null || true

# Mask the socket/D-Bus-activated services so they cannot come back on demand.
# systemd-networkd owns eth0 in the Incus workspace; NetworkManager is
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
N8CODE_SSHD
chmod 0644 /etc/ssh/sshd_config.d/99-n8code-sessions.conf
# Drop-ins are read only because Ubuntu enables Include in sshd_config.
if /usr/sbin/sshd -t >/dev/null 2>&1; then
  systemctl reload ssh 2>/dev/null || systemctl restart ssh 2>/dev/null || true
else
  log "sshd config validation failed; leaving the running sshd untouched"
fi

# ---------------------------------------------------------------------------
# Restart noVNC only if the desktop is already running
# ---------------------------------------------------------------------------
if systemctl is-active --quiet n8code-novnc 2>/dev/null; then
  systemctl restart n8code-novnc 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Record the profile version and install this script for future bootstraps
# ---------------------------------------------------------------------------
install -d -m 0755 /etc/n8code
printf '%s\n' "$VERSION" > /etc/n8code/workspace-profile
case "${0:-}" in
  */n8code-workspace-profile|*/workspace-inplace.sh)
    install -m 0755 "$0" /usr/local/bin/n8code-workspace-profile 2>/dev/null || true
    ;;
esac

log "profile ${VERSION} applied"
exit 0
