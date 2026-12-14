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

mkdir -p /etc/n8code
if [ ! -f /etc/n8code/desktop.conf ]; then
  cat > /etc/n8code/desktop.conf <<'N8CODE_DESKTOP_CONF'
N8CODE_DESKTOP_GEOMETRY=1920x1080
N8CODE_DESKTOP_TERMINAL=xfce4-terminal
N8CODE_DESKTOP_CONF
  chmod 0644 /etc/n8code/desktop.conf
fi
