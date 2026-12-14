# ---------------------------------------------------------------------------
# xfdesktop keeper: the wallpaper/desktop-icons process can exit when KasmVNC
# resizes the X screen; XFCE does not always restart it.
# ---------------------------------------------------------------------------
cat > /usr/local/bin/n8code-xfdesktop <<'N8CODE_XFDESKTOP'
#!/bin/bash
set -u
export HOME=/home/dev
export DISPLAY=:1
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [ -f /home/dev/.Xauthority ]; then
  export XAUTHORITY=/home/dev/.Xauthority
fi

for _ in $(seq 1 30); do
  if xdpyinfo >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

while true; do
  if ! pgrep -u "$(id -u)" -x xfdesktop >/dev/null 2>&1; then
    xfdesktop >/tmp/n8code-xfdesktop.log 2>&1 &
  fi
  sleep 5
done
N8CODE_XFDESKTOP
chmod 0755 /usr/local/bin/n8code-xfdesktop
