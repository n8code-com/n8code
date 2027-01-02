#!/bin/bash
# Shared always-on desktop entrypoint: KasmVNC on :1 serving the owner XFCE
# session. Workspaces connect to this X server through the shared
# /tmp/.X11-unix volume with DISPLAY=:1.
set -euo pipefail

mkdir -p /tmp/.X11-unix /home /home/dev/.vnc /home/dev/.config /home/dev/.local/share /etc/ssl/private
chmod 1777 /tmp/.X11-unix
# /home is a persistent volume for this workspace desktop. Only create/chown
# the top-level home dirs when missing; keep user files and configs intact.
if id -u dev >/dev/null 2>&1; then
  chown dev:dev /home/dev /home/dev/.vnc /home/dev/.config /home/dev/.local /home/dev/.local/share 2>/dev/null || true
  chmod 0755 /home/dev 2>/dev/null || true
  if [ ! -f /home/dev/.bashrc ] && [ -f /etc/skel/.bashrc ]; then
    cp /etc/skel/.bashrc /home/dev/.bashrc 2>/dev/null || true
    chown dev:dev /home/dev/.bashrc 2>/dev/null || true
  fi
fi
if [ ! -d /home/dev/Desktop ]; then
  install -d -m 0755 -o dev -g dev /home/dev/Desktop 2>/dev/null || true
fi

# The X11 socket volume survives container restarts; a stale socket/lock from a
# previous display container makes KasmVNC refuse to start :1. The persistent
# home also keeps the previous session's .Xauthority: remove it and the
# published wildcard cookie before starting KasmVNC so we never publish the old
# cookie while KasmVNC generates a new one for this run.
rm -f /tmp/.X11-unix/X1 /tmp/.X1-lock /tmp/.X11-unix/n8code-xauth 2>/dev/null || true
rm -f /home/dev/.Xauthority /home/dev/.ICEauthority 2>/dev/null || true

# KasmVNC serves HTTPS and needs a certificate (the workspace desktop uses the
# distro snakeoil cert; generate an equivalent here when it is absent).
if [ ! -f /etc/ssl/private/ssl-cert-snakeoil.key ]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/ssl/private/ssl-cert-snakeoil.key \
    -out /etc/ssl/certs/ssl-cert-snakeoil.pem \
    -subj "/CN=n8code-display" >/dev/null 2>&1
fi
# KasmVNC runs as dev and /etc/ssl/private is 0700 root, so dev must own the
# key or it reports the certificate as missing.
chown dev:dev /etc/ssl/private/ssl-cert-snakeoil.key /etc/ssl/certs/ssl-cert-snakeoil.pem 2>/dev/null || true
chmod 0600 /etc/ssl/private/ssl-cert-snakeoil.key 2>/dev/null || true
# The directory is 0710 root:ssl-cert on Ubuntu; dev must be able to traverse it.
chmod 0755 /etc/ssl/private 2>/dev/null || true

# KasmVNC needs a write-access user even with SecurityTypes None. The file is
# per-user, so it must be written as dev (running it as root writes root's).
pw="$(openssl rand -hex 16)"
runuser -u dev -- bash -c "printf '%s\n%s\n' '$pw' '$pw' | kasmvncpasswd -u dev -w" \
  >/dev/null 2>&1 || true

# Respawn XFCE after a logout. KasmVNC runs with -fg, so the session script
# exiting would stop the whole server; looping keeps the X server (and the
# workspace GUI clients attached to :1) alive while a fresh XFCE session starts.
cat > /home/dev/.vnc/xstartup <<'EOF'
#!/bin/bash
while xdpyinfo -display "${DISPLAY:-:1}" >/dev/null 2>&1; do
  startxfce4
  sleep 1
done
EOF
chmod 0755 /home/dev/.vnc/xstartup

# Same KasmVNC settings as the workspace desktop (workspace/config/
# kasmvnc.yaml): plain HTTP on 6080, the transport encrypts the connection.
cat > /home/dev/.vnc/kasmvnc.yaml <<'EOF'
network:
  protocol: http
  interface: 0.0.0.0
  websocket_port: 6080
  ssl:
    require_ssl: false
desktop:
  resolution:
    width: 1920
    height: 1080
  allow_resize: true
  pixel_depth: 24
EOF
chown -R dev:dev /home/dev/.vnc

# -fg keeps KasmVNC in the foreground so the container (and its restart
# policy) supervises it. The interface is the container network, not loopback:
# the host publishes only the KasmVNC port on 127.0.0.1.
# -listen tcp lets the workspace container's GUI apps connect to this X
# display over the workspace Docker network with the wildcard Xauthority cookie
# written below (each workspace has its own desktop container).
runuser -u dev -- env HOME=/home/dev \
  kasmvncserver :1 -fg \
  -geometry "${N8CODE_DESKTOP_GEOMETRY:-1920x1080}" \
  -depth 24 \
  -SecurityTypes None \
  -select-de XFCE \
  -xstartup /home/dev/.vnc/xstartup \
  -interface 0.0.0.0 \
  -listen tcp &
KASM_PID=$!

# Workspaces connect to this X server through the shared socket volume; they
# also need the MIT cookie, so publish the Xauthority file next to the sockets
# (workspace containers read it via XAUTHORITY). Poll quickly so the control
# plane's readiness probe returns as soon as KasmVNC is up.
COOKIE=""
for _ in $(seq 1 300); do
  if [ -S /tmp/.X11-unix/X1 ] && [ -f /home/dev/.Xauthority ]; then
    COOKIE="$(HOME=/home/dev xauth list :1 2>/dev/null | awk '{print $3}' | head -1 || true)"
  fi
  if [ -n "$COOKIE" ]; then
    break
  fi
  sleep 0.1
done
# The cookie entry is bound to this container's hostname; write a wildcard
# (family Local, no hostname) entry so workspaces with any hostname match it.
if [ -n "$COOKIE" ]; then
  rm -f /tmp/.X11-unix/n8code-xauth
  {
    # FamilyWild (0xffff): matches whatever hostname the workspace container
    # has. Format: family, address, number, name, data.
    printf '\xff\xff'
    printf '\x00\x00'
    printf '\x00\x01\x31'
    printf '\x00\x12MIT-MAGIC-COOKIE-1'
    printf '\x00\x10'
    printf '%b' "$(printf '%s' "$COOKIE" | sed 's/../\\x&/g')"
  } > /tmp/.X11-unix/n8code-xauth
  chmod 0644 /tmp/.X11-unix/n8code-xauth
fi

wait "$KASM_PID"
