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
ARG N8CODE_BROWSERS=""
COPY install-browsers.sh /tmp/install-browsers.sh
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
      ca-certificates curl dbus-x11 gnupg openssl procps sudo x11-utils x11-xserver-utils xauth \
      xfce4 xfce4-terminal xdg-utils desktop-file-utils \
      fonts-liberation fonts-noto-color-emoji; \
    N8CODE_BROWSERS="$N8CODE_BROWSERS"; export N8CODE_BROWSERS; \
    . /tmp/install-browsers.sh; \
    rm -f /tmp/install-browsers.sh; \
    curl -fsSL -o /tmp/kasmvnc.deb \
      "https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb" \
 && apt-get install -y /tmp/kasmvnc.deb \
 && rm -f /tmp/kasmvnc.deb /tmp/ubuntu.sources.default \
 && rm -rf /var/lib/apt/lists/* \
 && rm -f /etc/xdg/autostart/light-locker.desktop \
          /etc/xdg/autostart/xfce4-screensaver.desktop \
          /etc/xdg/autostart/xfce4-power-manager.desktop \
          /etc/xdg/autostart/blueman-applet.desktop \
 && (groupadd -g 1001 dev || true) \
 && (useradd -m -u 1001 -g dev -s /bin/bash dev || true) \
 && mkdir -p /home/dev/.vnc \
 && chown -R dev:dev /home/dev \
 && install -d -m 0755 /etc/sudoers.d \
 && printf '%s\n' 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/n8code-dev \
 && printf '%s\n' 'Defaults env_keep += "DISPLAY XAUTHORITY XDG_RUNTIME_DIR"' > /etc/sudoers.d/n8code-env \
 && chmod 0440 /etc/sudoers.d/n8code-dev /etc/sudoers.d/n8code-env \
 && visudo -cf /etc/sudoers.d/n8code-dev >/dev/null \
 && visudo -cf /etc/sudoers.d/n8code-env >/dev/null \
 && printf '%s\n' \
      'if [ -z "${XDG_RUNTIME_DIR:-}" ]; then' \
      '  _n8code_runtime="/tmp/runtime-$(id -u)"' \
      '  mkdir -p -m 0700 "$_n8code_runtime" 2>/dev/null || true' \
      '  if [ -d "$_n8code_runtime" ] && [ "$(stat -c %u "$_n8code_runtime" 2>/dev/null)" = "$(id -u)" ]; then export XDG_RUNTIME_DIR="$_n8code_runtime"; fi' \
      '  unset _n8code_runtime' \
      'fi' \
      'if [ -z "${ELECTRON_DISABLE_SANDBOX:-}" ] && ! unshare -Ur true 2>/dev/null; then' \
      '  export ELECTRON_DISABLE_SANDBOX=1' \
      'fi' \
      > /etc/profile.d/n8code-gui.sh \
 && chmod 0644 /etc/profile.d/n8code-gui.sh \
 && printf '\n# N8code: desktop GUI environment for interactive non-login shells.\n[ -r /etc/profile.d/n8code-gui.sh ] && . /etc/profile.d/n8code-gui.sh  # n8code-gui-profile\n' >> /etc/bash.bashrc

# KasmVNC expects a self-signed certificate at startup. Bake one into the image
# so creating a new per-workspace desktop container does not spend seconds
# generating an RSA key pair on first boot.
RUN mkdir -p /etc/ssl/private /etc/ssl/certs \
 && openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
      -keyout /etc/ssl/private/ssl-cert-snakeoil.key \
      -out /etc/ssl/certs/ssl-cert-snakeoil.pem \
      -subj "/CN=n8code-display" >/dev/null 2>&1 \
 && chown dev:dev /etc/ssl/private/ssl-cert-snakeoil.key \
      /etc/ssl/certs/ssl-cert-snakeoil.pem \
 && chmod 0600 /etc/ssl/private/ssl-cert-snakeoil.key \
 && chmod 0755 /etc/ssl/private

COPY init.sh /usr/local/bin/n8code-display-init
RUN chmod 0755 /usr/local/bin/n8code-display-init

EXPOSE 6080

ENTRYPOINT ["/usr/local/bin/n8code-display-init"]
