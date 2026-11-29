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
  xfce4 xfce4-terminal thunar dbus-x11 x11-xserver-utils \
  xrdp tigervnc-standalone-server novnc websockify x11vnc \
  fonts-dejavu fonts-liberation \
  openssh-server sudo ufw fail2ban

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
# from GitHub releases. Keep it best-effort so xrdp/noVNC can still ship.
KASMVNC_URL="https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb"
if curl -fL --retry 3 -o /tmp/kasmvncserver.deb "$KASMVNC_URL"; then
  if ! apt-get install -y /tmp/kasmvncserver.deb; then
    echo "WARNING: KasmVNC install failed; xrdp and noVNC remain available" >&2
  fi
else
  echo "WARNING: KasmVNC download failed; xrdp and noVNC remain available" >&2
fi

# ---------- Selkies (best effort; the lab can still use KasmVNC/xrdp) ----------
pipx install selkies || pipx install selkies-gstreamer || true

# ---------- user ----------
if ! id -u dev >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo,docker dev
fi
usermod -aG sudo,docker dev
echo 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-n8code
chmod 0440 /etc/sudoers.d/90-n8code
mkdir -p /home/dev/workspace /home/dev/.vnc /home/dev/.config
chown -R dev:dev /home/dev

# ---------- sshd: many workbench channels per connection ----------
# The VPS host sshd is separate. This only affects the workspace container.
install -d -m 0755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/99-n8code-sessions.conf <<'EOF'
MaxSessions 100
EOF
chmod 0644 /etc/ssh/sshd_config.d/99-n8code-sessions.conf
systemctl enable ssh

# ---------- desktop config ----------
# No display-manager autologin. A desktop session is only created when the
# user explicitly starts it (n8code-session), not when the instance boots.
install -m 0755 /tmp/n8code-xrdp-startwm.sh /etc/xrdp/startwm.sh
adduser xrdp ssl-cert || true
sed -i 's/^port=.*/port=3389/' /etc/xrdp/xrdp.ini || true
systemctl disable xrdp || true

mkdir -p /etc/kasmvnc
install -m 0644 /tmp/n8code-kasmvnc.yaml /etc/kasmvnc/kasmvnc.yaml
install -m 0755 /tmp/n8code-xstartup /home/dev/.vnc/xstartup
chown dev:dev /home/dev/.vnc/xstartup

install -m 0755 /tmp/n8code-kasmvnc.sh /usr/local/bin/n8code-kasmvnc
install -m 0755 /tmp/n8code-selkies.sh /usr/local/bin/n8code-selkies
install -m 0755 /tmp/n8code-novnc.sh /usr/local/bin/n8code-novnc
install -m 0755 /tmp/n8code-session.sh /usr/local/bin/n8code-session

# ---------- agent ----------
mkdir -p /opt/n8code
install -m 0755 /tmp/n8code-agent.mjs /opt/n8code/agent.mjs
install -m 0644 /tmp/n8code-agent.service /etc/systemd/system/n8code-agent.service
install -m 0644 /tmp/n8code-kasmvnc.service /etc/systemd/system/n8code-kasmvnc.service
install -m 0644 /tmp/n8code-selkies.service /etc/systemd/system/n8code-selkies.service
install -m 0644 /tmp/n8code-novnc.service /etc/systemd/system/n8code-novnc.service
install -m 0644 /tmp/n8code-opencode.service /etc/systemd/system/n8code-opencode.service
systemctl daemon-reload
# The agent must run so the control plane can track the instance. Desktop
# transports and OpenCode stay installed but disabled: nothing logs in or
# starts a container until the user explicitly opens the desktop.
systemctl enable n8code-agent
systemctl disable n8code-kasmvnc n8code-selkies n8code-novnc n8code-opencode || true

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
