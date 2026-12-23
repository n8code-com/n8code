#!/usr/bin/env bash
# Docker runtime for workspace hosts.
#
# Run as root on a workspace host. It installs the single host dockerd that
# runs every workspace container, pinned to docker-ce 27.x because checkpoint
# restore is broken on Docker 29 ("bind-mount /proc/0/ns/net"), with CRIU for
# memory checkpoints and Docker experimental checkpoint support enabled.
#
# The docker socket stays with the control plane's key-only user (docker
# group); workspaces and members never receive it.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "docker-host-setup: run as root" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/n8code-ui.sh" ]; then
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/n8code-ui.sh"
fi

# shellcheck disable=SC1091
. /etc/os-release
case "${ID:-}" in
  ubuntu|debian) ;;
  *)
    echo "docker-host-setup: unsupported distribution '${ID:-unknown}'" >&2
    exit 1
    ;;
esac

HOST_USER="${N8CODE_SSH_USER:-n8code}"

# Standalone runs (outside install-host) can warm the cached Ubuntu apt mirror
# so later Docker builds use the fastest one. install-host already probed it.
MIRROR_HELPER="$SCRIPT_DIR/n8code-mirrors.sh"
if [ -f "$MIRROR_HELPER" ] && [ ! -f /etc/n8code/mirror.env ] && command -v curl >/dev/null 2>&1; then
  bash "$MIRROR_HELPER" configure apt >/dev/null 2>&1 || true
fi

# The Docker workspace runtime shares the host swapfile; create it even when
# Docker 27.x is already configured and the early-ready path below exits.
SWAP_HELPER="$SCRIPT_DIR/swap-setup.sh"
if [ -f "$SWAP_HELPER" ]; then
  bash "$SWAP_HELPER" || echo "docker-host-setup: swap setup failed; continuing without new swap" >&2
fi

# CRIU checkpoint settings for whole-workspace hibernate: allow established
# TCP sockets, and disable io_uring host-wide where the kernel supports it
# (libuv 1.50+ uses io_uring unconditionally for epoll batching when enabled,
# which CRIU cannot dump). Applied before the readiness fast path so an update
# never has to restart dockerd just to refresh these files.
mkdir -p /etc/criu /etc/sysctl.d
if ! grep -qx 'unprivileged' /etc/criu/runc.conf 2>/dev/null \
  || ! grep -qx 'tcp-established' /etc/criu/runc.conf 2>/dev/null \
  || ! grep -qx 'file-locks' /etc/criu/runc.conf 2>/dev/null; then
  printf 'unprivileged\ntcp-established\nfile-locks\n' > /etc/criu/runc.conf
fi
printf 'kernel.io_uring_disabled = 2\n' > /etc/sysctl.d/99-n8code-criu.conf
if [ -e /proc/sys/kernel/io_uring_disabled ]; then
  [ "$(cat /proc/sys/kernel/io_uring_disabled 2>/dev/null)" = "2" ] \
    || sysctl -q kernel.io_uring_disabled=2 >/dev/null 2>&1 || true
fi

# `n8code update` re-runs install-host.sh, which calls this script. Never
# restart dockerd (that stops user workspace containers because they use
# --restart=no) when the host is already on the supported Docker 27.x + CRIU
# configuration. Only install/configure/restart when something actually needs
# to change.
docker_runtime_ready() {
  command -v docker >/dev/null 2>&1 || return 1
  docker info >/dev/null 2>&1 || return 1
  grep -q 'version 27\.' <<<"$(docker --version 2>/dev/null)" || return 1
  command -v criu >/dev/null 2>&1 || return 1
  systemctl is-active --quiet docker || return 1
  [ -f /etc/docker/daemon.json ] || return 1
  grep -Eq '"experimental"[[:space:]]*:[[:space:]]*true' /etc/docker/daemon.json || return 1
  grep -qx 'unprivileged' /etc/criu/runc.conf 2>/dev/null || return 1
  grep -qx 'tcp-established' /etc/criu/runc.conf 2>/dev/null || return 1
  grep -qx 'file-locks' /etc/criu/runc.conf 2>/dev/null || return 1
  if [ -e /proc/sys/kernel/io_uring_disabled ]; then
    [ "$(cat /proc/sys/kernel/io_uring_disabled 2>/dev/null)" = "2" ] || return 1
  fi
  if id "$HOST_USER" >/dev/null 2>&1; then
    grep -qx docker < <(id -nG "$HOST_USER" 2>/dev/null | tr ' ' '\n') || return 1
  fi
  return 0
}

if docker_runtime_ready; then
  echo "docker-host-setup: Docker 27.x + CRIU already configured; leaving dockerd and workspace containers running"
  docker --version
  criu --version | head -1
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
if declare -F n8code_apt_update >/dev/null 2>&1 && [ -n "${N8CODE_UI_EVENTS:-}" ]; then
  n8code_apt_update "Refreshing package lists" || true
  n8code_apt_install "Installing packages" ca-certificates curl gnupg || exit 1
else
  apt-get update -qq
  apt-get install -y ca-certificates curl gnupg >/dev/null
fi

install -m 0755 -d /etc/apt/keyrings
curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

# Docker may not publish a repository for a brand-new distribution release
# (Ubuntu 26.04 has none yet). Try the native release first, then the newest
# LTS repository: the packages are forward compatible.
# Pin the newest 27.x: 29.x cannot restore checkpoints.
version=""
pin_docker_repo() {
  local repo_dist="$1" repo_codename="$2" repo_version="$3"
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${repo_dist} ${repo_codename} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq 2>/dev/null || return 1
  version="$(apt-cache madison docker-ce \
    | grep -oE "5:27\.[0-9]+\.[0-9]+-[0-9]+~${repo_dist}\.${repo_version}~${repo_codename}" \
    | head -1 || true)"
  [ -n "$version" ]
}
if ! pin_docker_repo "$ID" "$VERSION_CODENAME" "$VERSION_ID"; then
  case "$ID" in
    ubuntu) pin_docker_repo ubuntu noble 24.04 || true ;;
    debian) pin_docker_repo debian bookworm 12 || true ;;
  esac
fi
if [ -z "$version" ]; then
  echo "docker-host-setup: no docker-ce 27.x available for ${ID} ${VERSION_ID}" >&2
  exit 1
fi
if declare -F n8code_apt_install >/dev/null 2>&1 && [ -n "${N8CODE_UI_EVENTS:-}" ]; then
  n8code_apt_install "Installing packages" "docker-ce=${version}" "docker-ce-cli=${version}" containerd.io || exit 1
else
  apt-get install -y "docker-ce=${version}" "docker-ce-cli=${version}" containerd.io >/dev/null
fi

if ! command -v criu >/dev/null 2>&1; then
  if declare -F n8code_apt_install >/dev/null 2>&1 && [ -n "${N8CODE_UI_EVENTS:-}" ]; then
    n8code_apt_install "Installing packages" criu || {
      n8code_apt_install "Installing packages" software-properties-common || true
      add-apt-repository -y ppa:criu/ppa >/dev/null 2>&1 || true
      apt-get update -qq || true
      n8code_apt_install "Installing packages" criu || exit 1
    }
  else
    if ! apt-get install -y criu >/dev/null 2>&1; then
      apt-get install -y software-properties-common >/dev/null 2>&1 || true
      add-apt-repository -y ppa:criu/ppa >/dev/null 2>&1 || true
      apt-get update -qq
      apt-get install -y criu
    fi
  fi
fi

if declare -F n8code_ui_detail >/dev/null 2>&1; then
  n8code_ui_detail "Configuring the Docker daemon"
fi
mkdir -p /etc/docker /etc/criu /etc/sysctl.d
printf '%s\n' '{"experimental": true}' > /etc/docker/daemon.json
printf '%s\n' unprivileged tcp-established file-locks > /etc/criu/runc.conf
printf 'kernel.io_uring_disabled = 2\n' > /etc/sysctl.d/99-n8code-criu.conf
if [ -e /proc/sys/kernel/io_uring_disabled ]; then
  sysctl -q kernel.io_uring_disabled=2 >/dev/null 2>&1 || true
fi
systemctl enable docker
systemctl restart docker
for _ in $(seq 1 30); do
  docker info >/dev/null 2>&1 && break
  sleep 2
done
docker info >/dev/null

# The control-plane SSH user manages dockerd; nobody else gets the socket.
if id -u "$HOST_USER" >/dev/null 2>&1; then
  usermod -aG docker "$HOST_USER"
fi

docker --version
criu --version | head -1
