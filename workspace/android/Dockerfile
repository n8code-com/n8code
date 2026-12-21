# Shared Android viewer + controller image (one per server).
#
# Runs KasmVNC + scrcpy + adb against the privileged Redroid device container
# (`n8code-android-device`) on the shared Android network. Built on the
# customer's host from the official Ubuntu base and upstream KasmVNC/scrcpy
# releases; the Redroid device itself uses the upstream redroid/redroid image.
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
    apt_with_fallback apt-get install -y --no-install-recommends \
      ca-certificates curl adb x11-utils dbus-x11 openssl python3 procps \
      libpulse0 libx11-xcb1 libxcb1 libxcb-dri3-0 libxcb-present0 libxcb-sync1 \
      libxcb-xfixes0 libxshmfence1 libxcursor1 libxi6 libxtst6 libxrandr2 \
      libxcomposite1 libxdamage1 libasound2t64 libatomic1 \
      ffmpeg libsdl2-2.0-0 libusb-1.0-0; \
    curl -fsSL -o /tmp/kasmvnc.deb \
      "https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb" \
 && apt-get install -y /tmp/kasmvnc.deb \
 && curl -fsSL -o /tmp/scrcpy.tar.gz \
      "https://github.com/Genymobile/scrcpy/releases/download/v5.0.1/scrcpy-linux-x86_64-v5.0.1.tar.gz" \
 && mkdir -p /opt/scrcpy \
 && tar -xzf /tmp/scrcpy.tar.gz -C /opt/scrcpy --strip-components=1 \
 && rm -f /tmp/scrcpy.tar.gz /tmp/kasmvnc.deb /tmp/ubuntu.sources.default \
 && ln -sf /opt/scrcpy/scrcpy /usr/local/bin/scrcpy \
 && rm -rf /var/lib/apt/lists/* \
 && (groupadd -g 1001 dev || true) \
 && (useradd -m -u 1001 -g dev -s /bin/bash dev || true) \
 && mkdir -p /home/dev/.vnc /tmp/runtime-dev \
 && chown -R dev:dev /home/dev \
 && chmod 0700 /tmp/runtime-dev

COPY init.sh /usr/local/bin/n8code-android-init
RUN chmod 0755 /usr/local/bin/n8code-android-init

EXPOSE 6082

ENTRYPOINT ["/usr/local/bin/n8code-android-init"]
