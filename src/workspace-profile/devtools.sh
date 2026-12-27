# ---------------------------------------------------------------------------
# Developer toolchains: mise + uv
# ---------------------------------------------------------------------------
# Project environments are declarative; the image only carries the
# bootstrapper. mise resolves node/python/java/go/rust/dotnet per project and
# uv manages Python dependencies. Both live under /home/dev so the workspace
# disk keeps the download cache across stop and start.
if id -u dev >/dev/null 2>&1; then
  ensure_mise || log "mise install failed; project setup retries it on demand"
  ensure_uv || log "uv install failed; project setup retries it on demand"
  cat > /etc/profile.d/n8code-devtools.sh <<'N8CODE_DEVTOOLS'
# mise shims resolve per-project runtime versions; uv lives next to mise.
if [ "$(id -un 2>/dev/null)" = "dev" ]; then
  case ":$PATH:" in
    *":/home/dev/.local/share/mise/shims:"*) ;;
    *) PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH" ;;
  esac
  export PATH
  if [ -x /home/dev/.local/bin/mise ]; then
    eval "$(/home/dev/.local/bin/mise activate bash)"
  fi
fi
N8CODE_DEVTOOLS
  chmod 0644 /etc/profile.d/n8code-devtools.sh
  if [ -f /home/dev/.bashrc ] && ! grep -q 'n8code devtools path' /home/dev/.bashrc 2>/dev/null; then
    cat >>/home/dev/.bashrc <<'N8CODE_PATH'

# n8code devtools path
case ":$PATH:" in
  *":/home/dev/.local/share/mise/shims:"*) ;;
  *) export PATH="/home/dev/.local/share/mise/shims:/home/dev/.local/bin:$PATH" ;;
esac
if [ -x /home/dev/.local/bin/mise ]; then
  eval "$(/home/dev/.local/bin/mise activate bash)"
fi
N8CODE_PATH
    chown dev:dev /home/dev/.bashrc
  fi
fi
# Apply the server-level shared toolchain manifest when core is mounted.
if [ -f /opt/n8code/core/current/scripts/workspace-bundles.sh ]; then
  bash /opt/n8code/core/current/scripts/workspace-bundles.sh --server-toolchains >/dev/null 2>&1 || true
fi
