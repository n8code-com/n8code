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

. /etc/os-release
case "${ID:-}" in
  ubuntu|debian) ;;
  *)
    echo "docker-host-setup: unsupported distribution '${ID:-unknown}'" >&2
    exit 1
    ;;
esac

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y ca-certificates curl gnupg >/dev/null

install -m 0755 -d /etc/apt/keyrings
curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update -qq

# Pin the newest 27.x: 29.x cannot restore checkpoints.
version="$(apt-cache madison docker-ce \
  | grep -oE "5:27\.[0-9]+\.[0-9]+-[0-9]+~${ID}\.${VERSION_ID}~${VERSION_CODENAME}" \
  | head -1 || true)"
if [ -z "$version" ]; then
  echo "docker-host-setup: no docker-ce 27.x available for ${ID} ${VERSION_ID}" >&2
  exit 1
fi
apt-get install -y "docker-ce=${version}" "docker-ce-cli=${version}" containerd.io >/dev/null

if ! apt-get install -y criu >/dev/null 2>&1; then
  apt-get install -y software-properties-common >/dev/null 2>&1 || true
  add-apt-repository -y ppa:criu/ppa >/dev/null 2>&1 || true
  apt-get update -qq
  apt-get install -y criu
fi

mkdir -p /etc/docker /etc/criu
printf '%s\n' '{"experimental": true}' > /etc/docker/daemon.json
echo unprivileged > /etc/criu/runc.conf
systemctl enable docker
systemctl restart docker
for _ in $(seq 1 30); do
  docker info >/dev/null 2>&1 && break
  sleep 2
done
docker info >/dev/null

# The control-plane SSH user manages dockerd; nobody else gets the socket.
if id n8code >/dev/null 2>&1; then
  usermod -aG docker n8code
fi

docker --version
criu --version | head -1
