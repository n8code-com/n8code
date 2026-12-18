#!/usr/bin/env bash
# Build/refresh n8code's shared core containers on a Docker workspace host.
#
# These are server-level n8code core containers, owned by server create/update
# (`n8code install` / `sudo n8code update`), not by workspace creation:
#   - n8code-display: always-on desktop (XFCE + KasmVNC)
#   - n8code-android: shared Redroid device + viewer/controller (replaces the
#     old AVD emulator container; see scripts/n8code-android.sh)
#
# Workspace containers n8code-ws-* never build or create these; they only
# consume the display X11 socket and Android network. Updating this script's
# target images may briefly recreate the shared containers, while user
# workspaces keep running untouched.
set -euo pipefail

log() { printf '[n8code-shared] %s\n' "$*" >&2; }

ENGINE_DIR="${N8CODE_ENGINE_DIR:-/opt/n8code/core/current}"
DISPLAY_IMAGE="${N8CODE_DISPLAY_IMAGE:-n8code/display:latest}"
# Keep in sync with DISPLAY_CONFIG_VERSION in
# apps/api/src/providers/platform-docker-commands.ts.
DISPLAY_CONFIG_VERSION="${N8CODE_DISPLAY_CONFIG_VERSION:-2}"

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  log "Docker runtime is not available; skipping shared core containers"
  exit 0
fi

fingerprint_dir() {
  local dir="$1" f first=1
  (
    cd "$dir" || exit 1
    while IFS= read -r f; do
      [ -f "$f" ] || continue
      if [ "$first" = "1" ]; then
        printf '%s\n' "$f"
        first=0
      else
        # Match Node's files.map(f => `${name}\n${content}`).join("\n"):
        # a separator newline between entries, no trailing extra newline.
        printf '\n%s\n' "$f"
      fi
      cat "$f"
    done < <(LC_ALL=C ls -1)
  ) | sha256sum | cut -c1-16
}

apt_mirror_url() {
  local vendor=""
  if [ -r /sys/class/dmi/id/sys_vendor ]; then
    vendor="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)"
  fi
  case "$vendor" in
    *Hetzner*|*hetzner*)
      if curl -fsS --max-time 3 -o /dev/null "http://mirror.hetzner.com/ubuntu/packages/dists/noble/Release" 2>/dev/null; then
        printf '%s' "http://mirror.hetzner.com/ubuntu/packages"
      fi
      ;;
  esac
}

ensure_image() {
  local image="$1" subdir="$2"
  local dir="$ENGINE_DIR/$subdir" fp current mirror
  local build_args=()
  if [ ! -f "$dir/Dockerfile" ]; then
    log "warning: missing ${dir}/Dockerfile; cannot prepare ${image}"
    return 1
  fi
  fp="$(fingerprint_dir "$dir")"
  current="$(docker image inspect -f '{{ index .Config.Labels "n8code.sources" }}' "$image" 2>/dev/null || true)"
  if [ "$current" = "$fp" ]; then
    return 0
  fi
  mirror="$(apt_mirror_url)"
  if [ -n "$mirror" ]; then
    build_args=(--build-arg "APT_MIRROR=$mirror")
  fi
  log "building ${image} from ${subdir}"
  if ! docker build "${build_args[@]}" --label "n8code.sources=${fp}" -t "$image" "$dir" >/tmp/n8code-shared-image-build.log 2>&1; then
    tail -n 30 /tmp/n8code-shared-image-build.log >&2 || true
    log "warning: image build failed for ${image}"
    return 1
  fi
}

container_current() {
  local name="$1" image="$2" want_version="$3" info label image_id
  info="$(docker inspect -f '{{ index .Config.Labels "n8code.config-version" }} {{.Image}} {{.State.Running}}' "$name" 2>/dev/null || true)"
  [ -n "$info" ] || return 1
  label="$(printf '%s' "$info" | cut -d' ' -f1)"
  image_id="$(printf '%s' "$info" | cut -d' ' -f2)"
  [ "$label" = "$want_version" ] || return 1
  docker image inspect -f '{{.Id}}' "$image" 2>/dev/null | grep -qxF "$image_id"
}

ensure_display() {
  ensure_image "$DISPLAY_IMAGE" "workspace/display" || return 1
  if container_current n8code-display "$DISPLAY_IMAGE" "$DISPLAY_CONFIG_VERSION"; then
    if ! docker inspect -f '{{.State.Running}}' n8code-display 2>/dev/null | grep -qx true; then
      docker start n8code-display >/dev/null
    fi
    return 0
  fi
  if docker inspect n8code-display >/dev/null 2>&1; then
    log "recreating shared display container n8code-display"
    docker rm -f n8code-display >/dev/null
  else
    log "creating shared display container n8code-display"
  fi
  docker volume create n8code-display-x11 >/dev/null
  docker run -d \
    --name n8code-display \
    --restart unless-stopped \
    --label "n8code.config-version=${DISPLAY_CONFIG_VERSION}" \
    -p 127.0.0.1:6080:6080 \
    -p 127.0.0.1:6083-6093:6083-6093 \
    -v n8code-display-x11:/tmp/.X11-unix \
    "$DISPLAY_IMAGE" >/dev/null
}

ensure_android() {
  local control="$ENGINE_DIR/scripts/n8code-android.sh"
  if [ ! -f "$control" ]; then
    log "warning: missing ${control}; cannot prepare Redroid Android"
    return 1
  fi
  if ! grep -qw binder /proc/filesystems 2>/dev/null || [ ! -e /dev/binderfs/binder ]; then
    log "warning: binder/binderfs is not available on this host; skipping Redroid Android (run scripts/n8code-android-binder.sh as root)"
    return 1
  fi
  N8CODE_ENGINE_DIR="$ENGINE_DIR" bash "$control" ensure
}

ensure_display || log "warning: shared display container is unavailable"
ensure_android || log "warning: shared Redroid Android container is unavailable"
log "shared n8code containers ready"
