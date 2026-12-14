# ---------------------------------------------------------------------------
# systemd units: no artificial task cap, keeper enabled on demand
# ---------------------------------------------------------------------------
cat > /etc/systemd/system/n8code-kasmvnc.service <<'N8CODE_KASMVNC_UNIT'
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
TasksMax=infinity

[Install]
WantedBy=multi-user.target
N8CODE_KASMVNC_UNIT

cat > /etc/systemd/system/n8code-xfdesktop.service <<'N8CODE_XFDESKTOP_UNIT'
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
N8CODE_XFDESKTOP_UNIT

cat > /etc/systemd/system/n8code-opencode.service <<'N8CODE_OPENCODE_UNIT'
[Unit]
Description=N8code OpenCode API/TUI backend
After=network.target

[Service]
Type=simple
User=dev
Environment=HOME=/home/dev
WorkingDirectory=/home/dev/workspace
ExecStart=/bin/bash -lc 'command -v opencode >/dev/null 2>&1 || exit 0; exec opencode serve --hostname 127.0.0.1 --port 4096'
Restart=on-failure
RestartSec=5
TasksMax=infinity

[Install]
WantedBy=multi-user.target
N8CODE_OPENCODE_UNIT

cat > /etc/systemd/system/n8code-history.service <<'N8CODE_HISTORY_UNIT'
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
N8CODE_HISTORY_UNIT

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
