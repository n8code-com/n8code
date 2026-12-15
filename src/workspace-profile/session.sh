# ---------------------------------------------------------------------------
# Session launcher: start KasmVNC
# ---------------------------------------------------------------------------
#@embed workspace/config/n8code-session.sh /usr/local/bin/n8code-session
chmod 0755 /usr/local/bin/n8code-session

# ---------------------------------------------------------------------------
# KasmVNC: HTTP inside the SSH tunnel, private-container bind, configurable
# geometry. TLS was the reason the Electron webview showed a certificate error.
# ---------------------------------------------------------------------------
install -d -m 0755 /etc/kasmvnc
#@embed workspace/config/kasmvnc.yaml /etc/kasmvnc/kasmvnc.yaml

#@embed workspace/config/n8code-kasmvnc.sh /usr/local/bin/n8code-kasmvnc
chmod 0755 /usr/local/bin/n8code-kasmvnc

# Desktop settings are user-editable state, so the source of truth lives
# on the persistent volume and /etc/n8code/desktop.conf is a symlink to
# it (readers are unchanged). A pre-existing real file is migrated once.
install -d -m 0700 -o dev -g dev /home/dev/.config/n8code
if [ ! -e /home/dev/.config/n8code/desktop.conf ] && [ -f /etc/n8code/desktop.conf ] && [ ! -L /etc/n8code/desktop.conf ]; then
  cp /etc/n8code/desktop.conf /home/dev/.config/n8code/desktop.conf
fi
if [ ! -f /home/dev/.config/n8code/desktop.conf ]; then
  cat > /home/dev/.config/n8code/desktop.conf <<'N8CODE_DESKTOP_CONF'
N8CODE_DESKTOP_GEOMETRY=1920x1080
N8CODE_DESKTOP_TERMINAL=xfce4-terminal
N8CODE_DESKTOP_CONF
  chown dev:dev /home/dev/.config/n8code/desktop.conf
  chmod 0644 /home/dev/.config/n8code/desktop.conf
fi
mkdir -p /etc/n8code
if [ -e /etc/n8code/desktop.conf ] && [ ! -L /etc/n8code/desktop.conf ]; then
  rm -f /etc/n8code/desktop.conf
fi
ln -sfn /home/dev/.config/n8code/desktop.conf /etc/n8code/desktop.conf
