#!/usr/bin/env bash
# Build/refresh the selected shared n8code core containers on a Docker host.
#
# Features are chosen per server and passed in N8CODE_FEATURES:
# Core shared container (always ensured):
#   n8code-relay  host-local relay agent dialing the regional edges (stateless)
# Optional features:
#   display  n8code-display (always-on XFCE + KasmVNC desktop)
#   android  n8code-android-device + n8code-android (Redroid + viewer)
#   sites    n8code/site image + n8code-edge (Docker edge router)
#
# These are server-level containers owned by server create/update
# (`n8code install` / `sudo n8code update`), not by workspace creation. User
# workspace containers n8code-ws-* are never touched. Disabled features have
# their shared container removed (volumes are kept).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/n8code-ui.sh" ]; then
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/n8code-ui.sh"
fi

log() { printf '[n8code-shared] %s\n' "$*" >&2; }

ENGINE_DIR="${N8CODE_ENGINE_DIR:-/opt/n8code/core/current}"
MIRROR_HELPER="${ENGINE_DIR}/scripts/n8code-mirrors.sh"
DISPLAY_IMAGE="${N8CODE_DISPLAY_IMAGE:-n8code/display:latest}"
# Keep in sync with DISPLAY_CONFIG_VERSION in
# apps/api/src/providers/platform-docker-commands.ts.
DISPLAY_CONFIG_VERSION="${N8CODE_DISPLAY_CONFIG_VERSION:-2}"
FEATURES="${N8CODE_FEATURES:-}"
BROWSERS="${N8CODE_BROWSERS:-}"

feature_enabled() {
  case ",${FEATURES}," in
    *",$1,"*) return 0 ;;
    *) return 1 ;;
  esac
}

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
        printf '\n%s\n' "$f"
      fi
      cat "$f"
    done < <(LC_ALL=C ls -1)
  ) | sha256sum | cut -c1-16
}

configured_apt_mirror() {
  local mirror=""
  if [ -f "$MIRROR_HELPER" ]; then
    mirror="$(bash "$MIRROR_HELPER" get apt 2>/dev/null || true)"
  fi
  case "$mirror" in
    http://*|https://*) printf '%s' "$mirror" ;;
  esac
}

ensure_image() {
  local image="$1" subdir="$2" fp_extra="${3:-}"
  shift 3
  local dir="$ENGINE_DIR/$subdir" fp current mirror
  local build_args=("$@")
  if [ ! -f "$dir/Dockerfile" ]; then
    log "warning: missing ${dir}/Dockerfile; cannot prepare ${image}"
    return 1
  fi
  fp="$(fingerprint_dir "$dir")"
  if [ -n "$fp_extra" ]; then
    fp="${fp}-$(printf '%s' "$fp_extra" | sha256sum | cut -c1-8)"
  fi
  current="$(docker image inspect -f '{{ index .Config.Labels "n8code.sources" }}' "$image" 2>/dev/null || true)"
  if [ "$current" = "$fp" ]; then
    return 0
  fi
  mirror="$(configured_apt_mirror)"
  if [ -n "$mirror" ]; then
    build_args+=(--build-arg "APT_MIRROR=$mirror")
  fi
  log "building ${image} from ${subdir}"
  if declare -F n8code_quiet >/dev/null 2>&1; then
    if ! n8code_quiet "Building ${image} image" docker build "${build_args[@]}" --label "n8code.sources=${fp}" -t "$image" "$dir"; then
      tail -n 30 "${N8CODE_LOG_FILE:-/tmp/n8code-shared-image-build.log}" >&2 || true
      log "warning: image build failed for ${image}"
      return 1
    fi
  else
    if ! docker build "${build_args[@]}" --label "n8code.sources=${fp}" -t "$image" "$dir" >/tmp/n8code-shared-image-build.log 2>&1; then
      tail -n 30 /tmp/n8code-shared-image-build.log >&2 || true
      log "warning: image build failed for ${image}"
      return 1
    fi
  fi
}

container_current() {
  local name="$1" image="$2" want_version="$3" info label image_id
  info="$(docker inspect -f '{{ index .Config.Labels "n8code.config-version" }} {{.Image}} {{.State.Running}}' "$name" 2>/dev/null || true)"
  [ -n "$info" ] || return 1
  label="$(printf '%s' "$info" | cut -d' ' -f1)"
  image_id="$(printf '%s' "$info" | cut -d' ' -f2)"
  [ "$label" = "$want_version" ] || return 1
  grep -qxF "$image_id" < <(docker image inspect -f '{{.Id}}' "$image" 2>/dev/null)
}

remove_container() {
  local name="$1"
  if docker inspect "$name" >/dev/null 2>&1; then
    log "removing disabled shared container ${name}"
    docker rm -f "$name" >/dev/null 2>&1 || true
  fi
}

ensure_relay() {
  ensure_image "n8code/relay:latest" "workspace/relay" "" || return 1
  local host_user="n8code" host_home relay_dir
  if [ -f /etc/n8code/host.env ]; then
    host_user="$(grep -E '^N8CODE_SSH_USER=' /etc/n8code/host.env 2>/dev/null \
      | head -1 | cut -d= -f2- | tr -d "'\"" || true)"
  fi
  [ -n "$host_user" ] || host_user="n8code"
  host_home="$(getent passwd "$host_user" 2>/dev/null | cut -d: -f6 || true)"
  [ -n "$host_home" ] || host_home="/home/${host_user}"
  relay_dir="${host_home}/.config/n8code"
  install -d -m 0700 "$relay_dir" 2>/dev/null || true
  chown "${host_user}:${host_user}" "$relay_dir" 2>/dev/null || true
  chmod 0700 "$relay_dir" 2>/dev/null || true

  local version="1"
  if container_current n8code-relay "n8code/relay:latest" "$version"; then
    if ! grep -qx true < <(docker inspect -f '{{.State.Running}}' n8code-relay 2>/dev/null); then
      docker start n8code-relay >/dev/null
    fi
    return 0
  fi
  if docker inspect n8code-relay >/dev/null 2>&1; then
    log "recreating shared relay agent container n8code-relay"
    docker rm -f n8code-relay >/dev/null
  else
    log "creating shared relay agent container n8code-relay"
  fi
  docker run -d \
    --name n8code-relay \
    --restart unless-stopped \
    --network host \
    --security-opt no-new-privileges \
    --label "n8code.config-version=${version}" \
    --label "n8code.role=relay" \
    -v "${relay_dir}:/run/n8code-relay:ro" \
    --tmpfs /tmp:rw,noexec,nosuid,size=16m \
    "n8code/relay:latest" >/dev/null
}

ensure_display() {
  local -a browser_args=()
  if [ -n "$BROWSERS" ]; then
    browser_args=(--build-arg "N8CODE_BROWSERS=$BROWSERS")
  fi
  ensure_image "$DISPLAY_IMAGE" "workspace/display" "browsers=$BROWSERS" \
    "${browser_args[@]}" || return 1
  if container_current n8code-display "$DISPLAY_IMAGE" "$DISPLAY_CONFIG_VERSION"; then
    if ! grep -qx true < <(docker inspect -f '{{.State.Running}}' n8code-display 2>/dev/null); then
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
  N8CODE_ENGINE_DIR="$ENGINE_DIR" N8CODE_UI_EVENTS="${N8CODE_UI_EVENTS:-}" N8CODE_LOG_FILE="${N8CODE_LOG_FILE:-}" \
    bash "$control" ensure
}

if declare -F n8code_ui_detail >/dev/null 2>&1; then
  n8code_ui_detail "Preparing host relay agent"
fi
ensure_relay || log "warning: host relay agent container is unavailable"

if feature_enabled display; then
  if declare -F n8code_ui_detail >/dev/null 2>&1; then
    n8code_ui_detail "Preparing shared desktop container"
  fi
  ensure_display || log "warning: shared display container is unavailable"
else
  remove_container n8code-display
fi

if feature_enabled android; then
  if declare -F n8code_ui_detail >/dev/null 2>&1; then
    n8code_ui_detail "Preparing shared Android container"
  fi
  ensure_android || log "warning: shared Redroid Android container is unavailable"
else
  remove_container n8code-android
  remove_container n8code-android-device
fi

if feature_enabled sites; then
  if declare -F n8code_ui_detail >/dev/null 2>&1; then
    n8code_ui_detail "Preparing Sites runtime and edge router"
  fi
  sites_script="$ENGINE_DIR/scripts/n8code-sites.sh"
  if [ -f "$sites_script" ]; then
    N8CODE_ENGINE_DIR="$ENGINE_DIR" \
      N8CODE_SITE_EDGE_PORT="${N8CODE_SITE_EDGE_PORT:-8090}" \
      N8CODE_EDGE_MODE="${N8CODE_EDGE_MODE:-auto}" \
      N8CODE_EDGE_CONTAINER="${N8CODE_EDGE_CONTAINER:-n8code-edge}" \
      bash "$sites_script" ensure || log "warning: Sites runtime could not be prepared; check Docker"
  else
    log "warning: scripts/n8code-sites.sh is missing; Sites stays disabled"
  fi
else
  sites_script="$ENGINE_DIR/scripts/n8code-sites.sh"
  if [ -f "$sites_script" ]; then
    N8CODE_ENGINE_DIR="$ENGINE_DIR" \
      N8CODE_EDGE_CONTAINER="${N8CODE_EDGE_CONTAINER:-n8code-edge}" \
      bash "$sites_script" disable || true
  fi
  remove_container n8code-edge
  rm -f /etc/n8code/sites.env
fi

# Reclaim disk left behind by image builds and updates: replaced
# dev-workspace/site/relay/display images become dangling and BuildKit cache
# grows with every rebuild. Prune only unreferenced images and build cache;
# never prune containers or volumes so stopped workspaces, snapshots and site
# rollback containers stay intact.
prune_unused_docker_data() {
  local output
  output="$(docker image prune -f 2>/dev/null | tail -n 1 || true)"
  if [ -n "$output" ]; then
    log "Docker image cleanup: ${output}"
  fi
  output="$(docker builder prune -f 2>/dev/null | tail -n 1 || true)"
  if [ -n "$output" ]; then
    log "Docker build cache cleanup: ${output}"
  fi
}
prune_unused_docker_data

log "shared n8code features ready (${FEATURES:-none})"
