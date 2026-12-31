#!/usr/bin/env bash
# N8code workspace in-place profile update.
#
# Phase 1 (conservative): one KasmVNC desktop, no printing, mDNS, crash
# reporting, unattended upgrades or desktop-indexing extras.
# Agent CLIs are installed on demand from official sources, so the image only
# carries the package managers (npm, pipx, uv) and no agent binary.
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
export DEBIAN_FRONTEND=noninteractive

VERSION="${N8CODE_PROFILE_VERSION:-2026.12.30-no-core-dumps}"

log() { printf '[n8code-profile] %s\n' "$*"; }

# Steady-state fast path: once this profile version is applied there is nothing
# to do on subsequent starts. Pass --force or N8CODE_PROFILE_FORCE=1 to re-run.
FORCE_PROFILE="${N8CODE_PROFILE_FORCE:-0}"
case "${1:-}" in
  --force) FORCE_PROFILE=1 ;;
esac
if [ "$FORCE_PROFILE" != "1" ] \
  && [ "$(cat /etc/n8code/workspace-profile 2>/dev/null || true)" = "$VERSION" ]; then
  exit 0
fi
# ---------------------------------------------------------------------------
# Shared workspace helpers (included in workspace-inplace.sh and
# workspace-bundles.sh by scripts/build-standalone.sh).
# ---------------------------------------------------------------------------

ensure_mise() {
  if [ -x /home/dev/.local/bin/mise ]; then
    return 0
  fi
  log "installing mise for the dev user"
  runuser -u dev -- env HOME=/home/dev SHELL=/bin/bash bash -lc \
    'curl --proto =https --tlsv1.2 -fsSL https://mise.run | sh' >/dev/null 2>&1 || true
  [ -x /home/dev/.local/bin/mise ]
}

ensure_uv() {
  if [ -x /home/dev/.local/bin/uv ]; then
    return 0
  fi
  log "installing uv for the dev user"
  runuser -u dev -- env HOME=/home/dev SHELL=/bin/bash bash -lc \
    'curl --proto =https --tlsv1.2 -fsSL https://astral.sh/uv/install.sh | sh' >/dev/null 2>&1 || true
  [ -x /home/dev/.local/bin/uv ]
}

# Plain `apt-get update` is expensive and the profile/bundles call it from
# several independent blocks. One successful refresh per run is enough; callers
# that add a new repository reset N8CODE_APT_UPDATED=0 first.
apt_update_once() {
  if [ "${N8CODE_APT_UPDATED:-0}" = "1" ]; then
    return 0
  fi
  apt-get update -qq >/dev/null 2>&1 || return 1
  N8CODE_APT_UPDATED=1
  return 0
}
# ---------------------------------------------------------------------------
# Project metadata: one-time migration from the pre-rename folder
# ---------------------------------------------------------------------------
# Pre-rename control planes wrote project metadata to .cloud9. Move it to
# .n8code before any project bootstrap or environment apply runs. If both
# folders exist, merge without overwriting the newer .n8code files.
if [ -d /home/dev/workspace ]; then
  while IFS= read -r -d '' project_dir; do
    legacy_meta="$project_dir/.cloud9"
    [ -d "$legacy_meta" ] || continue
    mkdir -p "$project_dir/.n8code" || continue
    # Never delete the old folder unless the copy actually succeeded.
    if ! cp -an "$legacy_meta/." "$project_dir/.n8code/" 2>/dev/null; then
      log "warning: could not copy legacy metadata in $(basename "$project_dir"); leaving .cloud9 in place"
      continue
    fi
    rm -rf "$legacy_meta"
    if [ -f "$project_dir/.n8code/project.json" ]; then
      sed -i 's/cloud9-/n8code-/g; s/cloud9-shared/n8code-shared/g' \
        "$project_dir/.n8code/project.json" 2>/dev/null || true
    fi
    if [ -d "$project_dir/.git" ]; then
      mkdir -p "$project_dir/.git/info"
      sed -i '/^\.cloud9\/$/d' "$project_dir/.git/info/exclude" 2>/dev/null || true
      grep -qxF '.n8code/' "$project_dir/.git/info/exclude" 2>/dev/null || \
        echo '.n8code/' >> "$project_dir/.git/info/exclude"
    fi
    chown -R dev:dev "$project_dir/.n8code" 2>/dev/null || true
    log "migrated project metadata in $(basename "$project_dir") to .n8code"
  done < <(find /home/dev/workspace -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
fi
# ---------------------------------------------------------------------------
# Never write core dumps into workspace project folders
# ---------------------------------------------------------------------------
# A crashing dev server can drop a multi-GB core.<pid> file on the shared home
# volume and fill the host disk. Disable core dumps for PAM sessions, login
# shells and interactive bash (the Docker image also sets the container limit).
install -d -m 0755 /etc/security/limits.d
printf '%s\n' '* soft core 0' '* hard core 0' > /etc/security/limits.d/99-n8code-nocore.conf
chmod 0644 /etc/security/limits.d/99-n8code-nocore.conf
if [ -f /etc/profile.d/n8code-core.sh ] && ! grep -qxF 'ulimit -c 0 2>/dev/null || true' /etc/profile.d/n8code-core.sh; then
  printf '%s\n' 'ulimit -c 0 2>/dev/null || true' >> /etc/profile.d/n8code-core.sh
fi
if [ -f /etc/bash.bashrc ] && ! grep -qxF 'ulimit -c 0 2>/dev/null || true' /etc/bash.bashrc; then
  printf '%s\n' 'ulimit -c 0 2>/dev/null || true' >> /etc/bash.bashrc
fi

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
# Agent runtimes: package managers only, never the agent CLIs
# ---------------------------------------------------------------------------
# The image carries Node/npm, Python/pipx, uv, git and curl. Every agent in the
# catalogue installs from its official source inside the workspace the first
# time the user selects it. Older rootfs copies may be missing a runtime, so
# repair the base tools here without installing any agent.
need_agent_runtimes=0
command -v node >/dev/null 2>&1 || need_agent_runtimes=1
command -v npm >/dev/null 2>&1 || need_agent_runtimes=1
command -v git >/dev/null 2>&1 || need_agent_runtimes=1
command -v curl >/dev/null 2>&1 || need_agent_runtimes=1
command -v python3 >/dev/null 2>&1 || need_agent_runtimes=1
command -v pipx >/dev/null 2>&1 || need_agent_runtimes=1
if [ "$need_agent_runtimes" = "1" ]; then
  log "repairing the agent runtime packages (node/npm/git/curl/python3/pipx)"
  if apt_update_once; then
    apt-get install -y --no-install-recommends git curl python3 python3-pip pipx >/dev/null 2>&1 \
      || log "warning: could not install one of the agent runtime packages"
  else
    log "warning: apt update failed; agent runtimes may stay incomplete"
  fi
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    log "warning: node/npm are missing; npm-based agents cannot install"
  fi
fi
ensure_uv || log "warning: uv install failed; uv-based agents cannot install"
if test -x /home/dev/.local/bin/uv && ! test -e /usr/local/bin/uv; then
  ln -sf /home/dev/.local/bin/uv /usr/local/bin/uv
fi
if test -x /home/dev/.local/bin/pipx && ! test -e /usr/local/bin/pipx; then
  ln -sf /home/dev/.local/bin/pipx /usr/local/bin/pipx
fi

# Git credential helper: the executable stays in the rootfs (baked into
# the image and refreshed by the control-plane materializer); its source
# copy on the persistent volume lets this profile reinstall it after a
# rootfs replace even before materialization runs. The source contains
# no credentials — it reads them from ~/.config/n8code/git-accounts.json.
if [ -f /home/dev/.config/n8code/git-credential.sh ] && [ ! -x /usr/local/bin/n8code-git-credential ]; then
  install -m 0755 /home/dev/.config/n8code/git-credential.sh /usr/local/bin/n8code-git-credential
fi

# GNU install -d applies owner/mode only to named leaf dirs. Name every home
# config parent and chown explicitly so a root-run profile can never leave
# /home/dev/.config or /home/dev/.local root-owned (OpenCode then fails with
# EACCES mkdir /home/dev/.config/opencode).
install -d -m 0755 -o dev -g dev /home/dev/.local /home/dev/.local/share /home/dev/.local/state /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d
chown dev:dev /home/dev/.local /home/dev/.local/share /home/dev/.local/state /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d 2>/dev/null || true
# Root team provisioning used to create /home/dev/.n8code root-owned 0711,
# which made dev file saves fail with EACCES mkdir /home/dev/.n8code/history.
# Repair ownership (keep 0711 for agent/member traversal to their persistent homes).
install -d -m 0711 -o dev -g dev /home/dev/.n8code
chown dev:dev /home/dev/.n8code 2>/dev/null || true
chmod 0711 /home/dev/.n8code 2>/dev/null || true

# Persistent PHP overrides: package php.ini defaults stay in the
# (replaceable) rootfs and are reinstalled with the bundle; user settings
# live on the persistent volume and are linked into every PHP scan dir,
# so image rebuilds and bundle reinstalls keep them. Name files with a
# 99- prefix so they win over package conf.d entries.
install -d -m 0755 -o dev -g dev /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d
chown dev:dev /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d 2>/dev/null || true
for php_conf_d in /etc/php/*/conf.d /etc/php/*/fpm/conf.d /etc/php/*/cli/conf.d /etc/php/*/apache2/conf.d; do
  [ -d "$php_conf_d" ] || continue
  for php_ini in /home/dev/.config/php/conf.d/*.ini; do
    [ -e "$php_ini" ] || continue
    php_target="$php_conf_d/$(basename "$php_ini")"
    if [ ! -e "$php_target" ] && [ ! -L "$php_target" ]; then
      ln -s "$php_ini" "$php_target"
    fi
  done
done

# ---------------------------------------------------------------------------
# Workspace backup runtime
# ---------------------------------------------------------------------------
# Restic runs inside the workspace and writes to a customer-supplied S3 or
# SFTP destination. The helper is installed by the control plane at start (and
# pushed into the image bake); this block only guarantees the engine exists in
# old rootfs copies. `sshpass` is needed for SFTP password authentication;
# key-only destinations do not use it.
need_backup_packages=0
command -v restic >/dev/null 2>&1 || need_backup_packages=1
command -v sshpass >/dev/null 2>&1 || need_backup_packages=1
if [ "$need_backup_packages" = "1" ]; then
  log "installing the workspace backup runtime (restic, sshpass)"
  if apt_update_once; then
    apt-get install -y --no-install-recommends restic sshpass >/dev/null 2>&1 \
      || log "warning: could not install restic/sshpass; backups stay unavailable"
  else
    log "warning: apt update failed; backups stay unavailable"
  fi
fi
# The backup helper is installed by the image bake and pushed by the control
# plane directly to /usr/local/bin/n8code-backup. Never trust a copy staged in
# world-writable /tmp: any workspace user could plant one for root to execute.
if [ -x /usr/local/bin/n8code-backup ] && command -v restic >/dev/null 2>&1; then
  log "workspace backup helper ready"
fi

# ---------------------------------------------------------------------------
# Session launcher: start KasmVNC
# ---------------------------------------------------------------------------
cat > /usr/local/bin/n8code-session <<'N8CODE_EMBED_1'
#!/usr/bin/env bash
# N8code desktop session launcher.
#
# Usage:
#   n8code-session start
#   n8code-session stop
#   n8code-session status
#
# KasmVNC is the only desktop transport. `start` is idempotent and any legacy
# argument (for example `start novnc`) is ignored so an older desktop build can
# still start the one supported desktop.
set -uo pipefail

ALL_UNITS=(
  n8code-kasmvnc
  n8code-xfdesktop
  n8code-opencode
)

usage() {
  echo "usage: n8code-session start | stop | status" >&2
  exit 2
}

log() { printf '[n8code-session] %s\n' "$*"; }

port_open() {
  local port="$1"
  grep -qE "[:.]${port}$" < <(ss -ltn 2>/dev/null | awk '{print $4}')
}

wait_for_port() {
  local port="$1" seconds="${2:-30}"
  for _ in $(seq 1 "$seconds"); do
    if port_open "$port"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

start_opencode() {
  if command -v opencode >/dev/null 2>&1; then
    systemctl start n8code-opencode 2>/dev/null || true
  fi
}

start_kasmvnc() {
  systemctl start n8code-kasmvnc || {
    log "n8code-kasmvnc failed to start"
    systemctl --no-pager --lines=20 status n8code-kasmvnc 2>/dev/null || true
    return 1
  }
  if ! wait_for_port 6080 30; then
    log "KasmVNC did not open port 6080"
    systemctl --no-pager --lines=20 status n8code-kasmvnc 2>/dev/null || true
    return 1
  fi
  # Keep xfdesktop alive after XFCE session-manager restarts/resizes.
  systemctl start n8code-xfdesktop 2>/dev/null || true
  start_opencode
  return 0
}

case "${1:-}" in
  start)
    start_kasmvnc || exit 1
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
N8CODE_EMBED_1
chmod 0755 /usr/local/bin/n8code-session

# ---------------------------------------------------------------------------
# KasmVNC: HTTP inside the SSH tunnel, private-container bind, configurable
# geometry. TLS was the reason the Electron webview showed a certificate error.
# ---------------------------------------------------------------------------
install -d -m 0755 /etc/kasmvnc
cat > /etc/kasmvnc/kasmvnc.yaml <<'N8CODE_EMBED_2'
network:
  protocol: http
  # The container's network is private (Docker network); the host reaches this
  # port through the SSH tunnel. Binding loopback would make the tunnel fail.
  interface: 0.0.0.0
  websocket_port: 6080
  ssl:
    # The SSH tunnel already encrypts the connection. Plain HTTP avoids the
    # self-signed-certificate error in the Electron webview.
    require_ssl: false

desktop:
  resolution:
    width: 1920
    height: 1080
  allow_resize: true
  pixel_depth: 24
N8CODE_EMBED_2

cat > /usr/local/bin/n8code-kasmvnc <<'N8CODE_EMBED_3'
#!/bin/bash
set -u
export HOME=/home/dev
export DISPLAY=:1

# Per-workspace display geometry. The control plane writes
# /etc/n8code/desktop.conf when the desktop starts; the default stays
# 1920x1080 so older images and manual starts keep working.
GEOMETRY="${N8CODE_DESKTOP_GEOMETRY:-1920x1080}"
if [ -r /etc/n8code/desktop.conf ]; then
  CONFIGURED=$(sed -n 's/^N8CODE_DESKTOP_GEOMETRY=//p' /etc/n8code/desktop.conf | head -1)
  if [ -n "${CONFIGURED:-}" ]; then
    GEOMETRY="$CONFIGURED"
  fi
fi
case "$GEOMETRY" in
  [0-9]*x[0-9]*) ;;
  *) GEOMETRY="1920x1080" ;;
esac

# Bind the private container interface, not loopback: the host's SSH tunnel
# connects to the container IP, and KasmVNC's own web server lives on this port.
INTERFACE="${N8CODE_KASMVNC_INTERFACE:-0.0.0.0}"

# KasmVNC reads /etc/kasmvnc/kasmvnc.yaml for the rest of the settings.
# -fg keeps the process in the foreground so systemd can supervise it.
# -select-de XFCE and -xstartup skip the interactive desktop prompt.
args=(
  -fg
  -geometry "$GEOMETRY"
  -depth 24
  -SecurityTypes None
  -select-de XFCE
  -xstartup /home/dev/.vnc/xstartup
  -interface "$INTERFACE"
)
exec /usr/bin/kasmvncserver :1 "${args[@]}"
N8CODE_EMBED_3
chmod 0755 /usr/local/bin/n8code-kasmvnc

# Desktop settings are user-editable state, so the source of truth lives
# on the persistent volume and /etc/n8code/desktop.conf is a symlink to
# it (readers are unchanged). A pre-existing real file is migrated once.
install -d -m 0700 -o dev -g dev /home/dev/.config/n8code
if [ ! -e /home/dev/.config/n8code/desktop.conf ] && [ -f /etc/n8code/desktop.conf ] && [ ! -L /etc/n8code/desktop.conf ]; then
  cp /etc/n8code/desktop.conf /home/dev/.config/n8code/desktop.conf
fi
if [ ! -f /home/dev/.config/n8code/desktop.conf ]; then
  cat > /home/dev/.config/n8code/desktop.conf <<'N8CODE_DESKTOP_CONF'
N8CODE_DESKTOP_GEOMETRY=1920x1080
N8CODE_DESKTOP_TERMINAL=xfce4-terminal
N8CODE_DESKTOP_CONF
  chown dev:dev /home/dev/.config/n8code/desktop.conf
  chmod 0644 /home/dev/.config/n8code/desktop.conf
fi
mkdir -p /etc/n8code
if [ -e /etc/n8code/desktop.conf ] && [ ! -L /etc/n8code/desktop.conf ]; then
  rm -f /etc/n8code/desktop.conf
fi
ln -sfn /home/dev/.config/n8code/desktop.conf /etc/n8code/desktop.conf
# ---------------------------------------------------------------------------
# Desktop terminal choice: XFCE Terminal, XTerm or rxvt-unicode
# ---------------------------------------------------------------------------
# The control plane writes the per-workspace choice to
# ~/.config/n8code/desktop-terminal before KasmVNC starts. This helper reads
# that file and every common XFCE way of opening a terminal goes through it:
# the packaged application entry, the XFCE TerminalEmulator helper (Thunar
# "Open Terminal Here") and any panel launcher that uses either one.
DESKTOP_TERMINAL_PROFILE_VERSION="2"
if [ "$(cat /etc/n8code/desktop-terminal-profile 2>/dev/null || true)" != "$DESKTOP_TERMINAL_PROFILE_VERSION" ]; then
  terminal_packages=()
  command -v xterm >/dev/null 2>&1 || terminal_packages+=(xterm)
  command -v urxvt >/dev/null 2>&1 || terminal_packages+=(rxvt-unicode)
  if [ "${#terminal_packages[@]}" -gt 0 ]; then
    apt_update_once || true
    apt-get install -y --no-install-recommends "${terminal_packages[@]}" || true
  fi

  cat > /usr/local/bin/n8code-desktop-terminal <<'N8CODE_DESKTOP_TERMINAL'
#!/bin/bash
# Launch the GUI terminal selected in n8code Settings → Terminals.
set -u
config=""
if [ -n "${HOME:-}" ] && [ -r "$HOME/.config/n8code/desktop-terminal" ]; then
  config="$HOME/.config/n8code/desktop-terminal"
elif [ -r /etc/n8code/desktop.conf ]; then
  config=/etc/n8code/desktop.conf
fi
requested=""
if [ -n "$config" ]; then
  if [ "$config" = "/etc/n8code/desktop.conf" ]; then
    requested=$(sed -n 's/^N8CODE_DESKTOP_TERMINAL=//p' "$config" 2>/dev/null | head -n 1)
  else
    requested=$(head -n 1 "$config" 2>/dev/null)
  fi
fi
workdir=""
previous=""
for arg in "$@"; do
  if [ "$previous" = "--working-directory" ]; then
    workdir="$arg"
    previous=""
    continue
  fi
  case "$arg" in
    --working-directory=*) workdir="${arg#*=}" ;;
    --working-directory) previous="--working-directory" ;;
    *) ;;
  esac
done
if [ -n "$workdir" ] && [ -d "$workdir" ]; then
  cd "$workdir" 2>/dev/null || true
fi
case "$requested" in
  xterm) exec xterm -fa Monospace -fs 12 -bg "#101418" -fg "#e6edf3" ;;
  urxvt) exec urxvt -bg "#101418" -fg "#e6edf3" ;;
  *) exec xfce4-terminal --disable-server ;;
esac
N8CODE_DESKTOP_TERMINAL
  chmod 0755 /usr/local/bin/n8code-desktop-terminal

  install -d -m 0755 /usr/share/xfce4/helpers
  cat > /usr/share/xfce4/helpers/n8code-terminal.desktop <<'N8CODE_XFCE_HELPER'
[Desktop Entry]
NoDisplay=true
Version=1.0
Type=X-XFCE-Helper
Name=n8code Terminal
Name[en]=n8code Terminal
Icon=utilities-terminal
X-XFCE-Category=TerminalEmulator
X-XFCE-Binaries=n8code-desktop-terminal
X-XFCE-Commands=%B
X-XFCE-CommandsWithParameter=%B --working-directory=%s
N8CODE_XFCE_HELPER
  chmod 0644 /usr/share/xfce4/helpers/n8code-terminal.desktop

  if [ -f /usr/share/applications/xfce4-terminal.desktop ]; then
    # Only the main [Desktop Entry] Exec is replaced. The preferences action
    # below still has to open xfce4-terminal itself.
    sed -i '0,/^Exec=.*/s||Exec=/usr/local/bin/n8code-desktop-terminal %F|' \
      /usr/share/applications/xfce4-terminal.desktop
    if grep -q '^\[Desktop Action preferences\]' /usr/share/applications/xfce4-terminal.desktop && \
      sed -n '/^\[Desktop Action preferences\]/,/^\[/p' /usr/share/applications/xfce4-terminal.desktop | grep -q '^Exec=/usr/local/bin/n8code-desktop-terminal'; then
      # Repair the first revision, which replaced every Exec= line.
      sed -i '/^\[Desktop Action preferences\]/,/^\[/ s|^Exec=.*|Exec=xfce4-terminal --preferences|' \
        /usr/share/applications/xfce4-terminal.desktop
    fi
  fi

  if id -u dev >/dev/null 2>&1; then
    install -d -m 0700 -o dev -g dev /home/dev/.config/xfce4
    helpers=/home/dev/.config/xfce4/helpers.rc
    # helpers.rc is a flat key=value file; the value names a desktop file in
    # /usr/share/xfce4/helpers. No INI section or absolute path.
    if [ -f "$helpers" ] && grep -q '^TerminalEmulator=' "$helpers"; then
      sed -i 's/^TerminalEmulator=.*/TerminalEmulator=n8code-terminal/' "$helpers"
    else
      printf 'TerminalEmulator=n8code-terminal\n' >> "$helpers"
    fi
    chown dev:dev "$helpers"
    chmod 0600 "$helpers"
  fi

  if command -v xterm >/dev/null 2>&1 && command -v urxvt >/dev/null 2>&1 && \
    [ -x /usr/local/bin/n8code-desktop-terminal ]; then
    printf '%s\n' "$DESKTOP_TERMINAL_PROFILE_VERSION" > /etc/n8code/desktop-terminal-profile
    log "installed the desktop terminal profile"
  else
    log "desktop terminal profile incomplete; retrying on the next start"
  fi
fi

# tmux: two quick Escape presses must reach the pane as two keys. The 500 ms
# default folds ESC+ESC into one alt+escape, which OpenCode's two-press
# session interrupt does not match. The Agent launcher also sets this on every
# attach; the global file covers manual tmux sessions and older clients.
if ! grep -qxF 'set-option -g escape-time 10' /etc/tmux.conf 2>/dev/null; then
  printf '%s\n' 'set-option -g escape-time 10' >> /etc/tmux.conf
fi
chmod 0644 /etc/tmux.conf 2>/dev/null || true

# KasmVNC's web login must match the desktop app. Older images baked an
# unknown password because the bootstrap only created the file when missing.
if command -v kasmvncpasswd >/dev/null 2>&1 && id -u dev >/dev/null 2>&1; then
  pw=$(openssl rand -hex 16); printf '%s\n%s\n' "$pw" "$pw" | runuser -u dev -- env HOME=/home/dev kasmvncpasswd -u dev -w || true
fi
# ---------------------------------------------------------------------------
# xfdesktop keeper: the wallpaper/desktop-icons process can exit when KasmVNC
# resizes the X screen; XFCE does not always restart it.
# ---------------------------------------------------------------------------
cat > /usr/local/bin/n8code-xfdesktop <<'N8CODE_EMBED_1'
#!/bin/bash
# Keep the XFCE desktop manager alive.
#
# KasmVNC starts XFCE through xstartup. xfdesktop (the wallpaper/desktop icons
# process) can exit when the X screen is resized or when the session manager
# restarts; XFCE does not always restart it. This keeper starts it again and
# leaves the XFCE-session copy alone when it is already running.
set -u
export HOME=/home/dev
export DISPLAY=:1
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [ -f /home/dev/.Xauthority ]; then
  export XAUTHORITY=/home/dev/.Xauthority
fi

for _ in $(seq 1 30); do
  if xdpyinfo >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

while true; do
  if ! pgrep -u "$(id -u)" -x xfdesktop >/dev/null 2>&1; then
    xfdesktop >/tmp/n8code-xfdesktop.log 2>&1 &
  fi
  sleep 5
done
N8CODE_EMBED_1
chmod 0755 /usr/local/bin/n8code-xfdesktop
# ---------------------------------------------------------------------------
# systemd units: no artificial task cap, keeper enabled on demand
# ---------------------------------------------------------------------------
cat > /etc/systemd/system/n8code-kasmvnc.service <<'N8CODE_EMBED_1'
[Unit]
Description=N8code KasmVNC desktop (XFCE)
After=network.target

[Service]
Type=simple
User=dev
Environment=HOME=/home/dev
Environment=DISPLAY=:1
ExecStart=/usr/local/bin/n8code-kasmvnc
Restart=always
RestartSec=3
# The whole XFCE session runs inside this unit. systemd's 15% default is 153
# tasks on a 1024-pid container, which breaks browsers and extra transports.
TasksMax=infinity

[Install]
WantedBy=multi-user.target
N8CODE_EMBED_1

cat > /etc/systemd/system/n8code-xfdesktop.service <<'N8CODE_EMBED_2'
[Unit]
Description=N8code XFCE desktop keeper (xfdesktop)
After=n8code-kasmvnc.service
Wants=n8code-kasmvnc.service

[Service]
Type=simple
User=dev
Environment=HOME=/home/dev
Environment=DISPLAY=:1
ExecStart=/usr/local/bin/n8code-xfdesktop
Restart=always
RestartSec=3
TasksMax=infinity

[Install]
WantedBy=multi-user.target
N8CODE_EMBED_2

cat > /etc/systemd/system/n8code-opencode.service <<'N8CODE_EMBED_3'
[Unit]
Description=N8code OpenCode API/TUI backend
After=network.target

[Service]
Type=simple
User=dev
Environment=HOME=/home/dev
WorkingDirectory=/home/dev/workspace
# OpenCode installs on first use, so exiting cleanly when it is absent avoids a
# restart loop. The unit starts normally once the Agent tab installs the CLI.
ExecStart=/bin/bash -lc 'command -v opencode >/dev/null 2>&1 || exit 0; exec opencode serve --hostname 127.0.0.1 --port 4096'
Restart=on-failure
RestartSec=5
TasksMax=infinity

[Install]
WantedBy=multi-user.target
N8CODE_EMBED_3

cat > /etc/systemd/system/n8code-history.service <<'N8CODE_EMBED_4'
[Unit]
Description=N8code local file history watcher
After=network.target

[Service]
Type=simple
User=dev
Environment=HOME=/home/dev
ExecStart=/usr/local/bin/n8code-history watch
Restart=always
RestartSec=5
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
TasksMax=64
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
N8CODE_EMBED_4

# The history helper is uploaded by the control plane (or baked into the
# image). Only enable the watcher when the binary is actually present.
# (The enable happens after daemon-reload below.)

# The whole XFCE session runs under n8code-kasmvnc.service. systemd's default
# 15% service cap and 33% user-slice cap were computed from the old 1024-pid
# container limit and break browsers, Next dev servers and agents with
# fork()/posix_spawn EAGAIN. Remove the caps for services, the user manager and
# the dev user slice.
install -d -m 0755 /etc/systemd/system.conf.d /etc/systemd/logind.conf.d /etc/systemd/user.conf.d
cat > /etc/systemd/system.conf.d/99-n8code-tasks.conf <<'N8CODE_SYSTEM_TASKS'
[Manager]
DefaultTasksMax=infinity
N8CODE_SYSTEM_TASKS
cat > /etc/systemd/logind.conf.d/99-n8code-tasks.conf <<'N8CODE_USER_TASKS'
[Login]
UserTasksMax=infinity
N8CODE_USER_TASKS
cat > /etc/systemd/user.conf.d/99-n8code-tasks.conf <<'N8CODE_USER_MANAGER_TASKS'
[Manager]
DefaultTasksMax=infinity
N8CODE_USER_MANAGER_TASKS
systemctl daemon-reexec 2>/dev/null || true
systemctl daemon-reload
if [ -x /usr/local/bin/n8code-history ]; then
  systemctl enable --now n8code-history.service >/dev/null 2>&1 || true
else
  systemctl disable n8code-history.service >/dev/null 2>&1 || true
fi
# A running user manager keeps the old DefaultTasksMax until it is re-executed,
# and the live user slice keeps the old percentage cap until it is re-applied.
# Do that without restarting the desktop, so a workspace that is already open
# stops failing forks immediately.
if command -v loginctl >/dev/null 2>&1; then
  while read -r uid _; do
    [ -n "$uid" ] || continue
    user="$(id -nu "$uid" 2>/dev/null || true)"
    [ -n "$user" ] || continue
    systemctl set-property --runtime "user-${uid}.slice" TasksMax=infinity 2>/dev/null || true
    sudo -u "$user" -H env XDG_RUNTIME_DIR="/run/user/${uid}" systemctl --user daemon-reexec 2>/dev/null || true
    for scope in $(sudo -u "$user" -H env XDG_RUNTIME_DIR="/run/user/${uid}" systemctl --user list-units --type=scope --no-legend 2>/dev/null | awk '{print $1}'); do
      sudo -u "$user" -H env XDG_RUNTIME_DIR="/run/user/${uid}" systemctl --user set-property --runtime "$scope" TasksMax=infinity 2>/dev/null || true
    done
  done <<< "$(loginctl list-users --no-legend 2>/dev/null)"
fi
# ---------------------------------------------------------------------------
# Default XFCE wallpaper: without xfdesktop the X root is a flat colour, which
# is what made the desktop look like it had no background image.
# ---------------------------------------------------------------------------
# Name every parent: install -d only applies ownership to named leaves.
install -d -m 0755 -o dev -g dev /home/dev/.config 2>/dev/null || true
install -d -m 0700 -o dev -g dev /home/dev/.config/xfce4 /home/dev/.config/xfce4/xfconf /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml 2>/dev/null || true
chown dev:dev /home/dev/.config /home/dev/.config/xfce4 /home/dev/.config/xfce4/xfconf /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml 2>/dev/null || true
if [ ! -f /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml ]; then
cat > /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml <<'N8CODE_EMBED_1'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfce4-desktop" version="1.0">
  <property name="backdrop" type="empty">
    <property name="screen0" type="empty">
      <property name="monitorVNC-0" type="empty">
        <property name="workspace0" type="empty">
          <property name="color-style" type="int" value="0"/>
          <property name="image-style" type="int" value="5"/>
          <property name="last-image" type="string" value="/usr/share/backgrounds/xfce/xfce-shapes.svg"/>
        </property>
        <property name="workspace1" type="empty">
          <property name="color-style" type="int" value="0"/>
          <property name="image-style" type="int" value="5"/>
          <property name="last-image" type="string" value="/usr/share/backgrounds/xfce/xfce-shapes.svg"/>
        </property>
        <property name="workspace2" type="empty">
          <property name="color-style" type="int" value="0"/>
          <property name="image-style" type="int" value="5"/>
          <property name="last-image" type="string" value="/usr/share/backgrounds/xfce/xfce-shapes.svg"/>
        </property>
        <property name="workspace3" type="empty">
          <property name="color-style" type="int" value="0"/>
          <property name="image-style" type="int" value="5"/>
          <property name="last-image" type="string" value="/usr/share/backgrounds/xfce/xfce-shapes.svg"/>
        </property>
      </property>
    </property>
  </property>
</channel>
N8CODE_EMBED_1
  chown dev:dev /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml 2>/dev/null || true
fi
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
# ---------------------------------------------------------------------------
# Restart the desktop only if it is already running, so the new KasmVNC
# HTTP/password/geometry settings take effect. The start hook applies this
# before the desktop starts, so a normal workspace start does not restart it.
# ---------------------------------------------------------------------------
if systemctl is-active --quiet n8code-kasmvnc 2>/dev/null; then
  systemctl restart n8code-kasmvnc 2>/dev/null || true
  for _ in $(seq 1 30); do
    if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE '[:.]6080$'; then
      break
    fi
    sleep 1
  done
  systemctl restart n8code-xfdesktop 2>/dev/null || true
fi
# ---------------------------------------------------------------------------
# Developer toolchains: mise + uv
# ---------------------------------------------------------------------------
# Project environments are declarative; the image only carries the
# bootstrapper. mise resolves node/python/java/go/rust/dotnet per project and
# uv manages Python dependencies. Both live under /home/dev so the workspace
# disk keeps the download cache across stop and start.
if id -u dev >/dev/null 2>&1; then
  ensure_mise || log "mise install failed; project setup retries it on demand"
  ensure_uv || log "uv install failed; project setup retries it on demand"
  cat > /etc/profile.d/n8code-devtools.sh <<'N8CODE_DEVTOOLS'
# mise shims resolve per-project runtime versions; uv lives next to mise.
if [ "$(id -un 2>/dev/null)" = "dev" ]; then
  case ":$PATH:" in
    *":/home/dev/.local/share/mise/shims:"*) ;;
    *) PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH" ;;
  esac
  export PATH
  if [ -x /home/dev/.local/bin/mise ]; then
    eval "$(/home/dev/.local/bin/mise activate bash)"
  fi
fi
N8CODE_DEVTOOLS
  chmod 0644 /etc/profile.d/n8code-devtools.sh
  if [ -f /home/dev/.bashrc ] && ! grep -q 'n8code devtools path' /home/dev/.bashrc 2>/dev/null; then
    cat >>/home/dev/.bashrc <<'N8CODE_PATH'

# n8code devtools path
case ":$PATH:" in
  *":/home/dev/.local/share/mise/shims:"*) ;;
  *) export PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH" ;;
esac
if [ -x /home/dev/.local/bin/mise ]; then
  eval "$(/home/dev/.local/bin/mise activate bash)"
fi
N8CODE_PATH
    chown dev:dev /home/dev/.bashrc
  fi
fi
# Apply the server-level shared toolchain manifest when core is mounted.
if [ -f /opt/n8code/core/current/scripts/workspace-bundles.sh ]; then
  bash /opt/n8code/core/current/scripts/workspace-bundles.sh --server-toolchains >/dev/null 2>&1 || true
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
