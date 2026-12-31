#!/usr/bin/env bash
# Enable Docker CRIU checkpoint/restore support inside a N8code workspace.
#
# The control plane pushes and runs this script on workspace create/start/
# restore. It is idempotent:
#   - installs the checkpoint-compatible Docker/containerd versions;
#   - installs criu when it is missing;
#   - turns on Docker's experimental checkpoint support in daemon.json;
#   - configures CRIU for the nested/privileged workspace;
#   - makes /proc/sys writable so CRIU can restore the UTS sysctls;
#   - restarts Docker only when N8CODE_ALLOW_DOCKER_RESTART=1 and the running
#     daemon has not loaded the current configuration yet.
#
# Fleet profile jobs run the in-place profile without that env var, so they
# never restart Docker underneath a user's running project containers.
set -u

log() { printf '[n8code-checkpoint] %s\n' "$*"; }
fail() { printf '[n8code-checkpoint] %s\n' "$*" >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=l
export NEEDRESTART_SUSPEND=1

DOCKER_VERSION="5:27.5.1-1~ubuntu.24.04~noble"
CONTAINERD_VERSION="1.7.27-1"

install_criu() {
  if apt-get install -y -qq criu >/dev/null 2>&1; then
    return 0
  fi
  log "criu is not in the enabled Ubuntu repositories; adding the CRIU PPA"
  if ! command -v add-apt-repository >/dev/null 2>&1; then
    apt-get install -y -qq software-properties-common || return 1
  fi
  add-apt-repository -y ppa:criu/ppa >/dev/null || return 1
  apt-get update -qq || return 1
  apt-get install -y -qq criu
}

wait_for_docker() {
  for _ in $(seq 1 30); do
    if docker info >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

if ! command -v docker >/dev/null 2>&1; then
  fail "docker is not installed in this workspace"
fi

# CRIU must run without a seccomp filter. Do not install the runtime when the
# workspace applies one; Suspend will use the stop path with an explicit warning.
seccomp_mode=$(awk '/^Seccomp:/{print $2}' /proc/self/status 2>/dev/null || true)
if [ -n "${seccomp_mode:-}" ] && [ "$seccomp_mode" != "0" ]; then
  log "workspace seccomp blocks CRIU checkpoints; skipping checkpoint runtime"
  exit 0
fi

# Docker 28.0 broke checkpoint restore for non-host networks
# (moby/moby#50750). Docker 27.5.1 + containerd 1.7.27 is the last known-good
# combination for project Compose networks.
wait_for_docker || true
current_docker=$(docker info --format '{{.ServerVersion}}' 2>/dev/null || true)
if [ "$current_docker" != "27.5.1" ]; then
  if [ "${N8CODE_ALLOW_DOCKER_RESTART:-0}" != "1" ]; then
    log "Docker 27.5.1 is required for checkpoints but Docker restart is not allowed"
    exit 0
  fi
  log "installing Docker 27.5.1 and containerd 1.7.27 for checkpoint compatibility"
  apt-get update -qq || fail "apt-get update failed while installing Docker 27.5.1"
  apt-get install -y --allow-downgrades --allow-change-held-packages \
    "docker-ce=$DOCKER_VERSION" \
    "docker-ce-cli=$DOCKER_VERSION" \
    "docker-ce-rootless-extras=$DOCKER_VERSION" \
    "containerd.io=$CONTAINERD_VERSION" ||
    fail "could not install the checkpoint-compatible Docker version"
  apt-mark hold docker-ce docker-ce-cli docker-ce-rootless-extras containerd.io \
    >/dev/null 2>&1 || true
  systemctl restart docker || fail "docker restart failed after the version change"
  wait_for_docker || fail "docker did not come back after the version change"
fi

if ! command -v criu >/dev/null 2>&1; then
  log "installing criu"
  apt-get update -qq || fail "apt-get update failed while installing criu"
  install_criu || fail "could not install criu from Ubuntu or the CRIU PPA"
fi
command -v criu >/dev/null 2>&1 || fail "criu is still not available after installation"

# runc invokes CRIU through /etc/criu/runc.conf. Unprivileged mode skips the
# time-namespace restore step, which fails inside the privileged workspace
# even though the container itself is privileged. Project containers need
# established TCP sockets and file locks dumped too.
install -d -m 0755 /etc/criu /etc/docker /etc/n8code
touch /etc/criu/runc.conf
for option in unprivileged tcp-established file-locks; do
  grep -qx "$option" /etc/criu/runc.conf || echo "$option" >>/etc/criu/runc.conf
done

# CRIU restores the UTS hostname through /proc/sys/kernel/hostname. Make
# /proc/sys writable for restore in the container.
mount -o remount,rw /proc/sys 2>/dev/null ||
  log "warning: could not remount /proc/sys writable; CRIU restore may fail"

daemon_json=/etc/docker/daemon.json

write_daemon_json() {
  local tmp
  tmp="$(mktemp "${daemon_json}.XXXXXX")"
  cat >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$daemon_json" || { rm -f "$tmp"; fail "could not write $daemon_json"; }
}

if [ -f "$daemon_json" ]; then
  if command -v jq >/dev/null 2>&1; then
    if ! jq -e '.experimental == true' "$daemon_json" >/dev/null 2>&1; then
      updated="$(jq '. + {"experimental": true}' "$daemon_json")" ||
        fail "$daemon_json is not valid JSON"
      printf '%s\n' "$updated" | write_daemon_json
    fi
  elif ! grep -Eq '"experimental"[[:space:]]*:[[:space:]]*true' "$daemon_json"; then
    fail "$daemon_json does not enable experimental features and jq is unavailable"
  fi
else
  printf '{\n  "experimental": true\n}\n' | write_daemon_json
fi

marker=/etc/n8code/docker-experimental
config_hash="$(sha256sum "$daemon_json" 2>/dev/null | awk '{print $1}')"
[ -n "$config_hash" ] || fail "could not hash $daemon_json"
if [ -f "$marker" ] && grep -qx "runtime=1 hash=$config_hash" "$marker" 2>/dev/null; then
  log "docker checkpoint support is ready"
  exit 0
fi

if [ "${N8CODE_ALLOW_DOCKER_RESTART:-0}" != "1" ]; then
  log "docker experimental checkpoint support is configured but a restart is pending"
  exit 0
fi

log "restarting docker to enable experimental checkpoint support"
rm -f "$marker"
systemctl restart docker || fail "docker restart failed"
wait_for_docker || fail "docker did not come back after the restart"
printf 'runtime=1 hash=%s\n' "$config_hash" >"$marker" || fail "could not write $marker"
log "docker checkpoint support is ready"
