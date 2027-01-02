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
if ! declare -F n8code_apt_get >/dev/null 2>&1; then
  N8CODE_APT_LOCK_TIMEOUT="${N8CODE_APT_LOCK_TIMEOUT:-1800}"
  n8code_apt_get() {
    DEBIAN_FRONTEND=noninteractive apt-get \
      -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT}" "$@"
  }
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

docker_has_containers() {
  command -v docker >/dev/null 2>&1 || return 1
  docker info >/dev/null 2>&1 || return 1
  local any
  any="$(docker ps -aq 2>/dev/null | head -1 || true)"
  [ -n "$any" ]
}

merge_daemon_json_experimental() {
  local file=/etc/docker/daemon.json
  mkdir -p /etc/docker
  if [ ! -s "$file" ]; then
    printf '{"experimental": true}\n' > "$file"
    return 0
  fi
  if grep -Eq '"experimental"[[:space:]]*:[[:space:]]*true' "$file"; then
    return 0
  fi
  if command -v jq >/dev/null 2>&1; then
    local tmp
    tmp="$(mktemp /etc/docker/daemon.json.XXXXXX)"
    if jq '.experimental = true' "$file" >"$tmp"; then
      chmod 0644 "$tmp"
      mv -f "$tmp" "$file"
      return 0
    fi
    rm -f "$tmp"
  elif command -v python3 >/dev/null 2>&1; then
    local tmp
    tmp="$(mktemp /etc/docker/daemon.json.XXXXXX)"
    if python3 - "$file" "$tmp" <<'PYEOF'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
if not isinstance(data, dict):
    raise SystemExit(1)
data["experimental"] = True
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
PYEOF
    then
      chmod 0644 "$tmp"
      mv -f "$tmp" "$file"
      return 0
    fi
    rm -f "$tmp"
  fi
  echo "docker-host-setup: cannot merge ${file} without jq/python3; leaving it unchanged" >&2
  return 1
}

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

# Container sandbox support: Chromium/Electron (and other sandboxed apps)
# need unprivileged user namespaces inside workspace/desktop containers.
# Ubuntu 24.04 denies those under docker-default, so install a dedicated
# AppArmor profile (grants userns) and a Docker seccomp profile with the
# namespace syscalls allowed for unprivileged processes. Containers only get
# these when the files/profile exist, so the API keeps working before update.
ensure_container_sandbox_profiles() {
  local apparmor_src="$SCRIPT_DIR/../infra/apparmor/n8code-userns"
  local seccomp_src="$SCRIPT_DIR/../infra/seccomp/n8code-userns.json"
  mkdir -p /etc/n8code
  if [ -f "$seccomp_src" ]; then
    install -m 0644 "$seccomp_src" /etc/n8code/seccomp-userns.json
  else
    echo "docker-host-setup: warning: missing $seccomp_src; workspace sandbox may stay restricted" >&2
  fi
  if [ ! -d /sys/kernel/security/apparmor ] || ! command -v apparmor_parser >/dev/null 2>&1; then
    rm -f /etc/n8code/apparmor-userns
    return 0
  fi
  install -d -m 0755 /etc/apparmor.d
  if [ -f "$apparmor_src" ]; then
    install -m 0644 "$apparmor_src" /etc/apparmor.d/n8code-userns
  else
    rm -f /etc/n8code/apparmor-userns
    echo "docker-host-setup: warning: missing $apparmor_src; workspace sandbox may stay restricted" >&2
    return 0
  fi
  if apparmor_parser -r -W /etc/apparmor.d/n8code-userns >/dev/null 2>&1; then
    printf 'loaded\n' > /etc/n8code/apparmor-userns
    chmod 0644 /etc/n8code/apparmor-userns
  else
    rm -f /etc/n8code/apparmor-userns
    echo "docker-host-setup: warning: could not load n8code-userns AppArmor profile; workspace sandbox may stay restricted" >&2
  fi
  return 0
}
ensure_container_sandbox_profiles

# FUSE device for unprivileged Docker workspaces: cross-server shared folders
# mount sshfs inside the container through a short-lived control-plane exec.
# The container receives only /dev/fuse; normal processes stay unprivileged.
# Applied before the readiness fast path so existing hosts pick it up on
# update without restarting dockerd.
modprobe fuse >/dev/null 2>&1 || true
if [ ! -e /dev/fuse ] && [ -e /sys/class/misc/fuse/dev ]; then
  mkdir -p /dev
  mknod -m 666 /dev/fuse c 10 229 2>/dev/null || true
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

docker_experimental_active() {
  [ "$(docker info --format '{{.ExperimentalBuild}}' 2>/dev/null || true)" = "true" ]
}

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
  docker_experimental_active || return 1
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

# A running dockerd that already has containers (especially n8code-ws-*) must
# never be restarted or downgraded by an update: containers use --restart=no,
# so restarting dockerd leaves every workspace stopped. Repair non-disruptive
# configuration (CRIU files, daemon.json merge, docker group, CRIU package) and
# warn instead of touching dockerd.
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && systemctl is-active --quiet docker; then
  daemon_changed=0
  runtime_experimental=0
  if docker_experimental_active; then runtime_experimental=1; fi
  if ! grep -Eq '"experimental"[[:space:]]*:[[:space:]]*true' /etc/docker/daemon.json 2>/dev/null; then
    if merge_daemon_json_experimental; then daemon_changed=1; fi
  fi
  if ! command -v criu >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    if ! n8code_apt_get install -y criu >/dev/null 2>&1; then
      n8code_apt_get install -y software-properties-common >/dev/null 2>&1 || true
      add-apt-repository -y ppa:criu/ppa >/dev/null 2>&1 || true
      n8code_apt_get update -qq || true
      n8code_apt_get install -y criu >/dev/null 2>&1 || true
    fi
  fi
  if id -u "$HOST_USER" >/dev/null 2>&1; then
    usermod -aG docker "$HOST_USER" 2>/dev/null || true
  fi
  if ! grep -q 'version 27\.' <<<"$(docker --version 2>/dev/null)"; then
    if docker_has_containers; then
      echo "docker-host-setup: Docker $(docker --version 2>/dev/null) differs from the supported 27.x, but containers exist; skipping disruptive Docker change during update" >&2
      exit 0
    fi
  else
    if [ "$daemon_changed" = "1" ] || [ "$runtime_experimental" != "1" ]; then
      if docker_has_containers; then
        if [ "$daemon_changed" = "1" ]; then
          echo "docker-host-setup: daemon.json updated (experimental=true) but dockerd was not restarted because containers exist; restart dockerd during a maintenance window" >&2
        else
          echo "docker-host-setup: the running dockerd does not have experimental checkpoint support enabled; restart dockerd during a maintenance window" >&2
        fi
      else
        systemctl restart docker
        for _ in $(seq 1 30); do docker info >/dev/null 2>&1 && break; sleep 2; done
      fi
    fi
    echo "docker-host-setup: leaving running dockerd and workspace containers untouched"
    docker --version
    criu --version 2>/dev/null | head -1 || true
    exit 0
  fi
fi

export DEBIAN_FRONTEND=noninteractive
if declare -F n8code_apt_update >/dev/null 2>&1 && [ -n "${N8CODE_UI_EVENTS:-}" ]; then
  n8code_apt_update "Refreshing package lists" || true
  n8code_apt_install "Installing packages" ca-certificates curl gnupg || exit 1
else
  n8code_apt_get update -qq
  n8code_apt_get install -y ca-certificates curl gnupg >/dev/null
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
  n8code_apt_get update -qq 2>/dev/null || return 1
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
# Pin the same Docker 27.5.1 + containerd 1.7.27 combination used by the
# workspace runtime. Fresh Ubuntu images can already ship Docker 29 (or
# containerd 2.x), so allow apt to downgrade the installed packages.
containerd_version=""
containerd_version="$(apt-cache madison containerd.io \
  | awk -F'|' '{gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2}' \
  | grep -E '^1\.7\.27([-~]|$)' | head -1 || true)"
if [ -z "$containerd_version" ]; then
  containerd_version="$(apt-cache madison containerd.io \
    | awk -F'|' '{gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2}' \
    | grep -E '^1\.7\.' | head -1 || true)"
fi
docker_pkgs=("docker-ce=${version}" "docker-ce-cli=${version}")
if [ -n "$containerd_version" ]; then
  docker_pkgs+=("containerd.io=${containerd_version}")
else
  docker_pkgs+=(containerd.io)
fi
# Keep an existing rootless-extras package on the same version as dockerd.
if dpkg -s docker-ce-rootless-extras >/dev/null 2>&1; then
  docker_pkgs+=("docker-ce-rootless-extras=${version}")
fi
if declare -F n8code_apt_install >/dev/null 2>&1 && [ -n "${N8CODE_UI_EVENTS:-}" ]; then
  n8code_apt_install "Installing packages" --allow-downgrades --allow-change-held-packages "${docker_pkgs[@]}" || exit 1
else
  n8code_apt_get install -y --allow-downgrades --allow-change-held-packages "${docker_pkgs[@]}" >/dev/null
fi

if ! command -v criu >/dev/null 2>&1; then
  if declare -F n8code_apt_install >/dev/null 2>&1 && [ -n "${N8CODE_UI_EVENTS:-}" ]; then
    n8code_apt_install "Installing packages" criu || {
      n8code_apt_install "Installing packages" software-properties-common || true
      add-apt-repository -y ppa:criu/ppa >/dev/null 2>&1 || true
      n8code_apt_get update -qq || true
      n8code_apt_install "Installing packages" criu || exit 1
    }
  else
    if ! n8code_apt_get install -y criu >/dev/null 2>&1; then
      n8code_apt_get install -y software-properties-common >/dev/null 2>&1 || true
      add-apt-repository -y ppa:criu/ppa >/dev/null 2>&1 || true
      n8code_apt_get update -qq
      n8code_apt_get install -y criu
    fi
  fi
fi

if declare -F n8code_ui_detail >/dev/null 2>&1; then
  n8code_ui_detail "Configuring the Docker daemon"
fi
mkdir -p /etc/docker /etc/criu /etc/sysctl.d
merge_daemon_json_experimental || printf '%s\n' '{"experimental": true}' > /etc/docker/daemon.json
printf '%s\n' unprivileged tcp-established file-locks > /etc/criu/runc.conf
printf 'kernel.io_uring_disabled = 2\n' > /etc/sysctl.d/99-n8code-criu.conf
if [ -e /proc/sys/kernel/io_uring_disabled ]; then
  sysctl -q kernel.io_uring_disabled=2 >/dev/null 2>&1 || true
fi
systemctl enable docker
if docker_has_containers; then
  echo "docker-host-setup: containers exist; not restarting dockerd" >&2
else
  systemctl restart docker
fi
for _ in $(seq 1 30); do
  docker info >/dev/null 2>&1 && break
  sleep 2
done
docker info >/dev/null
if ! docker_experimental_active; then
  if docker_has_containers; then
    echo "docker-host-setup: Docker checkpoint support is configured but the running dockerd has not loaded it; restart dockerd during a maintenance window" >&2
  else
    echo "docker-host-setup: Docker checkpoint support is not active after starting dockerd" >&2
    exit 1
  fi
fi

# The control-plane SSH user manages dockerd; nobody else gets the socket.
if id -u "$HOST_USER" >/dev/null 2>&1; then
  usermod -aG docker "$HOST_USER"
fi

docker --version
criu --version | head -1
