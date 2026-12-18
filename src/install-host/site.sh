# ---------------------------------------------------------------------------
# Site runtime image, profile and per-host edge router
# ---------------------------------------------------------------------------
# The site runtime is built here too, from the same public checkout and its own
# upstream packages. Nothing is downloaded as a prepared image.
if [ "$EDGE_MODE" = "off" ]; then
  log "Site runtime disabled (--edge-mode off)"
elif incus image alias list --format csv | cut -d, -f1 | grep -qx "$SITE_IMAGE_NAME"; then
  log "Site image ${SITE_IMAGE_NAME} is already built"
else
  if [ -x "$ENGINE_DIR/scripts/site-image-bake.sh" ]; then
    log "Building the site runtime image from source"
    N8CODE_SITE_IMAGE="$SITE_IMAGE_NAME" \
      bash "$ENGINE_DIR/scripts/site-image-bake.sh" >&2 \
      || warn "Site image build failed; site hosting stays disabled on this host"
  else
    warn "site-image-bake.sh is missing; site hosting stays disabled on this host"
  fi
fi
if incus image alias list --format csv | cut -d, -f1 | grep -qx "$SITE_IMAGE_NAME"; then
  SITE_IMAGE_AVAILABLE=1
  ACTUAL_SITE_FP="$(incus image list "$SITE_IMAGE_NAME" --format json | jq -r '.[0].fingerprint // empty')"
  [ -n "$ACTUAL_SITE_FP" ] && SITE_IMAGE_FINGERPRINT="$ACTUAL_SITE_FP"
  log "Site runtime image ${SITE_IMAGE_NAME} ready (${SITE_IMAGE_FINGERPRINT:0:12})"

  if ! incus profile show "$SITE_PROFILE" >/dev/null 2>&1; then
    incus profile create "$SITE_PROFILE"
  fi
  # Site containers and the edge router are unprivileged. They do not need
  # Docker, KVM, CRIU or the workspace profile. The control plane may override
  # CPU/RAM per site container, but the default keeps a static site small.
  incus profile set "$SITE_PROFILE" limits.cpu=1
  incus profile set "$SITE_PROFILE" limits.memory=256MiB
  incus profile set "$SITE_PROFILE" security.nesting=false
  incus profile set "$SITE_PROFILE" security.privileged=false
  if incus profile device get "$SITE_PROFILE" root pool >/dev/null 2>&1; then
    incus profile device set "$SITE_PROFILE" root pool="$POOL_NAME"
    incus profile device set "$SITE_PROFILE" root size=2GB
  else
    incus profile device add "$SITE_PROFILE" root disk path=/ pool="$POOL_NAME" size=2GB
  fi
  if incus profile device get "$SITE_PROFILE" eth0 network >/dev/null 2>&1; then
    incus profile device set "$SITE_PROFILE" eth0 network=incusbr0
  else
    incus profile device add "$SITE_PROFILE" eth0 nic network=incusbr0 name=eth0
  fi

  if [ "$EDGE_MODE" = "auto" ]; then
    if ss -ltnH 'sport = :80' 2>/dev/null | grep -q . \
      || ss -ltnH 'sport = :443' 2>/dev/null | grep -q .; then
      EDGE_MODE="shared"
    else
      EDGE_MODE="direct"
    fi
  fi
  case "$EDGE_MODE" in
    direct|shared|off) ;;
    *) die "Invalid --edge-mode '${EDGE_MODE}' (use auto, direct, shared or off)" ;;
  esac
  EDGE_MODE_ACTUAL="$EDGE_MODE"

  if [ "$EDGE_MODE" = "off" ]; then
    log "Edge router disabled by --edge-mode off"
  else
    EDGE_EXISTED=0
    if incus info "$EDGE_CONTAINER" >/dev/null 2>&1; then
      EDGE_EXISTED=1
      EXISTING_EDGE_FP="$(incus config get "$EDGE_CONTAINER" user.n8code.site_image_fingerprint 2>/dev/null || true)"
      if [ -n "$SITE_IMAGE_FINGERPRINT" ] && [ -n "$EXISTING_EDGE_FP" ] && [ "$EXISTING_EDGE_FP" != "$SITE_IMAGE_FINGERPRINT" ]; then
        log "Recreating ${EDGE_CONTAINER} for site image ${SITE_IMAGE_FINGERPRINT:0:12}"
        EDGE_ROUTES_TMP="$(mktemp "${TMPDIR:-/tmp}/n8code-edge-routes.XXXXXX")"
        incus file pull "$EDGE_CONTAINER/etc/n8code/routes.json" "$EDGE_ROUTES_TMP" >/dev/null 2>&1 \
          || { rm -f "$EDGE_ROUTES_TMP"; EDGE_ROUTES_TMP=""; }
        incus stop "$EDGE_CONTAINER" >/dev/null 2>&1 || true
        incus delete --force "$EDGE_CONTAINER" >/dev/null 2>&1 || true
        EDGE_EXISTED=0
      fi
    fi

    if [ "$EDGE_EXISTED" = "0" ]; then
      log "Creating ${EDGE_CONTAINER} from ${SITE_IMAGE_NAME} (${EDGE_MODE} mode)"
      create_instance_from_image "$SITE_IMAGE_NAME" "$EDGE_CONTAINER" "$SITE_PROFILE" \
        || die "Could not create ${EDGE_CONTAINER}"
      # The create helper returns as soon as the instance exists, but Incus can
      # still be committing the create operation. Wait before touching config
      # or starting it, otherwise the first call fails with "Instance is busy".
      for _ in $(seq 1 60); do
        incus config show "$EDGE_CONTAINER" >/dev/null 2>&1 && break
        sleep 2
      done
      for _ in $(seq 1 20); do
        incus config set "$EDGE_CONTAINER" boot.autostart=true >/dev/null 2>&1 && break
        sleep 1
      done
      incus config get "$EDGE_CONTAINER" boot.autostart 2>/dev/null | grep -qx true \
        || warn "Could not mark ${EDGE_CONTAINER} for autostart"
      incus config set "$EDGE_CONTAINER" user.n8code.role=edge >/dev/null 2>&1 || true
      incus config set "$EDGE_CONTAINER" user.n8code.site_image_fingerprint "$SITE_IMAGE_FINGERPRINT" >/dev/null 2>&1 || true
    fi

    for _ in $(seq 1 60); do
      if incus start "$EDGE_CONTAINER" >/dev/null 2>&1; then break; fi
      sleep 2
    done
    # Wait until the container is reachable before running systemd commands;
    # right after creation Incus can accept start but not exec for a few seconds.
    for _ in $(seq 1 60); do
      if incus exec "$EDGE_CONTAINER" -- true >/dev/null 2>&1; then break; fi
      sleep 1
    done
    timeout 30 incus exec "$EDGE_CONTAINER" -- systemctl is-system-running --wait >/dev/null 2>&1 || true
    if [ -n "${EDGE_ROUTES_TMP:-}" ] && [ -s "$EDGE_ROUTES_TMP" ]; then
      incus file push "$EDGE_ROUTES_TMP" "$EDGE_CONTAINER/etc/n8code/routes.json" >/dev/null 2>&1 || true
    fi
    [ -n "${EDGE_ROUTES_TMP:-}" ] && rm -f "$EDGE_ROUTES_TMP"
    EDGE_ROUTES_TMP=""

    EDGE_ASK_HOST="127.0.0.1"
    [ "$EDGE_MODE" = "shared" ] && EDGE_ASK_HOST="0.0.0.0"
    incus exec "$EDGE_CONTAINER" -- bash -c \
      "printf 'N8CODE_EDGE_ASK_HOST=%s\\n' '${EDGE_ASK_HOST}' > /etc/n8code/edge.env; chown root:n8code /etc/n8code/edge.env; chmod 0644 /etc/n8code/edge.env" \
      >/dev/null 2>&1 || true

    if [ "$EDGE_MODE" = "direct" ]; then
      for _ in $(seq 1 30); do
        incus exec "$EDGE_CONTAINER" -- systemctl enable --now n8code-edge.service n8code-edge-caddy.service >/dev/null 2>&1 && break
        sleep 2
      done
      incus exec "$EDGE_CONTAINER" -- systemctl is-enabled n8code-edge.service >/dev/null 2>&1 \
        || warn "Could not enable the edge services"
      if incus config device get "$EDGE_CONTAINER" http listen >/dev/null 2>&1; then
        incus config device set "$EDGE_CONTAINER" http listen=tcp:0.0.0.0:80 connect=tcp:127.0.0.1:80
      else
        incus config device add "$EDGE_CONTAINER" http proxy listen=tcp:0.0.0.0:80 connect=tcp:127.0.0.1:80
      fi
      if incus config device get "$EDGE_CONTAINER" https listen >/dev/null 2>&1; then
        incus config device set "$EDGE_CONTAINER" https listen=tcp:0.0.0.0:443 connect=tcp:127.0.0.1:443
      else
        incus config device add "$EDGE_CONTAINER" https proxy listen=tcp:0.0.0.0:443 connect=tcp:127.0.0.1:443
      fi
    else
      incus exec "$EDGE_CONTAINER" -- systemctl disable --now n8code-edge-caddy.service >/dev/null 2>&1 || true
      for _ in $(seq 1 30); do
        incus exec "$EDGE_CONTAINER" -- systemctl enable --now n8code-edge.service >/dev/null 2>&1 && break
        sleep 2
      done
      incus exec "$EDGE_CONTAINER" -- systemctl is-enabled n8code-edge.service >/dev/null 2>&1 \
        || warn "Could not enable the edge router"
      incus config device remove "$EDGE_CONTAINER" http >/dev/null 2>&1 || true
      incus config device remove "$EDGE_CONTAINER" https >/dev/null 2>&1 || true
    fi
    # Pick up edge.env changes (ask host, port) on an already-running container.
    incus exec "$EDGE_CONTAINER" -- systemctl restart n8code-edge.service >/dev/null 2>&1 || true

    EDGE_IP="$(incus list "$EDGE_CONTAINER" --format json 2>/dev/null | jq -r '.[0].state.network.eth0.addresses[]? | select(.family=="inet") | .address' | head -1 || true)"
    if [ "$EDGE_MODE" = "shared" ]; then
      log "Edge router is in shared mode on ${EDGE_IP:-<container ip>}:8080; point the host front proxy at it"
    else
      log "Edge router owns host 80/443 (direct mode)"
    fi

    # Stable front-proxy endpoints for the two shared hosts.
    # OVH Singapore: Caddy lives inside n8code-cp. An Incus proxy device on
    # that container exposes 127.0.0.1:8080 inside the container and forwards
    # to the host's edge router.
    if [ -n "$EDGE_IP" ] && incus info n8code-cp >/dev/null 2>&1; then
      if incus config device get n8code-cp n8code-sites listen >/dev/null 2>&1; then
        incus config device set n8code-cp n8code-sites listen=tcp:127.0.0.1:8080 connect=tcp:${EDGE_IP}:8080 bind=instance \
          || warn "Could not update the n8code-cp site-edge proxy device"
      else
        incus config device add n8code-cp n8code-sites proxy listen=tcp:127.0.0.1:8080 connect=tcp:${EDGE_IP}:8080 bind=instance \
          || warn "Could not add the n8code-cp site-edge proxy device"
      fi
    fi

    # Contabo Europe: Caddy runs in the apiraven Docker network and reaches the
    # host through that network's gateway. Docker's default bridge (docker0)
    # already uses 8080 for the apiraven gateway, so the edge gets its own port
    # and the Caddy catch-all points there.
    CADDY_GATEWAY=""
    if command -v docker >/dev/null 2>&1 && docker inspect apiraven-caddy >/dev/null 2>&1; then
      CADDY_GATEWAY="$(docker inspect apiraven-caddy --format '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' 2>/dev/null | head -1)"
    fi
    if [ -z "$CADDY_GATEWAY" ]; then
      CADDY_GATEWAY="$(ip -4 addr show docker0 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1 || true)"
    fi
    if [ -n "$EDGE_IP" ] && [ -n "${CADDY_GATEWAY:-}" ]; then
      if incus config device get "$EDGE_CONTAINER" sites-proxy listen >/dev/null 2>&1; then
        incus config device set "$EDGE_CONTAINER" sites-proxy listen=tcp:${CADDY_GATEWAY}:${SITE_EDGE_PORT} connect=tcp:127.0.0.1:8080 \
          || warn "Could not update the Docker-gateway site proxy"
      else
        incus config device add "$EDGE_CONTAINER" sites-proxy proxy listen=tcp:${CADDY_GATEWAY}:${SITE_EDGE_PORT} connect=tcp:127.0.0.1:8080 \
          || warn "Could not add the Docker-gateway site proxy"
      fi
    fi

    # Contabo's shared apiraven Caddy has an n8code catch-all block for
    # previews. Point that block at the edge router so customer domains reach
    # their site containers. The preview wildcard has its own block and keeps
    # proxying to 8788. Validate before reloading; restore on failure.
    if [ -f /opt/apiraven/Caddyfile ] && command -v docker >/dev/null 2>&1 \
      && docker inspect apiraven-caddy >/dev/null 2>&1; then
      CADDYFILE=/opt/apiraven/Caddyfile
      CADDY_BACKUP="${CADDYFILE}.bak-sites-$(date +%Y%m%d-%H%M%S)"
      cp -a "$CADDYFILE" "$CADDY_BACKUP"
      SITE_EDGE_TARGET="${CADDY_GATEWAY}:${SITE_EDGE_PORT}"
      if python3 - "$CADDYFILE" "$SITE_EDGE_TARGET" <<'PY'
import re
import sys

path = sys.argv[1]
target = sys.argv[2]
text = open(path, encoding="utf-8").read()
marker = "# n8code preview on-demand"
start = text.find(marker)
if start < 0:
    sys.exit(0)
block_start = text.find("https:// {", start)
if block_start < 0:
    sys.exit(1)
block_end = text.find("\n}", block_start)
if block_end < 0:
    sys.exit(1)
block = text[block_start : block_end + 2]
if f"reverse_proxy {target}" in block:
    sys.exit(0)
new, count = re.subn(
    r"(?m)^(\s*)reverse_proxy\s+\S+",
    lambda match: f"{match.group(1)}reverse_proxy {target}",
    block,
    count=1,
)
if count == 0:
    sys.exit(1)
open(path, "w", encoding="utf-8", newline="\n").write(
    text[:block_start] + new + text[block_end + 2 :]
)
PY
      then
        if docker exec apiraven-caddy caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
          docker exec apiraven-caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 \
            || docker restart apiraven-caddy >/dev/null 2>&1 || true
          log "Pointed the Contabo n8code Caddy catch-all at the edge router"
        else
          cp -a "$CADDY_BACKUP" "$CADDYFILE"
          warn "Caddy rejected the site-edge fallback; restored the previous Caddyfile"
        fi
      else
        log "Contabo n8code Caddy catch-all already targets the edge router (or was not found)"
      fi
    fi
  fi
else
  warn "No ${SITE_IMAGE_NAME} image; site hosting and the edge router are disabled on this host"
fi
