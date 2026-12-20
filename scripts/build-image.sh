#!/usr/bin/env bash
# Build the golden n8code workspace image from a stock Ubuntu cloud image.
#
# Run on an Incus host that already ran `install-host.sh` (so the `n8code-ws`
# profile, the `fast` pool and the `n8code` SSH user exist). The build happens in
# a throwaway container that inherits that profile, exactly like a workspace, so
# Docker/CRIU and the privileged settings are exercised before publish.
#
#   sudo bash scripts/build-image.sh            # build and publish as n8code
#   sudo bash scripts/build-image.sh --verify-only <container>
#
# What the image carries: the base runtime (git, CLI tools, Node, Python, uv,
# mise, Docker, CRIU) and the workspace profile. It does NOT carry the desktop,
# Firefox, the Android SDK or the build tools: those are workspace bundles the
# owner selects, installed inside the workspace afterwards.
#
# The script always verifies the result before publishing. An unverified publish
# is how the 2026.12.09 image ended up with a 0-byte libc.
set -euo pipefail


BUILD_NAME="${N8CODE_BUILD_NAME:-n8code-build}"
ALIAS="${N8CODE_IMAGE_ALIAS:-n8code}"
PROFILE="${N8CODE_BUILD_PROFILE:-n8code-ws}"
# Use `-` (not `:-`): an explicitly empty N8CODE_EXPORT_PATH means "do not
# export". Host installs and `n8code update` pass empty and only need the
# Incus alias, so no 4 GB tarball is written.
EXPORT_PATH="${N8CODE_EXPORT_PATH-/var/lib/n8code/n8code.tar.gz}"
SKIP_EXPORT=0
if [ -z "$EXPORT_PATH" ] || [ "$EXPORT_PATH" = "none" ]; then
  SKIP_EXPORT=1
fi
APT_CACHE_DIR="${N8CODE_APT_CACHE_DIR:-/var/cache/n8code/apt-archives}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSIONS_FILE="${N8CODE_VERSIONS_FILE:-$REPO_ROOT/versions.json}"

pin() {
  local key="$1" fallback="$2"
  if [ -f "$VERSIONS_FILE" ] && command -v jq >/dev/null 2>&1; then
    local value
    value="$(jq -r --arg key "$key" '.[$key] // empty' "$VERSIONS_FILE" 2>/dev/null)"
    [ -n "$value" ] && { printf '%s' "$value"; return 0; }
  fi
  printf '%s' "$fallback"
}

PIN_UBUNTU="$(pin ubuntu 24.04)"
PIN_NODE="$(pin node 22.22.1)"
PIN_PYTHON="$(pin python 3.12)"
PIN_DOCKER="$(pin docker '5:27.5.1-1~ubuntu.24.04~noble')"
PIN_CONTAINERD="$(pin containerd 1.7.27-1)"
PIN_CRIU="$(pin criu 4.3)"
BASE_IMAGE="${N8CODE_BASE_IMAGE:-images:ubuntu/${PIN_UBUNTU}}"

log() { printf '\n\033[1;34m[n8code-build]\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[n8code-build]\033[0m %s\n' "$*" >&2; }
die() { printf '\n\033[1;31m[n8code-build]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run as root (sudo)."
command -v incus >/dev/null 2>&1 || die "Incus is not installed on this host."
incus profile show "$PROFILE" >/dev/null 2>&1 || die "Profile ${PROFILE} is missing; run install-host.sh first."

inside() { incus exec "$BUILD_NAME" -- "$@"; }
push() { incus file push "$1" "$BUILD_NAME$2"; }

# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------
verify_image() {
  local name="$1"
  local failures=0
  check() {
    local label="$1"
    shift
    if incus exec "$name" -- bash -lc "$*" >/dev/null 2>&1; then
      printf '  ok    %s\n' "$label"
    else
      printf '  FAIL  %s\n' "$label"
      failures=$((failures + 1))
    fi
  }
  log "Verifying the image"
  # libc must be a real file: the 2026.12.09 image shipped it as 0 bytes.
  # shellcheck disable=SC2016 # the check command is evaluated inside the container.
  check "libc is intact" 'test "$(stat -c%s /usr/lib/x86_64-linux-gnu/libc.so.6)" -gt 1000000'
  # shellcheck disable=SC2016 # the check command is evaluated inside the container.
  check "dpkg database is populated" 'test "$(ls /var/lib/dpkg/info | wc -l)" -gt 200'
  check "libc is loadable" 'ldd /bin/bash'
  check "node matches ${PIN_NODE}" "node -v | grep -qx 'v${PIN_NODE}'"
  check "npm runs" 'npm -v'
  check "pnpm installed" 'pnpm --version'
  check "python matches ${PIN_PYTHON}" "python3 -V | grep -q 'Python ${PIN_PYTHON}'"
  check "uv installed" 'test -x /home/dev/.local/bin/uv'
  check "mise installed" 'test -x /home/dev/.local/bin/mise'
  check "git installed" 'git --version'
  # Per-project agent isolation and member tenancy apply POSIX ACLs.
  check "setfacl installed" 'command -v setfacl'
  check "docker installed" 'docker --version'
  check "criu matches ${PIN_CRIU}" "criu --version | grep -q '${PIN_CRIU}'"
  check "workspace profile helper" 'test -x /usr/local/bin/n8code-workspace-profile'
  check "android bake script" 'test -x /usr/local/bin/n8code-android-bake'
  check "history helper" 'test -x /usr/local/bin/n8code-history'
  check "events helper" 'test -x /usr/local/bin/n8code-events && test -f /usr/local/bin/n8code-events.mjs'
  check "backup helper" 'test -x /usr/local/bin/n8code-backup'
  check "git credential helper" 'test -x /usr/local/bin/n8code-git-credential'
  # Desktop and Android are bundles, so the base image must NOT carry them.
  check "desktop is not baked" '! command -v Xvnc'
  check "android is not baked" 'test ! -d /opt/android-sdk'
  check "no bake leftovers" 'test ! -e /root/.local/share/pipx'
  if [ "$failures" -ne 0 ]; then
    die "Verification failed with ${failures} problem(s); not publishing."
  fi
  log "Verification passed"
}

if [ "${1:-}" = "--verify-only" ]; then
  [ -n "${2:-}" ] || die "usage: build-image.sh --verify-only <container>"
  verify_image "$2"
  exit 0
fi

# ---------------------------------------------------------------------------
# Base image
# ---------------------------------------------------------------------------
log "Removing any previous build container"
incus delete --force "$BUILD_NAME" >/dev/null 2>&1 || true

log "Launching ${BASE_IMAGE} as ${BUILD_NAME} with profile ${PROFILE}"
# Only the workspace profile: it already defines root and eth0, and pairing it
# with `default` would duplicate both device names.
incus launch "$BASE_IMAGE" "$BUILD_NAME" -p "$PROFILE" --quiet

log "Waiting for the container"
for _ in $(seq 1 180); do
  if inside true >/dev/null 2>&1; then break; fi
  sleep 2
done
inside true >/dev/null 2>&1 || die "The build container did not start"

inside bash -lc 'cloud-init status --wait >/dev/null 2>&1 || true; mkdir -p /run/lock'
if [ -n "$APT_CACHE_DIR" ] && install -d -m 0755 "$APT_CACHE_DIR" 2>/dev/null; then
  incus config device add "$BUILD_NAME" aptcache disk "source=${APT_CACHE_DIR}" path=/var/cache/apt/archives 2>/dev/null || true
fi
inside bash -lc 'export DEBIAN_FRONTEND=noninteractive; apt-get update'

# ---------------------------------------------------------------------------
# Base packages, Node, Python, Docker, CRIU
# ---------------------------------------------------------------------------
log "Installing base packages"
inside bash -lc '
set -e
export DEBIAN_FRONTEND=noninteractive
printf "Acquire::Retries \"10\";\n" > /etc/apt/apt.conf.d/99n8code-retries
apt-get install -y --no-install-recommends \
  git curl wget unzip zip jq ca-certificates gnupg lsb-release \
  python3 python3-venv python3-pip pipx \
  ripgrep fd-find htop tmux zsh restic sshpass \
  util-linux iptables iproute2 openssh-server sudo acl \
  build-essential
'

log "Installing Node 22 and pnpm"
inside env PIN_NODE="$PIN_NODE" bash -lc '
set -e
export DEBIAN_FRONTEND=noninteractive
curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
apt-get install -y "nodejs=${PIN_NODE}-1nodesource1"
npm install -g pnpm >/dev/null
corepack enable || true
'

log "Installing Docker and CRIU"
inside env PIN_DOCKER="$PIN_DOCKER" PIN_CONTAINERD="$PIN_CONTAINERD" bash -lc '
set -e
export DEBIAN_FRONTEND=noninteractive
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
printf "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable\n" \
  > /etc/apt/sources.list.d/docker.list
apt-get update
apt-get install -y docker-ce="${PIN_DOCKER}" \
  docker-ce-cli="${PIN_DOCKER}" \
  docker-ce-rootless-extras="${PIN_DOCKER}" \
  containerd.io="${PIN_CONTAINERD}" docker-buildx-plugin docker-compose-plugin
apt-mark hold docker-ce docker-ce-cli docker-ce-rootless-extras containerd.io || true
printf "{\n  \"experimental\": true\n}\n" > /etc/docker/daemon.json
systemctl enable docker >/dev/null 2>&1 || true
if ! apt-get install -y criu >/dev/null 2>&1; then
  apt-get install -y software-properties-common
  add-apt-repository -y ppa:criu/ppa
  apt-get update
  apt-get install -y criu
fi
mkdir -p /etc/criu
touch /etc/criu/runc.conf
grep -qx unprivileged /etc/criu/runc.conf || echo unprivileged >> /etc/criu/runc.conf
'

# ---------------------------------------------------------------------------
# Workspace user and profile
# ---------------------------------------------------------------------------
log "Creating the workspace user"
inside bash -lc '
set -e
if ! id -u dev >/dev/null 2>&1; then useradd -m -s /bin/bash -G sudo,docker dev; fi
usermod -aG sudo,docker dev
echo "dev ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-n8code
chmod 0440 /etc/sudoers.d/90-n8code
mkdir -p /home/dev/workspace /home/dev/.vnc /home/dev/.config
chown -R dev:dev /home/dev
'

log "Installing mise and uv for the dev user"
inside bash -lc '
runuser -u dev -- env HOME=/home/dev bash -lc "curl -fsSL https://mise.run | sh" >/dev/null 2>&1 || true
runuser -u dev -- env HOME=/home/dev bash -lc "curl -LsSf https://astral.sh/uv/install.sh | sh" >/dev/null 2>&1 || true
'
inside bash -lc '
grep -qx "mise activate" /home/dev/.bashrc 2>/dev/null || true
cat > /etc/profile.d/90-n8code-tools.sh <<"PROFILE"
export PATH="/home/dev/.local/bin:$PATH"
PROFILE
chmod 0644 /etc/profile.d/90-n8code-tools.sh
'

# ---------------------------------------------------------------------------
# Push the workspace runtime from this repository
# ---------------------------------------------------------------------------
log "Pushing the workspace runtime"
[ -d "$REPO_ROOT/workspace" ] || die "workspace/ is missing next to scripts/"

push "$REPO_ROOT/scripts/workspace-inplace.sh" /tmp/workspace-inplace.sh
push "$REPO_ROOT/workspace/agent/n8code-history.mjs" /tmp/n8code-history
push "$REPO_ROOT/workspace/agent/n8code-events.mjs" /tmp/n8code-events.mjs
push "$REPO_ROOT/workspace/backup/n8code-backup" /tmp/n8code-backup
push "$REPO_ROOT/workspace/deploy/n8code-deploy" /tmp/n8code-deploy
push "$REPO_ROOT/workspace/agent/agent.mjs" /tmp/n8code-agent
push "$REPO_ROOT/scripts/workspace-android-bake.sh" /tmp/n8code-android-bake
push "$REPO_ROOT/scripts/workspace-bundles.sh" /tmp/n8code-bundles
push "$REPO_ROOT/workspace/config/n8code-git-credential" /tmp/n8code-git-credential

inside install -m 0755 /tmp/n8code-history /usr/local/bin/n8code-history
inside install -m 0755 /tmp/n8code-events.mjs /usr/local/bin/n8code-events.mjs
inside bash -lc "printf '%s\\n' '#!/bin/sh' 'exec node /usr/local/bin/n8code-events.mjs \"\$@\"' > /usr/local/bin/n8code-events && chmod 0755 /usr/local/bin/n8code-events"
inside install -m 0755 /tmp/n8code-backup /usr/local/bin/n8code-backup
inside install -m 0755 /tmp/n8code-deploy /usr/local/bin/n8code-deploy
inside install -m 0755 /tmp/n8code-agent /usr/local/bin/n8code-agent
inside install -m 0755 /tmp/n8code-android-bake /usr/local/bin/n8code-android-bake
inside install -m 0755 /tmp/n8code-bundles /usr/local/bin/n8code-bundles
inside install -m 0755 /tmp/n8code-git-credential /usr/local/bin/n8code-git-credential

log "Applying the workspace profile"
inside bash /tmp/workspace-inplace.sh

# ---------------------------------------------------------------------------
# Clean up before publish
# ---------------------------------------------------------------------------
# Record the pins inside the image so the control plane can show what an update
# changes without guessing.
if [ -f "$VERSIONS_FILE" ]; then
  inside bash -lc "mkdir -p /etc/n8code"
  incus file push "$VERSIONS_FILE" "$BUILD_NAME/etc/n8code/versions.json"
fi

log "Cleaning build leftovers"
inside bash -lc '
set -e
rm -rf /root/.local/share/pipx /home/dev/.cache
# Keep /var/cache/apt/archives; it is the shared .deb cache on this host.
rm -rf /home/dev/.n8code/history
rm -rf /var/lib/apt/lists/* /tmp/* /tmp/.[!.]* /var/tmp/* 2>/dev/null || true
systemctl stop n8code-history.service 2>/dev/null || true
find /var/log -type f -exec truncate -s 0 {} \; 2>/dev/null || true
rm -f /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend
# Never truncate the dpkg database: it is what keeps apt working.
'

# ---------------------------------------------------------------------------
# Verify, publish, export
# ---------------------------------------------------------------------------
verify_image "$BUILD_NAME"

log "Stopping the build container"
incus stop "$BUILD_NAME" --force >/dev/null

log "Publishing as ${ALIAS}"
incus publish "$BUILD_NAME" --alias "$ALIAS" --reuse --expire 2099-01-01T00:00:00Z
incus image show "$ALIAS" | sed 's/^expires_at:.*/expires_at: 2099-01-01T00:00:00Z/' \
  | incus image edit "$ALIAS" >/dev/null 2>&1 || true

log "Deleting the build container"
incus delete --force "$BUILD_NAME" >/dev/null 2>&1 || true

if [ "$SKIP_EXPORT" = "1" ]; then
  log "Skipping the image export (N8CODE_EXPORT_PATH is empty)"
  incus image list "$ALIAS" --format csv -c l,f,s
  log "Done."
  exit 0
fi
mkdir -p "$(dirname "$EXPORT_PATH")"
log "Exporting to ${EXPORT_PATH}"
incus image export "$ALIAS" "${EXPORT_PATH%.tar.gz}" --quiet
sha256sum "${EXPORT_PATH}" | awk '{print "sha256 " $1}'
ls -l "${EXPORT_PATH}"
incus image list "$ALIAS" --format csv -c l,f,s
log "Done. Publish: aws s3 cp ${EXPORT_PATH} s3://n8code-get/downloads/n8code.tar.gz"
