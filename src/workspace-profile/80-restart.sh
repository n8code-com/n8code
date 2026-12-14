# ---------------------------------------------------------------------------
# Restart the desktop only if it is already running, so the new KasmVNC
# HTTP/password/geometry settings take effect. The start hook applies this
# before the desktop starts, so a normal workspace start does not restart it.
# ---------------------------------------------------------------------------
if systemctl is-active --quiet n8code-kasmvnc 2>/dev/null; then
  systemctl restart n8code-kasmvnc 2>/dev/null || true
  for _ in $(seq 1 30); do
    if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE '[:.]6080$'; then
      break
    fi
    sleep 1
  done
  systemctl restart n8code-xfdesktop 2>/dev/null || true
fi
