#!/usr/bin/env bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
# Ubuntu 24.04's needrestart restarts sshd after package upgrades, which can
# kill the image build session in the middle of provisioning.
export NEEDRESTART_MODE=l
export NEEDRESTART_SUSPEND=1

mkdir -p /etc/apt/apt.conf.d
printf 'Acquire::Retries "10";\nAcquire::http::Timeout "30";\n' > /etc/apt/apt.conf.d/99n8code-retries
apt-get update

APT_OPTS=(-o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

# ---------- base ----------
apt-get "${APT_OPTS[@]}" upgrade -y
apt-get "${APT_OPTS[@]}" install -y \
  git curl wget unzip zip jq ca-certificates gnupg lsb-release \
  build-essential python3 python3-venv python3-pip pipx \
  ripgrep fd-find htop tmux zsh \
  software-properties-common apt-transport-https \
  xfce4 xfce4-terminal thunar dbus-x11 x11-xserver-utils x11-utils \
  fonts-dejavu fonts-liberation \
  openssh-server sudo ufw fail2ban

# light-locker locks the session when the KasmVNC client disconnects and makes
# the desktop look like it has no wallpaper. It is not useful in a workspace.
apt-get purge -y light-locker || true
rm -f /etc/xdg/autostart/light-locker.desktop

# The whole XFCE session runs under n8code-kasmvnc.service. systemd's default
# 15% service cap and 33% user-slice cap break browsers, Next dev servers and
# agents once they overlap. Remove the caps for system services, the user
# manager and the dev user slice.
install -d -m 0755 /etc/systemd/system.conf.d /etc/systemd/logind.conf.d /etc/systemd/user.conf.d
cat > /etc/systemd/system.conf.d/99-n8code-tasks.conf <<'EOF'
[Manager]
DefaultTasksMax=infinity
EOF
cat > /etc/systemd/logind.conf.d/99-n8code-tasks.conf <<'EOF'
[Login]
UserTasksMax=infinity
EOF
cat > /etc/systemd/user.conf.d/99-n8code-tasks.conf <<'EOF'
[Manager]
DefaultTasksMax=infinity
EOF

# ---------- node 22 + pnpm ----------
curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
apt-get install -y nodejs
# Agent CLIs (OpenCode, Claude Code, Codex, Gemini, aider) are intentionally
# not baked in. The control plane installs the current release on first use.
npm install -g pnpm
corepack enable || true

# ---------- docker ----------
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
cat > /etc/apt/sources.list.d/docker.list <<'EOF'
deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable
EOF
apt-get update
DOCKER_VERSION="5:27.5.1-1~ubuntu.24.04~noble"
CONTAINERD_VERSION="1.7.27-1"
apt-get install -y \
  "docker-ce=$DOCKER_VERSION" \
  "docker-ce-cli=$DOCKER_VERSION" \
  "docker-ce-rootless-extras=$DOCKER_VERSION" \
  "containerd.io=$CONTAINERD_VERSION" \
  docker-buildx-plugin docker-compose-plugin
apt-mark hold docker-ce docker-ce-cli docker-ce-rootless-extras containerd.io || true
# Docker 28+ cannot restore bridge-network checkpoints (moby/moby#50750).
# Ubuntu Noble does not ship criu; use the CRIU team PPA.
if ! apt-get install -y criu >/dev/null 2>&1; then
  apt-get install -y software-properties-common
  add-apt-repository -y ppa:criu/ppa
  apt-get update
  apt-get install -y criu
fi
install -d -m 0755 /etc/docker /etc/criu /etc/n8code
cat > /etc/docker/daemon.json <<'EOF'
{
  "experimental": true
}
EOF
touch /etc/criu/runc.conf
grep -qx unprivileged /etc/criu/runc.conf || echo unprivileged >>/etc/criu/runc.conf
# Docker is available for portable workloads, but no container is defined or
# started by the image. The daemon may run; containers are user-initiated.
systemctl enable docker

# ---------- KasmVNC ----------
# The old packagecloud repo/key is gone. Install the current Ubuntu Noble .deb
# from GitHub releases. KasmVNC is the only desktop transport, so a failed
# install fails the image build instead of falling back to another method.
KASMVNC_URL="https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb"
curl -fL --retry 3 -o /tmp/kasmvncserver.deb "$KASMVNC_URL"
apt-get install -y /tmp/kasmvncserver.deb

# ---------- user ----------
if ! id -u dev >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo,docker dev
fi
usermod -aG sudo,docker dev
echo 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-n8code
chmod 0440 /etc/sudoers.d/90-n8code
mkdir -p /home/dev/workspace /home/dev/.vnc /home/dev/.config
chown -R dev:dev /home/dev

# ---------- project toolchains ----------
# scripts/workspace-inplace.sh installs these into the stable image too. Keep
# both paths in sync: mise resolves per-project runtime versions and uv manages
# Python dependencies. They live in the dev user's home so the cache stays on
# the workspace disk.
runuser -u dev -- env HOME=/home/dev bash -lc 'curl -fsSL https://mise.run | sh' \
  || echo "warning: mise install failed; project setup retries it on demand"
runuser -u dev -- env HOME=/home/dev bash -lc 'curl -LsSf https://astral.sh/uv/install.sh | sh' \
  || echo "warning: uv install failed; project setup retries it on demand"
cat > /etc/profile.d/n8code-devtools.sh <<'EOF'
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
EOF
chmod 0644 /etc/profile.d/n8code-devtools.sh

# KasmVNC's web login must match the desktop app. Older images baked an
# unknown password here because the bootstrap only created the file when it
# was missing; reset it unconditionally.
if command -v kasmvncpasswd >/dev/null 2>&1; then
  printf 'n8codevnc\nn8codevnc\n' | runuser -u dev -- env HOME=/home/dev kasmvncpasswd -u dev -w || true
fi

# ---------- sshd: many workbench channels per connection ----------
# The VPS host sshd is separate. This only affects the workspace container.
install -d -m 0755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/99-n8code-sessions.conf <<'EOF'
MaxSessions 100
ClientAliveInterval 30
ClientAliveCountMax 8
TCPKeepAlive yes
EOF
chmod 0644 /etc/ssh/sshd_config.d/99-n8code-sessions.conf
systemctl enable ssh

# ---------- desktop config ----------
# No display-manager autologin. The instance boot does not start a desktop;
# the control plane starts n8code-session when the workbench's components
# include Desktop. Manual starts still use the same launcher.
mkdir -p /etc/kasmvnc /etc/n8code
cat > /etc/n8code/desktop.conf <<'EOF'
N8CODE_DESKTOP_GEOMETRY=1920x1080
EOF
chmod 0644 /etc/n8code/desktop.conf
install -m 0644 /tmp/n8code-kasmvnc.yaml /etc/kasmvnc/kasmvnc.yaml
install -m 0755 /tmp/n8code-xstartup /home/dev/.vnc/xstartup
chown dev:dev /home/dev/.vnc/xstartup

# Default XFCE backdrop. The monitor name is VNC-0 for KasmVNC's X server.
install -d -m 0700 -o dev -g dev /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml
if [ ! -f /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml ]; then
  install -m 0644 -o dev -g dev /tmp/xfce4-desktop.xml \
    /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml
fi

install -m 0755 /tmp/n8code-kasmvnc.sh /usr/local/bin/n8code-kasmvnc
install -m 0755 /tmp/n8code-session.sh /usr/local/bin/n8code-session
install -m 0755 /tmp/n8code-xfdesktop.sh /usr/local/bin/n8code-xfdesktop

# ---------- agent ----------
mkdir -p /opt/n8code
install -m 0755 /tmp/n8code-agent.mjs /opt/n8code/agent.mjs
install -m 0755 /tmp/n8code-history /usr/local/bin/n8code-history
install -m 0644 /tmp/n8code-agent.service /etc/systemd/system/n8code-agent.service
install -m 0644 /tmp/n8code-history.service /etc/systemd/system/n8code-history.service
install -m 0644 /tmp/n8code-kasmvnc.service /etc/systemd/system/n8code-kasmvnc.service
install -m 0644 /tmp/n8code-xfdesktop.service /etc/systemd/system/n8code-xfdesktop.service
install -m 0644 /tmp/n8code-opencode.service /etc/systemd/system/n8code-opencode.service
systemctl daemon-reload
# The agent and local-history watcher must run so the control plane can track
# the instance and recover file changes even without Git. KasmVNC and OpenCode
# stay installed but disabled: nothing logs in or starts a container until the
# user explicitly opens the desktop.
systemctl enable n8code-agent n8code-history
systemctl disable n8code-kasmvnc n8code-xfdesktop n8code-opencode || true

# ---------- firewall ----------
ufw default deny incoming || true
ufw default allow outgoing || true
ufw allow 22/tcp || true
ufw --force enable || true

# ---------- misc ----------
timedatectl set-timezone Asia/Singapore || true
locale-gen en_US.UTF-8 || true
update-locale LANG=en_US.UTF-8 || true

echo "N8code workspace image provisioning complete"
touch /tmp/n8code-provision.ok
