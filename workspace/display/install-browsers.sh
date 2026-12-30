#!/bin/sh
# Install the browsers selected for this server's shared display container.
# Sourced from workspace/display/Dockerfile while its apt helper is in scope;
# N8CODE_BROWSERS is a comma-separated list of firefox, chrome, edge, opera.

# The Dockerfile defines apt_with_fallback in the same shell before sourcing
# this script. Keep a plain apt-get fallback for running the script directly.
browser_apt_with_fallback() {
  if command -v apt_with_fallback >/dev/null 2>&1; then
    apt_with_fallback "$@"
  else
    DEBIAN_FRONTEND=noninteractive "$@"
  fi
}

browser_apt_update() {
  browser_apt_with_fallback apt-get update
}

browser_apt_install() {
  browser_apt_with_fallback apt-get install -y --no-install-recommends "$@"
}

browser_install_firefox() {
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/packages.mozilla.org.asc ]; then
    curl --proto '=https' --tlsv1.2 -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg \
      -o /etc/apt/keyrings/packages.mozilla.org.asc
  fi
  cat > /etc/apt/sources.list.d/mozilla.list <<'MOZILLA_REPO'
deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main
MOZILLA_REPO
  cat > /etc/apt/preferences.d/mozilla <<'MOZILLA_PIN'
Package: *
Pin: origin packages.mozilla.org
Pin-Priority: 1000
MOZILLA_PIN
  browser_apt_update
  if command -v snap >/dev/null 2>&1 && snap list firefox >/dev/null 2>&1; then
    snap remove --terminate firefox >/dev/null 2>&1 || true
  fi
  case "$(dpkg-query -W -f='${Version}' firefox 2>/dev/null || true)" in
    1:*snap*) apt-get purge -y firefox >/dev/null 2>&1 || true ;;
  esac
  browser_apt_install --allow-downgrades firefox
  update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
}

browser_install_chrome() {
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/google-chrome.gpg ]; then
    curl --proto '=https' --tlsv1.2 -fsSL https://dl.google.com/linux/linux_signing_key.pub \
      | gpg --dearmor --yes -o /etc/apt/keyrings/google-chrome.gpg
  fi
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main\n' \
    > /etc/apt/sources.list.d/google-chrome.list
  browser_apt_update
  browser_apt_install google-chrome-stable
  update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
}

browser_install_edge() {
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/microsoft-edge.gpg ]; then
    curl --proto '=https' --tlsv1.2 -fsSL https://packages.microsoft.com/keys/microsoft.asc \
      | gpg --dearmor --yes -o /etc/apt/keyrings/microsoft-edge.gpg
  fi
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/microsoft-edge.gpg] https://packages.microsoft.com/repos/edge stable main\n' \
    > /etc/apt/sources.list.d/microsoft-edge.list
  browser_apt_update
  browser_apt_install microsoft-edge-stable
  update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
}

browser_install_opera() {
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/opera.gpg ]; then
    curl --proto '=https' --tlsv1.2 -fsSL https://deb.opera.com/archive.key \
      | gpg --dearmor --yes -o /etc/apt/keyrings/opera.gpg
  fi
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/opera.gpg] https://deb.opera.com/opera-stable/ stable non-free\n' \
    > /etc/apt/sources.list.d/opera-stable.list
  browser_apt_update
  browser_apt_install opera-stable
  update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
}

for _n8code_browser in $(printf '%s' "${N8CODE_BROWSERS:-}" | tr ',' ' '); do
  case "$_n8code_browser" in
    firefox) browser_install_firefox ;;
    chrome) browser_install_chrome ;;
    edge) browser_install_edge ;;
    opera) browser_install_opera ;;
    *) echo "n8code: unknown browser '${_n8code_browser}'" >&2; exit 1 ;;
  esac
done
