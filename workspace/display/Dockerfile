# Shared always-on desktop image (one container per server).
#
# Runs XFCE + KasmVNC on display :1. Workspaces mount its X11 socket volume, so
# their GUI processes survive a workspace CRIU checkpoint: the display itself
# is never suspended. Built on the customer's host from the official Ubuntu
# base; KasmVNC comes from its upstream GitHub release (same version as the
# workspace desktop).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

ARG APT_MIRROR=""
# ubuntu:24.04 has no ca-certificates yet: install the CA bundle from the
# default Ubuntu sources before switching apt to an HTTPS mirror.
RUN set -eu; \
    if [ -n "$APT_MIRROR" ] && [ "${APT_MIRROR#https://}" != "$APT_MIRROR" ]; then \
      sed -i -E "s#https://(archive|security)\.ubuntu\.com/ubuntu#http://\1.ubuntu.com/ubuntu#g" /etc/apt/sources.list.d/ubuntu.sources; \
      apt-get update; \
      apt-get install -y --no-install-recommends ca-certificates; \
    fi; \
    if [ -n "$APT_MIRROR" ]; then \
      sed -i -E "s#https?://(archive|security)\.ubuntu\.com/ubuntu#${APT_MIRROR}#g" /etc/apt/sources.list.d/ubuntu.sources; \
    fi; \
    apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl dbus-x11 openssl procps x11-utils x11-xserver-utils xauth \
      xfce4 xfce4-terminal \
 && curl -fsSL -o /tmp/kasmvnc.deb \
      "https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb" \
 && apt-get install -y /tmp/kasmvnc.deb \
 && rm -f /tmp/kasmvnc.deb \
 && rm -rf /var/lib/apt/lists/* \
 && (groupadd -g 1001 dev || true) \
 && (useradd -m -u 1001 -g dev -s /bin/bash dev || true) \
 && mkdir -p /home/dev/.vnc \
 && chown -R dev:dev /home/dev

COPY init.sh /usr/local/bin/n8code-display-init
RUN chmod 0755 /usr/local/bin/n8code-display-init

EXPOSE 6080

ENTRYPOINT ["/usr/local/bin/n8code-display-init"]
