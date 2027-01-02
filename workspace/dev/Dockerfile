# Dev workspace container image for the Docker runtime.
#
# The host Docker runtime runs this image as one container per workspace:
# the user's terminal, agent and dev servers live here, and suspend is a
# CRIU checkpoint of the whole container. Built on the
# customer's own host from the official Ubuntu base (never shipped as a
# prebuilt blob).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

ARG APT_MIRROR=""
# Desktop GUI runtime package list shared with the control plane's in-place
# profile update for existing workspaces (one source of truth).
COPY desktop-runtime-packages.txt /tmp/n8code-desktop-runtime-packages.txt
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
    desktop_packages="$(sed 's/#.*//' /tmp/n8code-desktop-runtime-packages.txt | tr '\n' ' ')"; \
    apt_with_fallback apt-get install -y --no-install-recommends \
      ca-certificates curl git jq less libatomic1 maim openssh-server procps python3 \
      restic ripgrep sshpass sudo tmux unzip vim wmctrl x11-utils xdg-utils xdotool xz-utils \
      $desktop_packages; \
    install -d -m 0755 /etc/n8code; \
    sha256sum /tmp/n8code-desktop-runtime-packages.txt | cut -d' ' -f1 > /etc/n8code/desktop-runtime; \
    chmod 0644 /etc/n8code/desktop-runtime; \
    rm -rf /var/lib/apt/lists/* /tmp/ubuntu.sources.default /tmp/n8code-desktop-runtime-packages.txt \
 && (groupadd -g 1001 dev || true) \
 && (useradd -m -u 1001 -g dev -s /bin/bash dev || true) \
 && printf '%s\n' 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/dev \
 && chmod 0440 /etc/sudoers.d/dev \
 && mkdir -p /home/dev/workspace /run/sshd \
 && chown -R dev:dev /home/dev

# Node.js from the official nodejs.org release, so `node`/`npm` work in a
# fresh terminal before any bundle is installed (bundles can still add newer
# versions through mise).
ARG NODE_VERSION=22.14.0
RUN curl --retry 5 --retry-delay 5 --retry-all-errors -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" -o /tmp/node.tar.xz \
 && tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 \
 && rm -f /tmp/node.tar.xz \
 && node --version && npm --version

# mise lets bundles install their own toolchain versions (node@26, php, go, …)
# on top of the baseline. Its shims go first on PATH for every dev shell so an
# installed bundle version wins over the baseline binary.
RUN runuser -u dev -- bash -lc 'curl -fsSL https://mise.run | sh' >/dev/null 2>&1 || true
RUN install -d -m 0755 -o dev -g dev /home/dev/.local /home/dev/.local/bin /home/dev/.local/share /home/dev/.local/state /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d \
 && chown dev:dev /home/dev/.local /home/dev/.local/bin /home/dev/.local/share /home/dev/.local/state /home/dev/.config /home/dev/.config/php /home/dev/.config/php/conf.d
RUN printf '%s\n' 'export PATH="/opt/n8code/core/toolchains/bin:/home/dev/.local/bin:$HOME/.local/share/mise/shims:$HOME/.local/bin:$PATH"' \
      > /etc/profile.d/n8code-mise.sh \
 && printf '%s\n' 'export PATH="/opt/n8code/core/toolchains/bin:/home/dev/.local/bin:$HOME/.local/share/mise/shims:$HOME/.local/bin:$PATH"' \
      >> /home/dev/.profile \
 && chown dev:dev /home/dev/.profile \
 && printf '%s\n' \
      'export PATH="/opt/n8code/core/toolchains/bin:$HOME/.local/share/pnpm:/home/dev/.local/bin:$PATH"' \
      'export MISE_DATA_DIR="/opt/n8code/core/toolchains/mise"' \
      'export MISE_SHIMS_DIR="$HOME/.local/share/mise/shims"' \
      'export NPM_CONFIG_PREFIX="$HOME/.local"' \
      'export PNPM_HOME="$HOME/.local/share/pnpm"' \
      'export COMPOSER_HOME="$HOME/.config/composer"' \
      'export COMPOSER_BIN_DIR="$HOME/.local/bin"' \
      'export PIPX_HOME="$HOME/.local/share/pipx"' \
      'export PIPX_BIN_DIR="$HOME/.local/bin"' \
      'export GOBIN="$HOME/.local/bin"' \
      'export GOPATH="$HOME/go"' \
      'export CARGO_HOME="$HOME/.cargo"' \
      'export RUSTUP_HOME="$HOME/.rustup"' \
      'export DOTNET_CLI_HOME="$HOME/.dotnet"' \
      'export NUGET_PACKAGES="$HOME/.nuget/packages"' \
      'ulimit -c 0 2>/dev/null || true' \
      'if [ -z "${ELECTRON_DISABLE_SANDBOX:-}" ] && ! unshare -Ur true 2>/dev/null; then' \
      '  export ELECTRON_DISABLE_SANDBOX=1' \
      'fi' \
      'if [ -z "${XDG_RUNTIME_DIR:-}" ]; then' \
      '  _n8code_runtime="/tmp/runtime-$(id -u)"' \
      '  mkdir -p -m 0700 "$_n8code_runtime" 2>/dev/null || true' \
      '  if [ -d "$_n8code_runtime" ] && [ "$(stat -c %u "$_n8code_runtime" 2>/dev/null)" = "$(id -u)" ]; then export XDG_RUNTIME_DIR="$_n8code_runtime"; fi' \
      '  unset _n8code_runtime' \
      'fi' \
      > /etc/profile.d/n8code-core.sh \
 && chmod 0644 /etc/profile.d/n8code-core.sh

# Interactive non-login bash reads /etc/bash.bashrc, not /etc/profile.d, so
# source the workspace core profile there too (PATH, XDG_RUNTIME_DIR and the
# Electron sandbox setting for workspace desktop apps).
RUN printf '\n# N8code: core workspace environment for interactive non-login shells.\n[ -r /etc/profile.d/n8code-core.sh ] && . /etc/profile.d/n8code-core.sh  # n8code-core-profile\n' >> /etc/bash.bashrc

# Never write core dumps into project folders: a crashed Node/Next process can
# drop a multi-GB core.<pid> file that fills the shared host disk.
RUN install -d -m 0755 /etc/security/limits.d \
 && printf '%s\n' '* soft core 0' '* hard core 0' > /etc/security/limits.d/99-n8code-nocore.conf \
 && chmod 0644 /etc/security/limits.d/99-n8code-nocore.conf \
 && printf '\n# N8code: never dump core files into project folders.\nulimit -c 0 2>/dev/null || true\n' >> /etc/bash.bashrc

# sshd listens on 22 (the relay's ssh tunnel target) and 12222 (the direct
# workspace transport port).
RUN printf '%s\n' \
      'Port 22' \
      'Port 12222' \
      'PermitRootLogin no' \
      'PasswordAuthentication no' \
      'KbdInteractiveAuthentication no' \
      'PubkeyAuthentication yes' \
      'UsePAM yes' \
      'X11Forwarding no' \
      'PrintMotd no' \
      'AcceptEnv LANG LC_*' \
      > /etc/ssh/sshd_config.d/n8code.conf \
 && printf '%s\n' \
      '# N8code: multi-panel terminals + SFTP + Git over one connection.' \
      'MaxSessions 100' \
      '# Keep the transport alive while a terminal is idle; only a dead peer is reaped.' \
      'ClientAliveInterval 30' \
      'ClientAliveCountMax 20' \
      'TCPKeepAlive yes' \
      > /etc/ssh/sshd_config.d/99-n8code-sessions.conf

COPY init.sh /usr/local/bin/n8code-dev-init
RUN chmod 0755 /usr/local/bin/n8code-dev-init

EXPOSE 22 12222

# sshd stays PID 1's child for the container lifetime, so terminal work
# (tmux servers, dev servers) sits in a checkpointable process tree.
ENTRYPOINT ["/usr/local/bin/n8code-dev-init"]
