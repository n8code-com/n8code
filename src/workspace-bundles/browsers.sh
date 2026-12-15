bundle_firefox() {
  if have firefox && [ -f /usr/share/applications/firefox.desktop ]; then
    mark_installed firefox
    return 0
  fi
  log "installing Firefox"
  # Mark first: the workspace profile installs the browser only when the id is
  # recorded, and it applies the policies and the xdg-open wrapper in the same
  # run. Unmark on failure so the next start retries.
  mark_installed firefox
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/packages.mozilla.org.asc ]; then
    curl --proto '=https' --tlsv1.2 -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg \
      -o /etc/apt/keyrings/packages.mozilla.org.asc >/dev/null 2>&1 \
      || { unmark_installed firefox; return 1; }
  fi
  printf 'deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main\n' \
    >/etc/apt/sources.list.d/mozilla.list
  cat > /etc/apt/preferences.d/mozilla <<'MOZILLA_PIN'
Package: *
Pin: origin packages.mozilla.org
Pin-Priority: 1000
MOZILLA_PIN
  # Ubuntu's firefox deb is a snap transition package; remove it first so the
  # Mozilla deb can take over, and allow the epoch downgrade.
  if command -v snap >/dev/null 2>&1 && snap list firefox >/dev/null 2>&1; then
    snap remove --terminate firefox >/dev/null 2>&1 || true
  fi
  case "$(dpkg-query -W -f='${Version}' firefox 2>/dev/null || true)" in
    1:*snap*) apt-get purge -y firefox >/dev/null 2>&1 || true ;;
  esac
  N8CODE_APT_UPDATED=0
  apt_update_once || true
  if ! apt-get install -y --no-install-recommends --allow-downgrades firefox >/dev/null 2>&1; then
    unmark_installed firefox
    return 1
  fi
  if [ -x /usr/local/bin/n8code-workspace-profile ]; then
    # --force so the browser policies and the xdg-open wrapper are applied even
    # when the profile version marker already matches.
    /usr/local/bin/n8code-workspace-profile --force >/dev/null 2>&1 || true
  fi
  have firefox || { unmark_installed firefox; return 1; }
}

bundle_chrome() {
  if have google-chrome || have google-chrome-stable; then
    mark_installed chrome
    return 0
  fi
  log "installing Google Chrome"
  install -d -m 0755 /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/google-chrome.gpg ]; then
    curl --proto '=https' --tlsv1.2 -fsSL https://dl.google.com/linux/linux_signing_key.pub \
      | gpg --dearmor --yes -o /etc/apt/keyrings/google-chrome.gpg >/dev/null 2>&1 \
      || { unmark_installed chrome; return 1; }
  fi
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main\n' \
    >/etc/apt/sources.list.d/google-chrome.list
  N8CODE_APT_UPDATED=0
  apt_update_once || true
  if ! pkg google-chrome-stable >/dev/null 2>&1; then
    log "could not install Google Chrome"
    return 1
  fi
  if ! have google-chrome && ! have google-chrome-stable; then
    log "Google Chrome binary is missing after install"
    return 1
  fi
  mark_installed chrome
}

bundle_android() {
  if [ -d /opt/android-sdk ] && [ -d /home/dev/.android/avd ]; then
    mark_installed android
    return 0
  fi
  log "installing the Android SDK and AVD (this takes a while)"
  if [ -x /usr/local/bin/n8code-android-bake ]; then
    /usr/local/bin/n8code-android-bake >/dev/null 2>&1 || return 1
  else
    log "the Android bake script is not installed in this image"
    return 1
  fi
  mark_installed android
}

uninstall_firefox() {
  local selection="$1"
  log "removing Firefox"
  purge_packages firefox || return 1
  rm -f /etc/apt/sources.list.d/mozilla.list \
    /etc/apt/preferences.d/mozilla \
    /etc/apt/keyrings/packages.mozilla.org.asc
  ! have firefox
}

uninstall_chrome() {
  local selection="$1"
  log "removing Google Chrome"
  purge_packages google-chrome-stable || return 1
  rm -f /etc/apt/sources.list.d/google-chrome.list \
    /etc/apt/keyrings/google-chrome.gpg
  ! have google-chrome && ! have google-chrome-stable
}

uninstall_android() {
  local selection="$1"
  log "removing the Android SDK and AVD"
  rm -rf /opt/android-sdk /home/dev/.android/avd
  [ ! -d /opt/android-sdk ] && [ ! -d /home/dev/.android/avd ]
}

