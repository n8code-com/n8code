#!/bin/bash
# Shared always-on desktop entrypoint: KasmVNC on :1 serving the owner XFCE
# session. Workspaces connect to this X server through the shared
# /tmp/.X11-unix volume with DISPLAY=:1.
set -euo pipefail

mkdir -p /tmp/.X11-unix /home/dev/.vnc
chmod 1777 /tmp/.X11-unix

# KasmVNC needs a write-access user even with SecurityTypes None.
printf 'n8codevnc\nn8codevnc\n' | kasmvncpasswd -u dev -w >/dev/null 2>&1 || true

cat > /home/dev/.vnc/xstartup <<'EOF'
#!/bin/bash
exec startxfce4
EOF
chmod 0755 /home/dev/.vnc/xstartup
chown -R dev:dev /home/dev/.vnc

# -fg keeps KasmVNC in the foreground so the container (and its restart
# policy) supervises it. The interface is the container network, not loopback:
# the host publishes only the KasmVNC port on 127.0.0.1.
exec runuser -u dev -- env HOME=/home/dev \
  kasmvncserver :1 -fg \
  -geometry "${N8CODE_DESKTOP_GEOMETRY:-1920x1080}" \
  -depth 24 \
  -SecurityTypes None \
  -select-de XFCE \
  -xstartup /home/dev/.vnc/xstartup \
  -interface 0.0.0.0
