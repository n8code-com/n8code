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
