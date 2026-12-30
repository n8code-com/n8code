# ---------------------------------------------------------------------------
# Desktop browser: Firefox (Mozilla deb) + a display-aware xdg-open
# ---------------------------------------------------------------------------
# The image ships no browser, so any tool that auto-opens a URL (Vite --open,
# Storybook, Docusaurus, gh, OAuth helpers) dies with "spawn xdg-open ENOENT".
# Ubuntu 24.04's `firefox` package is a snap shim; install the Mozilla deb
# instead. The wrapper opens the URL in the KasmVNC desktop when it is running
# and otherwise prints it and succeeds, so dev servers keep going.
BROWSER_PROFILE_VERSION="2"

# Ubuntu's firefox deb is a snap transition package (epoch 1:1snap1) and a snap
# shim can satisfy `command -v firefox` without providing a desktop entry.
# Require Mozilla's real deb so the workspace menu gets a working browser.
firefox_is_mozilla_deb() {
  local version real
  version="$(dpkg-query -W -f='${Version}' firefox 2>/dev/null || true)"
  case "$version" in
    ""|1:*snap*) return 1 ;;
    *build*) ;;
    *) return 1 ;;
  esac
  real="$(readlink -f "$(command -v firefox 2>/dev/null || true)" 2>/dev/null || true)"
  [ "$real" = "/usr/lib/firefox/firefox" ]
}

backup_snap_firefox_data() {
  [ -d /home/dev/snap/firefox ] || return 0
  local backup_dir=/home/dev/.n8code/backups
  local backup
  backup="$backup_dir/firefox-snap-$(date +%Y%m%d-%H%M%S).tar.gz"
  # Name the .n8code parent explicitly: install -d only owns named leaf dirs.
  install -d -m 0711 -o dev -g dev /home/dev/.n8code 2>/dev/null || return 0
  chown dev:dev /home/dev/.n8code 2>/dev/null || true
  chmod 0711 /home/dev/.n8code 2>/dev/null || true
  install -d -m 0700 -o dev -g dev "$backup_dir" 2>/dev/null || return 0
  tar -C /home/dev/snap -czf "$backup" firefox 2>/dev/null || true
  chown dev:dev "$backup" 2>/dev/null || true
}

remove_snap_firefox() {
  if command -v snap >/dev/null 2>&1 && snap list firefox >/dev/null 2>&1; then
    log "removing the snap Firefox"
    backup_snap_firefox_data
    snap remove --terminate firefox >/dev/null 2>&1 || return 1
  fi
  local version
  version="$(dpkg-query -W -f='${Version}' firefox 2>/dev/null || true)"
  case "$version" in
    1:*snap*)
      log "purging Ubuntu's firefox snap transition package"
      apt-get purge -y firefox >/dev/null 2>&1 || return 1
      ;;
  esac
  return 0
}

install_n8code_browser() {
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/packages.mozilla.org.asc ]; then
    curl --proto '=https' --tlsv1.2 -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg \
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
  N8CODE_APT_UPDATED=0
  apt_update_once || return 1
  remove_snap_firefox || return 1
  # The epoch on Ubuntu's 1:1snap1 package makes it look newer than Mozilla's
  # 161.0.1~build1; --allow-downgrades makes the replacement reliable.
  apt-get install -y --no-install-recommends --allow-downgrades \
    firefox xdg-utils desktop-file-utils || return 1
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
  fi
  firefox_is_mozilla_deb || return 1
  [ -f /usr/share/applications/firefox.desktop ] || return 1
  return 0
}

# Firefox is a bundle, not part of the base image. Install it only when the
# workspace selected it; the bundle installer records the id before calling this
# profile so the browser settings below are applied in the same run.
if grep -qx firefox /etc/n8code/bundles 2>/dev/null; then
  if ! firefox_is_mozilla_deb || [ ! -f /usr/share/applications/firefox.desktop ]; then
    if install_n8code_browser; then
      printf '%s\n' "$BROWSER_PROFILE_VERSION" > /etc/n8code/browser-profile
      log "installed Firefox from the Mozilla deb"
    else
      # Do not advance the browser marker: the control plane re-applies the
      # profile on the next start until the install succeeds.
      log "browser install failed; retrying on the next workspace start"
    fi
  elif [ "$(cat /etc/n8code/browser-profile 2>/dev/null || true)" != "$BROWSER_PROFILE_VERSION" ]; then
    printf '%s\n' "$BROWSER_PROFILE_VERSION" > /etc/n8code/browser-profile
    log "browser already installed"
  fi
else
  log "Firefox is a bundle; skipping the browser install"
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
elif id -u dev >/dev/null 2>&1 && [ -f /usr/share/applications/google-chrome.desktop ]; then
  install -d -m 0755 -o dev -g dev /home/dev/.config
  if command -v xdg-mime >/dev/null 2>&1; then
    runuser -u dev -- env HOME=/home/dev xdg-mime default google-chrome.desktop \
      x-scheme-handler/http x-scheme-handler/https text/html >/dev/null 2>&1 || true
  fi
  if command -v xdg-settings >/dev/null 2>&1; then
    runuser -u dev -- env HOME=/home/dev xdg-settings set default-web-browser \
      google-chrome.desktop >/dev/null 2>&1 || true
  fi
elif id -u dev >/dev/null 2>&1 && [ -f /usr/share/applications/microsoft-edge.desktop ]; then
  install -d -m 0755 -o dev -g dev /home/dev/.config
  if command -v xdg-mime >/dev/null 2>&1; then
    runuser -u dev -- env HOME=/home/dev xdg-mime default microsoft-edge.desktop \
      x-scheme-handler/http x-scheme-handler/https text/html >/dev/null 2>&1 || true
  fi
  if command -v xdg-settings >/dev/null 2>&1; then
    runuser -u dev -- env HOME=/home/dev xdg-settings set default-web-browser \
      microsoft-edge.desktop >/dev/null 2>&1 || true
  fi
elif id -u dev >/dev/null 2>&1 && [ -f /usr/share/applications/opera.desktop ]; then
  install -d -m 0755 -o dev -g dev /home/dev/.config
  if command -v xdg-mime >/dev/null 2>&1; then
    runuser -u dev -- env HOME=/home/dev xdg-mime default opera.desktop \
      x-scheme-handler/http x-scheme-handler/https text/html >/dev/null 2>&1 || true
  fi
  if command -v xdg-settings >/dev/null 2>&1; then
    runuser -u dev -- env HOME=/home/dev xdg-settings set default-web-browser \
      opera.desktop >/dev/null 2>&1 || true
  fi
fi
