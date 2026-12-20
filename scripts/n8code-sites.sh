#!/usr/bin/env bash
# Docker Sites runtime on a workspace host.
#
# `ensure` builds the shared n8code/site image from the public engine sources
# (official upstream packages, never a prebuilt blob) and starts the per-host
# n8code-edge container (Caddy + edge router) on the n8code-sites Docker
# network. Per-site containers are created by the control plane from the same
# image on that network. `disable` removes the edge container.
#
# Usage: n8code-sites.sh ensure|disable
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/n8code-ui.sh" ]; then
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/n8code-ui.sh"
fi

log() { printf '[n8code-sites] %s\n' "$*" >&2; }

ENGINE_DIR="${N8CODE_ENGINE_DIR:-/opt/n8code/core/current}"
SITE_IMAGE="${N8CODE_SITE_IMAGE:-n8code/site:latest}"
EDGE_CONTAINER="${N8CODE_EDGE_CONTAINER:-n8code-edge}"
EDGE_MODE="${N8CODE_EDGE_MODE:-auto}"
SITE_EDGE_PORT="${N8CODE_SITE_EDGE_PORT:-8090}"
SITE_EDGE_BIND="${N8CODE_SITE_EDGE_BIND:-0.0.0.0}"
SITE_NETWORK="${N8CODE_SITE_NETWORK:-n8code-sites}"
EDGE_CONFIG_VOLUME="${N8CODE_EDGE_CONFIG_VOLUME:-n8code-edge-config}"
MIRROR_HELPER="$ENGINE_DIR/scripts/n8code-mirrors.sh"

action="${1:-ensure}"

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  log "Docker runtime is not available; skipping Sites"
  exit 0
fi

write_sites_env() {
  local mode="$1"
  install -d -m 0755 /etc/n8code
  local tmp
  tmp="$(mktemp /etc/n8code/sites.env.XXXXXX)"
  {
    printf 'N8CODE_EDGE_MODE=%s\n' "$mode"
    printf 'N8CODE_SITE_EDGE_PORT=%s\n' "$SITE_EDGE_PORT"
    printf 'N8CODE_EDGE_CONTAINER=%s\n' "$EDGE_CONTAINER"
    printf 'N8CODE_SITE_IMAGE=%s\n' "$SITE_IMAGE"
  } >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" /etc/n8code/sites.env
}

if [ "$action" = "disable" ]; then
  if docker inspect "$EDGE_CONTAINER" >/dev/null 2>&1; then
    log "removing disabled edge container ${EDGE_CONTAINER}"
    docker rm -f "$EDGE_CONTAINER" >/dev/null 2>&1 || true
  fi
  write_sites_env off
  exit 0
fi

if [ "$action" != "ensure" ]; then
  echo "usage: n8code-sites.sh ensure|disable" >&2
  exit 2
fi

# Hosts upgraded from the Incus Sites layout still run a legacy Incus
# n8code-edge container that owns 172.17.0.1:8090 (blocking the Docker edge)
# and a control-plane proxy device pointing at its old container IP. Remove
# the legacy edge and point that proxy at the Docker edge on the host.
migrate_legacy_incus_edge() {
  command -v incus >/dev/null 2>&1 || return 0
  local role
  role="$(incus config get "$EDGE_CONTAINER" user.n8code.role 2>/dev/null || true)"
  [ "$role" = "edge" ] || return 0
  log "removing legacy Incus edge container ${EDGE_CONTAINER}"
  if ! incus delete --force "$EDGE_CONTAINER" >/dev/null 2>&1; then
    incus stop --force "$EDGE_CONTAINER" >/dev/null 2>&1 || true
    incus delete --force "$EDGE_CONTAINER" >/dev/null 2>&1 ||
      log "warning: could not remove legacy Incus edge ${EDGE_CONTAINER}"
  fi
  local instance device="n8code-sites" type connect target="tcp:172.17.0.1:${SITE_EDGE_PORT}"
  while IFS= read -r instance; do
    [ -n "$instance" ] || continue
    type="$(incus config device get "$instance" "$device" type 2>/dev/null || true)"
    [ "$type" = "proxy" ] || continue
    connect="$(incus config device get "$instance" "$device" connect 2>/dev/null || true)"
    case "$connect" in
      ""|"$target") ;;
      *":8080"|*":${SITE_EDGE_PORT}")
        log "retargeting Incus proxy ${instance}/${device} (${connect} -> ${target})"
        incus config device set "$instance" "$device" connect="$target" >/dev/null 2>&1 ||
          log "warning: could not retarget Incus proxy ${instance}/${device}"
        ;;
    esac
  done < <(incus list --format csv -c n 2>/dev/null | cut -d, -f1 || true)
}

site_image_fingerprint() {
  local root="$ENGINE_DIR/workspace"
  (
    cd "$root" || exit 1
    local file
    for file in \
      site/Dockerfile site/init.sh site/server.mjs \
      edge/router.mjs edge/Caddyfile; do
      [ -f "$file" ] || continue
      printf '%s\n' "$file"
      cat "$file"
      printf '\n'
    done
  ) | sha256sum | cut -c1-16
}

FP="$(site_image_fingerprint)"
MIRROR=""
if [ -f "$MIRROR_HELPER" ]; then
  MIRROR="$(bash "$MIRROR_HELPER" get apt 2>/dev/null || true)"
fi
BUILD_ARGS=()
case "$MIRROR" in
  http://*|https://*) BUILD_ARGS=(--build-arg "APT_MIRROR=$MIRROR") ;;
esac

CURRENT_LABEL="$(docker image inspect -f '{{ index .Config.Labels "n8code.sources" }}' "$SITE_IMAGE" 2>/dev/null || true)"
if [ "$CURRENT_LABEL" != "$FP" ]; then
  if [ ! -f "$ENGINE_DIR/workspace/site/Dockerfile" ]; then
    log "warning: workspace/site/Dockerfile is missing; cannot build ${SITE_IMAGE}"
    exit 1
  fi
  log "building ${SITE_IMAGE} from workspace/site/Dockerfile"
  if declare -F n8code_quiet >/dev/null 2>&1; then
    if ! n8code_quiet "Building Sites runtime image" docker build "${BUILD_ARGS[@]}" \
      -f "$ENGINE_DIR/workspace/site/Dockerfile" \
      --label "n8code.sources=${FP}" -t "$SITE_IMAGE" "$ENGINE_DIR/workspace"; then
      tail -n 30 "${N8CODE_LOG_FILE:-/tmp/n8code-sites-build.log}" >&2 || true
      log "warning: Sites image build failed"
      exit 1
    fi
  else
    if ! docker build "${BUILD_ARGS[@]}" -f "$ENGINE_DIR/workspace/site/Dockerfile" \
      --label "n8code.sources=${FP}" -t "$SITE_IMAGE" "$ENGINE_DIR/workspace" \
      >/tmp/n8code-sites-build.log 2>&1; then
      tail -n 30 /tmp/n8code-sites-build.log >&2 || true
      log "warning: Sites image build failed"
      exit 1
    fi
  fi
fi

docker network inspect "$SITE_NETWORK" >/dev/null 2>&1 \
  || docker network create --label n8code.role=sites "$SITE_NETWORK" >/dev/null
docker volume inspect "$EDGE_CONFIG_VOLUME" >/dev/null 2>&1 \
  || docker volume create "$EDGE_CONFIG_VOLUME" >/dev/null

port_free() {
  ! grep -q . < <(ss -ltnH "sport = :$1" 2>/dev/null)
}

MODE="$EDGE_MODE"
if [ "$MODE" = "auto" ]; then
  if port_free 80 && port_free 443; then
    MODE="direct"
  else
    MODE="shared"
  fi
fi
case "$MODE" in
  direct|shared) ;;
  *) log "warning: invalid edge mode '${MODE}'; disabling Sites edge"; MODE="off" ;;
esac

if [ "$MODE" = "off" ]; then
  docker rm -f "$EDGE_CONTAINER" >/dev/null 2>&1 || true
  write_sites_env off
  log "Sites edge disabled (--edge-mode off)"
  exit 0
fi

DESIRED_VERSION="${FP}-${MODE}"
INFO="$(docker inspect -f '{{ index .Config.Labels "n8code.config-version" }} {{.Image}} {{.State.Running}}' "$EDGE_CONTAINER" 2>/dev/null || true)"
NEED_CREATE=1
if [ -n "$INFO" ]; then
  OLD_VERSION="$(printf '%s' "$INFO" | cut -d' ' -f1)"
  OLD_IMAGE_ID="$(printf '%s' "$INFO" | cut -d' ' -f2)"
  NEW_IMAGE_ID="$(docker image inspect -f '{{.Id}}' "$SITE_IMAGE" 2>/dev/null || true)"
  RUNNING="$(printf '%s' "$INFO" | cut -d' ' -f3)"
  if [ "$OLD_VERSION" = "$DESIRED_VERSION" ] && [ "$OLD_IMAGE_ID" = "$NEW_IMAGE_ID" ]; then
    NEED_CREATE=0
    if [ "$RUNNING" != "true" ]; then
      docker start "$EDGE_CONTAINER" >/dev/null
    fi
  fi
fi

if [ "$NEED_CREATE" = "1" ]; then
  migrate_legacy_incus_edge
  # Routes live on the n8code-edge-config volume so they survive recreation.
  if docker inspect "$EDGE_CONTAINER" >/dev/null 2>&1; then
    log "recreating ${EDGE_CONTAINER} (${MODE} mode)"
    docker rm -f "$EDGE_CONTAINER" >/dev/null
  else
    log "creating ${EDGE_CONTAINER} (${MODE} mode)"
  fi
  RUN_ARGS=(
    -d
    --name "$EDGE_CONTAINER"
    --restart unless-stopped
    --network "$SITE_NETWORK"
    --label "n8code.config-version=${DESIRED_VERSION}"
    --label "n8code.role=edge"
    -v "${EDGE_CONFIG_VOLUME}:/etc/n8code"
    --env "N8CODE_ROLE=edge"
    --env "N8CODE_EDGE_HOST=0.0.0.0"
  )
  if [ "$MODE" = "direct" ]; then
    RUN_ARGS+=(
      -p 80:80
      -p 443:443
      -p 443:443/udp
      --env "N8CODE_EDGE_TLS=1"
    )
  else
    RUN_ARGS+=(
      -p "${SITE_EDGE_BIND}:${SITE_EDGE_PORT}:8080"
      --env "N8CODE_EDGE_TLS=0"
    )
  fi
  if declare -F n8code_quiet >/dev/null 2>&1; then
    n8code_quiet "Starting Sites edge (${MODE})" docker run "${RUN_ARGS[@]}" "$SITE_IMAGE" >/dev/null || {
      log "warning: could not start ${EDGE_CONTAINER}"
      exit 1
    }
  else
    docker run "${RUN_ARGS[@]}" "$SITE_IMAGE" >/dev/null || {
      log "warning: could not start ${EDGE_CONTAINER}"
      exit 1
    }
  fi
fi

write_sites_env "$MODE"
if [ "$MODE" = "direct" ]; then
  log "${EDGE_CONTAINER} owns host 80/443 (direct mode)"
else
  log "${EDGE_CONTAINER} listens on ${SITE_EDGE_BIND}:${SITE_EDGE_PORT} (shared mode)"
fi
