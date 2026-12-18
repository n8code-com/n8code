#!/usr/bin/env bash
# Manage the n8code Redroid Android stack on a Docker workspace host.
#
# Containers (server-level, created by n8code install/update):
#   n8code-android-device  privileged redroid/redroid:<version>.0.0-latest
#   n8code-android         host-built KasmVNC + scrcpy + adb viewer/controller
#
# Commands:
#   ensure [version]         Create/start the device and viewer (default: the
#                            existing device label or version 15)
#   set-version <version>    Pull + recreate the device with another Android
#                            tag (11-15); device data is wiped
#   display <W> <H> <DPI>    Apply wm size/density and recreate the viewer
#                            with matching X/scrcpy dimensions
#   display reset            Reset wm size/density and viewer to 720x1280
#   rotate                   Swap the current display orientation
#   factory-reset [version]  Recreate the device container (wipes Android data)
#   status                   Print JSON status
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="${N8CODE_ENGINE_DIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"

DEVICE_CONTAINER="${N8CODE_ANDROID_DEVICE_CONTAINER:-n8code-android-device}"
VIEWER_CONTAINER="${N8CODE_ANDROID_CONTAINER:-n8code-android}"
NETWORK="${N8CODE_ANDROID_NETWORK:-n8code-android-net}"
VIEWER_IMAGE="${N8CODE_ANDROID_IMAGE:-n8code/android:latest}"
VIEWER_PORT="${N8CODE_ANDROID_VIEWER_PORT:-6082}"
CONFIG_VERSION="${N8CODE_ANDROID_CONFIG_VERSION:-3}"
ANDROID_TARGET="${N8CODE_ANDROID_TARGET:-n8code-android-device:5555}"
DEFAULT_VERSION="${N8CODE_ANDROID_VERSION:-15}"

DEFAULT_WIDTH=720
DEFAULT_HEIGHT=1280
DEFAULT_DPI=320

log() { printf '[n8code-android] %s\n' "$*" >&2; }

valid_version() {
  case "${1:-}" in
    11|12|13|14|15) return 0 ;;
    *) return 1 ;;
  esac
}

valid_dimensions() {
  local value="${1:-}"
  case "$value" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$value" -ge 100 ] && [ "$value" -le 4096 ]
}

redroid_image() {
  printf 'redroid/redroid:%s.0.0-latest' "$1"
}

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

container_running() {
  docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null | grep -qx true
}

ensure_network() {
  docker network inspect "$NETWORK" >/dev/null 2>&1 || docker network create "$NETWORK" >/dev/null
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

ensure_viewer_image() {
  local dir="${ENGINE_DIR}/workspace/android" fp current mirror
  local build_args=()
  if [ ! -f "${dir}/Dockerfile" ]; then
    log "missing ${dir}/Dockerfile; cannot build the Android viewer"
    return 1
  fi
  fp="$(fingerprint_dir "$dir")"
  current="$(docker image inspect -f '{{ index .Config.Labels "n8code.sources" }}' "$VIEWER_IMAGE" 2>/dev/null || true)"
  if [ "$current" = "$fp" ]; then
    return 0
  fi
  mirror="$(apt_mirror_url)"
  if [ -n "$mirror" ]; then
    build_args=(--build-arg "APT_MIRROR=$mirror")
  fi
  log "building ${VIEWER_IMAGE} from workspace/android"
  if ! docker build "${build_args[@]}" --label "n8code.sources=${fp}" -t "$VIEWER_IMAGE" "$dir" >/tmp/n8code-android-image-build.log 2>&1; then
    tail -n 30 /tmp/n8code-android-image-build.log >&2 || true
    log "Android viewer image build failed"
    return 1
  fi
}

device_version_label() {
  docker inspect -f '{{ index .Config.Labels "n8code.android-version" }}' "$DEVICE_CONTAINER" 2>/dev/null | tr -d '\r'
}

viewer_env_value() {
  local name="$1"
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$VIEWER_CONTAINER" 2>/dev/null |
    awk -F= -v key="$name" '$1 == key { print substr($0, length(key) + 2); exit }'
}

wait_viewer_http() {
  local attempt
  for attempt in $(seq 1 90); do
    if curl -sf -m 1 -o /dev/null "http://127.0.0.1:${VIEWER_PORT}/"; then
      return 0
    fi
    sleep 0.5
  done
  log "Android viewer HTTP did not become ready on 127.0.0.1:${VIEWER_PORT}"
  return 1
}

wait_device_online() {
  local timeout="${1:-90}" deadline
  deadline=$((SECONDS + timeout))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if docker exec "$VIEWER_CONTAINER" adb devices 2>/dev/null |
      tr -d '\r' | awk -F'\t' -v target="$ANDROID_TARGET" '$1 == target && $2 == "device" { found = 1 } END { exit !found }'; then
      return 0
    fi
    docker exec "$VIEWER_CONTAINER" adb connect "$ANDROID_TARGET" >/dev/null 2>&1 || true
    sleep 2
  done
  log "Android device ${ANDROID_TARGET} did not come online"
  return 1
}

wait_device_boot() {
  local timeout="${1:-120}" deadline boot
  deadline=$((SECONDS + timeout))
  while [ "$SECONDS" -lt "$deadline" ]; do
    boot="$(docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
    if [ "$boot" = "1" ]; then
      return 0
    fi
    sleep 2
  done
  log "Android device ${ANDROID_TARGET} did not finish booting"
  return 1
}

ensure_device() {
  local version="${1:-}" image cur_ver cur_cfg cur_img recreate=0
  if [ -z "$version" ]; then
    version="$(device_version_label)"
    valid_version "$version" || version="$DEFAULT_VERSION"
  fi
  if ! valid_version "$version"; then
    log "unsupported Android version '${version}' (expected 11-15)"
    return 2
  fi
  image="$(redroid_image "$version")"
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    log "pulling ${image} (about 0.8 GB compressed; this can take a few minutes)"
    if ! docker pull "$image" >/dev/null; then
      log "could not pull ${image}"
      return 1
    fi
  fi
  if docker inspect "$DEVICE_CONTAINER" >/dev/null 2>&1; then
    cur_ver="$(device_version_label)"
    cur_cfg="$(docker inspect -f '{{ index .Config.Labels "n8code.config-version" }}' "$DEVICE_CONTAINER" 2>/dev/null || true)"
    cur_img="$(docker inspect -f '{{.Config.Image}}' "$DEVICE_CONTAINER" 2>/dev/null || true)"
    if [ "$cur_ver" != "$version" ] || [ "$cur_cfg" != "$CONFIG_VERSION" ] || [ "$cur_img" != "$image" ]; then
      recreate=1
    fi
  else
    recreate=1
  fi
  if [ "$recreate" = "1" ]; then
    if docker inspect "$DEVICE_CONTAINER" >/dev/null 2>&1; then
      log "recreating Android device container for Android ${version}"
      docker rm -f "$DEVICE_CONTAINER" >/dev/null 2>&1 || true
    else
      log "creating Android device container for Android ${version}"
    fi
    local -a cmdline=(
      androidboot.use_redroid=1
      androidboot.redroid_gpu_mode=guest
      "androidboot.redroid_width=${DEFAULT_WIDTH}"
      "androidboot.redroid_height=${DEFAULT_HEIGHT}"
      "androidboot.redroid_dpi=${DEFAULT_DPI}"
    )
    # ashmem was removed from mainline kernels >= 5.18; Redroid then uses memfd.
    if ! grep -qw ashmem /proc/misc 2>/dev/null; then
      cmdline+=(androidboot.use_memfd=1)
    fi
    if ! docker run -d --name "$DEVICE_CONTAINER" --restart unless-stopped --privileged \
      --network "$NETWORK" \
      --label "n8code.android-version=${version}" \
      --label "n8code.config-version=${CONFIG_VERSION}" \
      "$image" "${cmdline[@]}" >/dev/null; then
      log "could not start ${DEVICE_CONTAINER}"
      return 1
    fi
  elif ! container_running "$DEVICE_CONTAINER"; then
    log "starting Android device container (Android ${version})"
    docker start "$DEVICE_CONTAINER" >/dev/null || {
      log "could not start ${DEVICE_CONTAINER}"
      return 1
    }
  fi
}

ensure_viewer() {
  local width="${1:-}" height="${2:-}" recreate=1 cur_cfg cur_id image_id cur_w cur_h
  if [ -z "$width" ] || [ -z "$height" ]; then
    width="${width:-$(viewer_env_value N8CODE_ANDROID_WIDTH)}"
    height="${height:-$(viewer_env_value N8CODE_ANDROID_HEIGHT)}"
  fi
  valid_dimensions "$width" || width="$DEFAULT_WIDTH"
  valid_dimensions "$height" || height="$DEFAULT_HEIGHT"
  ensure_viewer_image || return 1
  if docker inspect "$VIEWER_CONTAINER" >/dev/null 2>&1; then
    cur_cfg="$(docker inspect -f '{{ index .Config.Labels "n8code.config-version" }}' "$VIEWER_CONTAINER" 2>/dev/null || true)"
    cur_id="$(docker inspect -f '{{.Image}}' "$VIEWER_CONTAINER" 2>/dev/null || true)"
    image_id="$(docker image inspect -f '{{.Id}}' "$VIEWER_IMAGE" 2>/dev/null || true)"
    cur_w="$(viewer_env_value N8CODE_ANDROID_WIDTH)"
    cur_h="$(viewer_env_value N8CODE_ANDROID_HEIGHT)"
    if [ "$cur_cfg" = "$CONFIG_VERSION" ] && [ -n "$cur_id" ] && [ "$cur_id" = "$image_id" ] &&
      [ "$cur_w" = "$width" ] && [ "$cur_h" = "$height" ]; then
      recreate=0
    fi
  fi
  if [ "$recreate" = "1" ]; then
    if docker inspect "$VIEWER_CONTAINER" >/dev/null 2>&1; then
      log "recreating Android viewer container (${width}x${height})"
      docker rm -f "$VIEWER_CONTAINER" >/dev/null 2>&1 || true
    else
      log "creating Android viewer container (${width}x${height})"
    fi
    if ! docker run -d --name "$VIEWER_CONTAINER" --restart unless-stopped \
      --network "$NETWORK" \
      --label "n8code.config-version=${CONFIG_VERSION}" \
      --env "N8CODE_ANDROID_TARGET=${ANDROID_TARGET}" \
      --env "N8CODE_ANDROID_WIDTH=${width}" \
      --env "N8CODE_ANDROID_HEIGHT=${height}" \
      -p "127.0.0.1:${VIEWER_PORT}:6082" \
      "$VIEWER_IMAGE" >/dev/null; then
      log "could not start ${VIEWER_CONTAINER}"
      return 1
    fi
  elif ! container_running "$VIEWER_CONTAINER"; then
    log "starting Android viewer container"
    docker start "$VIEWER_CONTAINER" >/dev/null || {
      log "could not start ${VIEWER_CONTAINER}"
      return 1
    }
  fi
  wait_viewer_http
}

require_binderfs() {
  if ! grep -qw binder /proc/filesystems 2>/dev/null; then
    log "binder kernel support is missing; run the installer or scripts/n8code-android-binder.sh as root"
    return 1
  fi
  if [ ! -e /dev/binderfs/binder ]; then
    log "/dev/binderfs is not mounted; run scripts/n8code-android-binder.sh as root"
    return 1
  fi
}

parse_wm_size() {
  local raw="$1" override physical
  physical="$(printf '%s\n' "$raw" | awk '/^Physical size:/ { print $3; exit }')"
  override="$(printf '%s\n' "$raw" | awk '/^Override size:/ { print $3; exit }')"
  printf '%s' "${override:-$physical}"
}

parse_wm_density() {
  local raw="$1" override physical
  physical="$(printf '%s\n' "$raw" | awk '/^Physical density:/ { print $3; exit }')"
  override="$(printf '%s\n' "$raw" | awk '/^Override density:/ { print $3; exit }')"
  printf '%s' "${override:-$physical}"
}

apply_display() {
  local width="$1" height="$2" density="$3"
  wait_device_online 90 || return 1
  wait_device_boot 120 || return 1
  docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell wm size "${width}x${height}" >/dev/null 2>&1 || {
    log "could not set Android display size ${width}x${height}"
    return 1
  }
  docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell wm density "$density" >/dev/null 2>&1 || {
    log "could not set Android display density ${density}"
    return 1
  }
  ensure_viewer "$width" "$height" || return 1
}

reset_display() {
  wait_device_online 90 || return 1
  wait_device_boot 120 || return 1
  docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell wm size reset >/dev/null 2>&1 || true
  docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell wm density reset >/dev/null 2>&1 || true
  ensure_viewer "$DEFAULT_WIDTH" "$DEFAULT_HEIGHT" || return 1
}

cmd_ensure() {
  local version="${1:-}" current_version
  require_binderfs || return 1
  docker info >/dev/null 2>&1 || {
    log "Docker is not available"
    return 1
  }
  ensure_network || return 1
  ensure_viewer_image || return 1
  ensure_device "$version" || return 1
  ensure_viewer || return 1
  current_version="$(device_version_label)"
  log "Android ${current_version:-$DEFAULT_VERSION} ready (device ${DEVICE_CONTAINER}, viewer ${VIEWER_CONTAINER}:${VIEWER_PORT})"
}

cmd_set_version() {
  local version="${1:-}"
  valid_version "$version" || {
    log "usage: n8code-android set-version <11-15>"
    return 2
  }
  require_binderfs || return 1
  docker info >/dev/null 2>&1 || return 1
  ensure_network || return 1
  ensure_viewer_image || return 1
  ensure_device "$version" || return 1
  # The device was recreated; restart the viewer so adb/scrcpy reconnect to
  # the fresh device and return to the portrait default display.
  docker rm -f "$VIEWER_CONTAINER" >/dev/null 2>&1 || true
  ensure_viewer "$DEFAULT_WIDTH" "$DEFAULT_HEIGHT" || return 1
  log "Android ${version} is active; device data was reset"
}

cmd_display() {
  local first="${1:-}"
  require_binderfs || return 1
  ensure_network || return 1
  ensure_viewer_image || return 1
  ensure_device || return 1
  ensure_viewer || return 1
  if [ "$first" = "reset" ]; then
    reset_display || return 1
    printf 'display reset to %sx%s@%s\n' "$DEFAULT_WIDTH" "$DEFAULT_HEIGHT" "$DEFAULT_DPI"
    return 0
  fi
  local width="${1:-}" height="${2:-}" density="${3:-}"
  if ! valid_dimensions "$width" || ! valid_dimensions "$height" || ! valid_dimensions "$density"; then
    log "usage: n8code-android display <width> <height> <density> | display reset"
    return 2
  fi
  apply_display "$width" "$height" "$density" || return 1
  printf 'display set to %sx%s@%s\n' "$width" "$height" "$density"
}

cmd_rotate() {
  require_binderfs || return 1
  ensure_network || return 1
  ensure_viewer_image || return 1
  ensure_device || return 1
  ensure_viewer || return 1
  wait_device_online 90 || return 1
  wait_device_boot 120 || return 1
  local size_raw density_raw size density width height
  size_raw="$(docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell wm size 2>/dev/null | tr -d '\r' || true)"
  density_raw="$(docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell wm density 2>/dev/null | tr -d '\r' || true)"
  size="$(parse_wm_size "$size_raw")"
  density="$(parse_wm_density "$density_raw")"
  case "$size" in
    *x*) ;;
    *) log "could not read current display size"; return 1 ;;
  esac
  width="${size%x*}"
  height="${size#*x}"
  valid_dimensions "$width" && valid_dimensions "$height" || {
    log "unexpected current display size ${size}"
    return 1
  }
  valid_dimensions "$density" || density="$DEFAULT_DPI"
  apply_display "$height" "$width" "$density" || return 1
  printf 'display set to %sx%s@%s\n' "$height" "$width" "$density"
}

cmd_factory_reset() {
  local version="${1:-}"
  if [ -z "$version" ]; then
    version="$(device_version_label)"
    valid_version "$version" || version="$DEFAULT_VERSION"
  fi
  valid_version "$version" || {
    log "usage: n8code-android factory-reset [11-15]"
    return 2
  }
  require_binderfs || return 1
  ensure_network || return 1
  ensure_viewer_image || return 1
  docker rm -f "$DEVICE_CONTAINER" >/dev/null 2>&1 || true
  ensure_device "$version" || return 1
  docker rm -f "$VIEWER_CONTAINER" >/dev/null 2>&1 || true
  ensure_viewer "$DEFAULT_WIDTH" "$DEFAULT_HEIGHT" || return 1
  log "Android ${version} factory reset complete; device data was wiped"
}

cmd_status() {
  local version running=false booted=false serial="null" size="" density="" width=0 height=0
  local size_raw density_raw devices boot
  version="$(device_version_label)"
  valid_version "$version" || version="$DEFAULT_VERSION"
  if container_running "$VIEWER_CONTAINER"; then
    # Status polls must return immediately while the device is booting; the
    # panel polls every few seconds and waits for boot_completed on its own.
    devices="$(docker exec "$VIEWER_CONTAINER" adb devices 2>/dev/null | tr -d '\r' || true)"
    if printf '%s\n' "$devices" | awk -F'\t' -v target="$ANDROID_TARGET" '$1 == target && $2 == "device" { found = 1 } END { exit !found }'; then
      running=true
      serial="\"${ANDROID_TARGET}\""
      boot="$(docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
      [ "$boot" = "1" ] && booted=true
      size_raw="$(docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell wm size 2>/dev/null | tr -d '\r' || true)"
      density_raw="$(docker exec "$VIEWER_CONTAINER" adb -s "$ANDROID_TARGET" shell wm density 2>/dev/null | tr -d '\r' || true)"
      size="$(parse_wm_size "$size_raw")"
      density="$(parse_wm_density "$density_raw")"
      if [ -n "$size" ]; then
        width="${size%x*}"
        height="${size#*x}"
      fi
    fi
  fi
  printf '{"engine":"redroid","version":"%s","running":%s,"booted":%s,"serial":%s,"display":{"width":%s,"height":%s,"density":%s}}\n' \
    "$version" "$running" "$booted" "$serial" "${width:-0}" "${height:-0}" "${density:-0}"
}

command="${1:-ensure}"
shift || true
case "$command" in
  ensure) cmd_ensure "$@" ;;
  set-version|version) cmd_set_version "$@" ;;
  display) cmd_display "$@" ;;
  rotate) cmd_rotate "$@" ;;
  factory-reset) cmd_factory_reset "$@" ;;
  status) cmd_status "$@" ;;
  *)
    cat >&2 <<'USAGE'
usage: n8code-android ensure [version]
       n8code-android set-version <11-15>
       n8code-android display <width> <height> <density> | display reset
       n8code-android rotate
       n8code-android factory-reset [11-15]
       n8code-android status
USAGE
    exit 2
    ;;
esac
