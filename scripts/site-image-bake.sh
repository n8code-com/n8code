#!/usr/bin/env bash
# Bake the public n8code-site image.
#
# Run on an Incus host as root (or as a user in incus-admin). The image is the
# base for both per-site containers and the per-host n8code-edge container. It
# carries Node 22, Caddy, the site server, the edge router and the systemd
# units; the role is enabled per container by site-inplace.sh.
#
#   sudo bash scripts/site-image-bake.sh
#   incus image export n8code-site /var/lib/n8code/n8code-site --quiet
#   sha256sum /var/lib/n8code/n8code-site.tar.gz
set -euo pipefail

IMAGE_NAME="${N8CODE_SITE_IMAGE:-n8code-site}"
SOURCE_IMAGE="${N8CODE_SITE_SOURCE_IMAGE:-images:ubuntu/24.04}"
PATCH_NAME="${N8CODE_SITE_PATCH:-n8code-site-patch}"
KEEP_PATCH="${N8CODE_SITE_KEEP_PATCH:-0}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# Public engine checkout uses workspace/; the private app mirror uses
# images/workspace/. Support both so the deployed copy can bake too.
WORKSPACE_DIR="${REPO_DIR}/workspace"
[ -d "$WORKSPACE_DIR/site" ] || WORKSPACE_DIR="${REPO_DIR}/images/workspace"
RUNTIME_DIR="/tmp/n8code-site-runtime"

log() { printf '\n\033[1;34m[n8code]\033[0m %s\n' "$*"; }
die() { printf '\n\033[1;31m[n8code]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run as root (sudo)."
command -v incus >/dev/null 2>&1 || die "incus is required"

for file in \
  "${WORKSPACE_DIR}/site/server.mjs" \
  "${WORKSPACE_DIR}/edge/router.mjs" \
  "${WORKSPACE_DIR}/edge/Caddyfile" \
  "${WORKSPACE_DIR}/systemd/n8code-site.service" \
  "${WORKSPACE_DIR}/systemd/n8code-edge.service" \
  "${WORKSPACE_DIR}/systemd/n8code-edge-caddy.service" \
  "${REPO_DIR}/scripts/site-inplace.sh"; do
  [ -s "$file" ] || die "Missing ${file}"
done

cleanup() {
  if [ "$KEEP_PATCH" != "1" ]; then
    incus delete --force "$PATCH_NAME" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

incus delete --force "$PATCH_NAME" >/dev/null 2>&1 || true
log "Creating ${PATCH_NAME} from ${SOURCE_IMAGE}"
incus init "$SOURCE_IMAGE" "$PATCH_NAME" --quiet
incus start "$PATCH_NAME" --quiet

log "Waiting for network inside the patch container"
incus exec "$PATCH_NAME" -- bash -c '
  for i in $(seq 1 45); do
    getent hosts deb.debian.org >/dev/null 2>&1 && exit 0
    sleep 2
  done
  exit 1
' || die "The patch container has no network access"

incus exec "$PATCH_NAME" -- install -d -m 0755 "$RUNTIME_DIR"
incus file push "${WORKSPACE_DIR}/site/server.mjs" "${PATCH_NAME}${RUNTIME_DIR}/server.mjs"
incus file push "${WORKSPACE_DIR}/edge/router.mjs" "${PATCH_NAME}${RUNTIME_DIR}/router.mjs"
incus file push "${WORKSPACE_DIR}/edge/Caddyfile" "${PATCH_NAME}${RUNTIME_DIR}/Caddyfile"
incus file push "${WORKSPACE_DIR}/systemd/n8code-site.service" "${PATCH_NAME}${RUNTIME_DIR}/n8code-site.service"
incus file push "${WORKSPACE_DIR}/systemd/n8code-edge.service" "${PATCH_NAME}${RUNTIME_DIR}/n8code-edge.service"
incus file push "${WORKSPACE_DIR}/systemd/n8code-edge-caddy.service" "${PATCH_NAME}${RUNTIME_DIR}/n8code-edge-caddy.service"
incus file push "${REPO_DIR}/scripts/site-inplace.sh" "${PATCH_NAME}/tmp/site-inplace.sh"

log "Installing the site runtime"
incus exec "$PATCH_NAME" -- bash /tmp/site-inplace.sh --enable none

log "Cleaning the image"
incus exec "$PATCH_NAME" -- bash -c '
  apt-get clean
  rm -rf /var/lib/apt/lists/* /var/cache/apt/* /tmp/* /var/tmp/* \
    /var/lib/cloud /var/log/journal /var/lib/systemd/random-seed
  find /var/log -type f -exec truncate -s 0 {} + 2>/dev/null || true
  rm -f /etc/machine-id
'
incus stop "$PATCH_NAME" --quiet

log "Publishing ${IMAGE_NAME}"
incus publish "$PATCH_NAME" --alias "$IMAGE_NAME" --reuse --expire 2099-01-01T00:00:00Z
incus image list "$IMAGE_NAME" --format csv -c l,f,s
log "Baked ${IMAGE_NAME}"
cat <<EOF

Next:
  incus image export ${IMAGE_NAME} /var/lib/n8code/${IMAGE_NAME} --quiet
  sha256sum /var/lib/n8code/${IMAGE_NAME}.tar.gz
  # upload the tarball to the control plane and update the site image manifest
EOF
