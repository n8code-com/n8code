# Shared n8code Sites runtime image (Docker).
#
# One image serves both roles:
#   N8CODE_ROLE=edge  n8code-edge (Caddy + edge router + on-demand TLS ask)
#   N8CODE_ROLE=site  per-site container (static server / service proxy)
#
# Built on the customer's own host from the public engine checkout and official
# upstream packages (Ubuntu 24.04, NodeSource Node 22, Caddy). No prebuilt blob
# is downloaded. Build context is the engine workspace/ directory:
#   docker build -f workspace/site/Dockerfile workspace/
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

ARG APT_MIRROR=""
# ubuntu:24.04 has no ca-certificates yet: install the CA bundle from the
# default Ubuntu sources before switching apt to an HTTPS mirror. The default
# sources stay in a saved copy: a mirror can be stale or partially synced
# (apt then cannot satisfy dependencies), so any apt failure falls back to the
# official Ubuntu sources and the build keeps working.
RUN set -eu; \
    sources=/etc/apt/sources.list.d/ubuntu.sources; \
    cp "$sources" /tmp/ubuntu.sources.default; \
    if [ -n "$APT_MIRROR" ] && [ "${APT_MIRROR#https://}" != "$APT_MIRROR" ]; then \
      sed -i -E "s#https://(archive|security)\.ubuntu\.com/ubuntu#http://\1.ubuntu.com/ubuntu#g" "$sources"; \
      apt-get update; \
      apt-get install -y --no-install-recommends ca-certificates; \
    fi; \
    if [ -n "$APT_MIRROR" ]; then \
      sed -i -E "s#https?://(archive|security)\.ubuntu\.com/ubuntu#${APT_MIRROR}#g" "$sources"; \
    fi; \
    rm -rf /var/lib/apt/lists/*; \
    apt_with_fallback() { \
      if "$@"; then return 0; fi; \
      echo "n8code: apt failed with the selected mirror; falling back to the default Ubuntu sources" >&2; \
      cp /tmp/ubuntu.sources.default "$sources"; \
      rm -rf /var/lib/apt/lists/*; \
      apt-get update; \
      "$@"; \
    }; \
    apt_with_fallback apt-get update; \
    apt_with_fallback apt-get install -y --no-install-recommends ca-certificates curl gnupg; \
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash -; \
    apt_with_fallback apt-get install -y --no-install-recommends nodejs caddy git openssh-client build-essential python3 procps; \
    rm -rf /var/lib/apt/lists/* /tmp/ubuntu.sources.default

RUN groupadd --system n8code \
 && useradd --system --gid n8code --home-dir /var/lib/n8code --shell /usr/sbin/nologin n8code \
 && install -d -m 0755 /opt/n8code/site /opt/n8code/edge /etc/n8code /etc/caddy \
 && install -d -m 0755 /srv/n8code-site /srv/n8code-site/deployments \
 && install -d -m 0755 -o n8code -g n8code /var/lib/n8code /srv/n8code-site /srv/n8code-site/deployments

COPY site/server.mjs /opt/n8code/site/server.mjs
COPY site/lib /opt/n8code/site/lib
COPY site/inspect.js /opt/n8code/site/inspect.js
COPY site/inspect-replay.js /opt/n8code/site/inspect-replay.js
COPY edge/router.mjs /opt/n8code/edge/router.mjs
COPY edge/lib /opt/n8code/edge/lib
COPY edge/Caddyfile /etc/caddy/Caddyfile
COPY site/init.sh /usr/local/bin/n8code-site-init

RUN chmod 0755 /usr/local/bin/n8code-site-init \
 && chmod 0644 /opt/n8code/site/server.mjs /opt/n8code/site/lib/*.mjs /opt/n8code/edge/lib/*.mjs /opt/n8code/site/inspect.js /opt/n8code/site/inspect-replay.js /opt/n8code/edge/router.mjs /etc/caddy/Caddyfile \
 && (corepack enable 2>/dev/null || true)

EXPOSE 80 443 8080 8081

ENTRYPOINT ["/usr/local/bin/n8code-site-init"]
