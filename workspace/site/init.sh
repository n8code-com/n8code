#!/bin/bash
# Entrypoint for the n8code Sites Docker image. Runs as root inside the
# container and starts either the per-host edge router (Caddy + router.mjs) or
# one site runtime (server.mjs + optional service app process).
set -euo pipefail

ROLE="${N8CODE_ROLE:-site}"

if [ "$ROLE" = "edge" ]; then
  export N8CODE_EDGE_ROUTES="${N8CODE_EDGE_ROUTES:-/etc/n8code/routes.json}"
  export N8CODE_EDGE_PORT="${N8CODE_EDGE_PORT:-8080}"
  export N8CODE_EDGE_ASK_PORT="${N8CODE_EDGE_ASK_PORT:-8081}"
  export N8CODE_EDGE_HOST="${N8CODE_EDGE_HOST:-0.0.0.0}"
  install -d -m 0755 /etc/n8code
  if [ ! -f "$N8CODE_EDGE_ROUTES" ]; then
    printf '%s\n' '{"routes":{}}' >"$N8CODE_EDGE_ROUTES"
  fi
  chmod 0644 "$N8CODE_EDGE_ROUTES" 2>/dev/null || true
  if [ "${N8CODE_EDGE_TLS:-0}" = "1" ]; then
    /usr/bin/node /opt/n8code/edge/router.mjs &
    router_pid=$!
    /usr/bin/caddy run --environ --config /etc/caddy/Caddyfile --adapter caddyfile &
    caddy_pid=$!
    trap 'kill "$router_pid" "$caddy_pid" 2>/dev/null || true' TERM INT
    wait -n "$router_pid" "$caddy_pid" || true
    kill "$router_pid" "$caddy_pid" 2>/dev/null || true
    exit 1
  fi
  /usr/bin/node /opt/n8code/edge/router.mjs &
  router_pid=$!
  trap 'kill "$router_pid" 2>/dev/null || true' TERM INT
  wait "$router_pid"
  exit $?
fi

# Site container. The control plane writes /etc/n8code/site.json right after
# the container is created and restarts it; wait briefly for the first boot.
export N8CODE_SITE_CONFIG="${N8CODE_SITE_CONFIG:-/etc/n8code/site.json}"
export N8CODE_SITE_PORT="${N8CODE_SITE_PORT:-8080}"
for _ in $(seq 1 240); do
  [ -f "$N8CODE_SITE_CONFIG" ] && break
  sleep 0.25
done
if [ ! -f "$N8CODE_SITE_CONFIG" ]; then
  echo "n8code-site: missing $N8CODE_SITE_CONFIG" >&2
  exit 1
fi
install -d -m 0755 /srv/n8code-site /srv/n8code-site/deployments
chown -R n8code:n8code /srv/n8code-site 2>/dev/null || true

# Running-app ("service") sites start their app on a loopback port; the site
# server proxies to it. Static sites only run server.mjs.
if [ -x /srv/n8code-site/run-app.sh ] && grep -q '"kind"[[:space:]]*:[[:space:]]*"service"' "$N8CODE_SITE_CONFIG" 2>/dev/null; then
  runuser -u n8code -- /bin/bash /srv/n8code-site/run-app.sh &
fi
exec runuser -u n8code -- /usr/bin/node /opt/n8code/site/server.mjs
