#!/usr/bin/env bash
# Install or update the N8code site runtime inside a site/edge container.
#
# The caller pushes the runtime files into N8CODE_RUNTIME_DIR (default
# /tmp/n8code-site-runtime) and runs this script as root:
#
#   server.mjs
#   router.mjs
#   Caddyfile
#   n8code-site.service
#   n8code-edge.service
#   n8code-edge-caddy.service
#
# Usage:
#   bash site-inplace.sh [--enable site|edge|edge-shared|none]
set -euo pipefail

RUNTIME_DIR="${N8CODE_RUNTIME_DIR:-/tmp/n8code-site-runtime}"
MODE="none"

while [ $# -gt 0 ]; do
  case "$1" in
    --enable) MODE="${2:-none}"; shift 2 ;;
    --enable=*) MODE="${1#*=}"; shift ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

[ "$(id -u)" -eq 0 ] || { echo "Run as root" >&2; exit 1; }
for file in server.mjs router.mjs Caddyfile n8code-site.service n8code-edge.service n8code-edge-caddy.service; do
  [ -s "${RUNTIME_DIR}/${file}" ] || { echo "Missing ${RUNTIME_DIR}/${file}" >&2; exit 1; }
  # The runtime directory is staged through /tmp. Refuse symlinks and files
  # that are not owned by root, so a local user cannot plant a service file.
  [ ! -L "${RUNTIME_DIR}/${file}" ] || { echo "Refusing symlink ${RUNTIME_DIR}/${file}" >&2; exit 1; }
  [ "$(stat -c '%u' "${RUNTIME_DIR}/${file}")" = "0" ] \
    || { echo "Refusing non-root-owned ${RUNTIME_DIR}/${file}" >&2; exit 1; }
done

export DEBIAN_FRONTEND=noninteractive
need_apt=0
command -v node >/dev/null 2>&1 || need_apt=1
command -v caddy >/dev/null 2>&1 || need_apt=1
command -v curl >/dev/null 2>&1 || need_apt=1
if [ "$need_apt" = "1" ]; then
  apt-get update
  if ! command -v node >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends ca-certificates curl gnupg
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
    apt-get install -y nodejs
  fi
  if ! command -v caddy >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends caddy
  fi
fi

getent group n8code >/dev/null 2>&1 || groupadd --system n8code
if ! id -u n8code >/dev/null 2>&1; then
  useradd --system --gid n8code --home-dir /var/lib/n8code --shell /usr/sbin/nologin n8code
fi
if ! id -u caddy >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/caddy --shell /usr/sbin/nologin caddy
fi

install -d -m 0755 /opt/n8code/site /opt/n8code/edge /etc/n8code
install -d -m 0755 /etc/caddy
install -d -m 0755 -o n8code -g n8code /var/lib/n8code
install -d -m 0755 -o n8code -g n8code /srv/n8code-site /srv/n8code-site/deployments
install -m 0755 "${RUNTIME_DIR}/server.mjs" /opt/n8code/site/server.mjs
install -m 0755 "${RUNTIME_DIR}/router.mjs" /opt/n8code/edge/router.mjs
install -m 0644 "${RUNTIME_DIR}/Caddyfile" /etc/caddy/Caddyfile
install -m 0644 "${RUNTIME_DIR}/n8code-site.service" /etc/systemd/system/n8code-site.service
install -m 0644 "${RUNTIME_DIR}/n8code-edge.service" /etc/systemd/system/n8code-edge.service
install -m 0644 "${RUNTIME_DIR}/n8code-edge-caddy.service" /etc/systemd/system/n8code-edge-caddy.service

if [ ! -f /etc/n8code/routes.json ]; then
  printf '%s\n' '{"routes":{}}' > /etc/n8code/routes.json
fi
chown root:n8code /etc/n8code/routes.json
chmod 0644 /etc/n8code/routes.json
if [ ! -f /etc/n8code/edge.env ]; then
  printf '%s\n' 'N8CODE_EDGE_ASK_HOST=127.0.0.1' > /etc/n8code/edge.env
fi
chown root:n8code /etc/n8code/edge.env
chmod 0644 /etc/n8code/edge.env

# The distro caddy unit would compete for 80/443 with n8code-edge-caddy.
systemctl disable --now caddy.service >/dev/null 2>&1 || true

systemctl daemon-reload
case "$MODE" in
  site)
    systemctl enable n8code-site.service >/dev/null
    systemctl restart n8code-site.service
    ;;
  edge)
    systemctl enable n8code-edge.service n8code-edge-caddy.service >/dev/null
    systemctl restart n8code-edge.service
    systemctl restart n8code-edge-caddy.service
    ;;
  edge-shared)
    systemctl disable --now n8code-edge-caddy.service >/dev/null 2>&1 || true
    systemctl enable n8code-edge.service >/dev/null
    systemctl restart n8code-edge.service
    ;;
  none)
    systemctl disable --now n8code-site.service n8code-edge.service n8code-edge-caddy.service >/dev/null 2>&1 || true
    ;;
  *)
    echo "Unknown --enable mode: ${MODE}" >&2
    exit 2
    ;;
esac

node --version
caddy version | head -1
echo "n8code site runtime installed (${MODE})"
