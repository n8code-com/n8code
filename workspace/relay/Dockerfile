# Shared n8code host-local relay agent image (stateless core container).
#
# One container per workspace host. It dials outbound to the regional edges
# over WSS and relays preview/workspace TCP channels into local workspace
# containers via OpenSSH stdio forwarding. No Docker socket, no persistent
# state; the host relay token is mounted read-only from the host user config.
#
# Built on the customer's own host from the public engine checkout and
# official upstream packages (Ubuntu 24.04 + NodeSource Node 22 + OpenSSH).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

ARG APT_MIRROR=""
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
    apt_with_fallback apt-get install -y --no-install-recommends ca-certificates curl gnupg openssh-client; \
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash -; \
    apt_with_fallback apt-get install -y --no-install-recommends nodejs; \
    rm -rf /var/lib/apt/lists/* /tmp/ubuntu.sources.default

RUN install -d -m 0755 /opt/n8code/relay \
 && install -d -m 0700 /root/.ssh
COPY agent.mjs /opt/n8code/relay/agent.mjs
COPY lib /opt/n8code/relay/lib
RUN chmod 0644 /opt/n8code/relay/agent.mjs /opt/n8code/relay/lib/*.mjs

ENTRYPOINT ["/usr/bin/node", "/opt/n8code/relay/agent.mjs"]
