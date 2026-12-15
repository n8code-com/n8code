#!/usr/bin/env bash
# N8code workspace in-place profile update.
#
# Phase 1 (conservative): one KasmVNC desktop, no Incus agent, no printing,
# mDNS, crash reporting, unattended upgrades or desktop-indexing extras.
# Agent CLIs are installed on demand from official sources, so the image only
# carries the package managers (npm, pipx, uv) and no agent binary.
# Idempotent; safe to run on an existing workspace while the desktop is up.
#
# Run as root inside the workspace:
#   bash /tmp/n8code-workspace-profile.sh
#
# It installs itself as /usr/local/bin/n8code-workspace-profile so the next
# workspace bootstrap can re-apply it.
#
# Fix propagation: the VERSION marker below is the in-place carrier for
# workspace fixes. After changing this script, bump VERSION, re-bake/publish the
# image, update data/stable-image.json, and roll both OVH and Contabo.
# Control-plane fixes belong in apps/api, not here.
set -u
export DEBIAN_FRONTEND=noninteractive

VERSION="${N8CODE_PROFILE_VERSION:-2026.12.15-persistent-config}"

log() { printf '[n8code-profile] %s\n' "$*"; }

# Steady-state fast path: once this profile version is applied there is nothing
# to do on subsequent starts. Pass --force or N8CODE_PROFILE_FORCE=1 to re-run.
FORCE_PROFILE="${N8CODE_PROFILE_FORCE:-0}"
case "${1:-}" in
  --force) FORCE_PROFILE=1 ;;
esac
if [ "$FORCE_PROFILE" != "1" ] \
  && [ "$(cat /etc/n8code/workspace-profile 2>/dev/null || true)" = "$VERSION" ]; then
  exit 0
fi
