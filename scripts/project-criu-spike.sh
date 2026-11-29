#!/usr/bin/env bash
# Manual-only CRIU checkpoint/restore spike for a disposable N8code workspace.
#
# Run this INSIDE the workspace container, not on the VPS host:
#   bash project-criu-spike.sh --yes
#
# It installs criu, enables Docker experimental mode and restarts dockerd. That
# stops every project container in the workspace. Do not run it on a workspace
# with work in progress. The test container is disposable.
set -euo pipefail

if [[ "${1:-}" != "--yes" ]]; then
  cat >&2 <<'EOF'
This is an experimental, destructive validation script.

It will:
  - install the criu package,
  - enable Docker's experimental checkpoint support,
  - restart dockerd (stopping all project containers),
  - create, checkpoint, restore and delete a disposable test container.

Run only on a disposable workspace:
  bash project-criu-spike.sh --yes
EOF
  exit 1
fi

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run as root inside the workspace (sudo bash $0 --yes)" >&2
  exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "Docker is not installed in this workspace." >&2
  exit 1
fi

docker_version="$(docker info --format '{{.ServerVersion}}' 2>/dev/null || true)"
case "$docker_version" in
  27.*) ;;
  *)
    echo "Docker 27.x is required: Docker 28+ cannot restore bridge-network checkpoints (moby/moby#50750)." >&2
    echo "Current Docker: ${docker_version:-unknown}" >&2
    exit 1
    ;;
esac

if ! command -v jq >/dev/null 2>&1; then
  echo "jq is required to update /etc/docker/daemon.json." >&2
  exit 1
fi

if ! command -v criu >/dev/null 2>&1; then
  echo "Installing criu..."
  apt-get update
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y criu >/dev/null 2>&1; then
    echo "criu is not in the enabled Ubuntu repositories; adding the CRIU PPA..."
    apt-get install -y software-properties-common
    add-apt-repository -y ppa:criu/ppa
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y criu
  fi
fi

mkdir -p /etc/docker /etc/criu
touch /etc/criu/runc.conf
grep -qx unprivileged /etc/criu/runc.conf || echo unprivileged >>/etc/criu/runc.conf
mount -o remount,rw /proc/sys 2>/dev/null || true
if [[ -f /etc/docker/daemon.json ]]; then
  current="$(cat /etc/docker/daemon.json)"
  printf '%s' "$current" | jq '. + {"experimental": true}' >/etc/docker/daemon.json.tmp
  mv /etc/docker/daemon.json.tmp /etc/docker/daemon.json
else
  printf '{\n  "experimental": true\n}\n' >/etc/docker/daemon.json
fi

echo "Restarting Docker with experimental checkpoint support..."
systemctl restart docker
for _ in $(seq 1 30); do
  if docker info >/dev/null 2>&1; then break; fi
  sleep 1
done
if ! docker info >/dev/null 2>&1; then
  echo "Docker did not come back after the restart." >&2
  exit 1
fi
mkdir -p /etc/n8code
printf 'runtime=1 hash=%s\n' "$(sha256sum /etc/docker/daemon.json | awk '{print $1}')" \
  >/etc/n8code/docker-experimental

TEST_CONTAINER=n8code-criu-test
docker rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true

echo "Starting a disposable counter container..."
docker run -d --name "$TEST_CONTAINER" busybox \
  sh -c 'i=0; while true; do i=$((i+1)); echo "$i" >> /tmp/counter; sleep 1; done'

sleep 5
before="$(docker exec "$TEST_CONTAINER" sh -c 'wc -l < /tmp/counter' | tr -d ' ')"
echo "Counter lines before checkpoint: $before"

echo "Creating checkpoint..."
if ! docker checkpoint create "$TEST_CONTAINER" spike; then
  echo "FAIL: Docker could not create the checkpoint (CRIU unsupported or blocked)." >&2
  docker rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true
  exit 1
fi

echo "Restoring checkpoint..."
if ! docker start --checkpoint=spike "$TEST_CONTAINER" >/dev/null; then
  echo "FAIL: Docker could not restore the checkpoint." >&2
  docker rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true
  exit 1
fi

sleep 5
after="$(docker exec "$TEST_CONTAINER" sh -c 'wc -l < /tmp/counter' | tr -d ' ')"
echo "Counter lines after restore:  $after"

if [[ "$after" -gt "$before" ]]; then
  echo "PASS: container resumed from the checkpoint and continued its counter."
else
  echo "FAIL: counter did not advance after restore." >&2
  docker rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true
  exit 1
fi

docker checkpoint rm "$TEST_CONTAINER" spike >/dev/null 2>&1 || true
docker rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true
echo
echo "CRIU checkpoint/restore works for this simple container."
echo "Next: repeat with a TCP-listening dev server and a multi-container Compose project"
echo "before relying on project Suspend in production."
