bundle_docker() {
  if have docker && have criu; then
    mark_installed docker
    return 0
  fi
  log "installing Docker and CRIU"
  pkg docker.io criu >/dev/null 2>&1 || return 1
  systemctl enable docker >/dev/null 2>&1 || true
  systemctl start docker >/dev/null 2>&1 || true
  mark_installed docker
}

# Service bundles only pull the image once on this server. Each workspace
# still runs its own private service container (own volume, own port) from the
# pulled image, so teammates cannot reach another workspace's data or port.
bundle_service() {
  local selection="$1" base="$2" version="$3" image=""
  case "$version" in
    ""|*[!A-Za-z0-9._-]*) log "invalid service version: ${version}"; return 1 ;;
  esac
  case "$base" in
    postgres) image="postgres:${version:-16}-alpine" ;;
    mysql) image="mysql:${version:-8.4}" ;;
    mongo) image="mongo:${version:-8}" ;;
    redis) image="redis:${version:-8}-alpine" ;;
    minio) image="minio/minio:latest" ;;
    *) log "unknown service bundle: $base"; return 1 ;;
  esac
  bundle_docker || return 1
  if is_installed "$selection" && docker image inspect "$image" >/dev/null 2>&1; then
    return 0
  fi
  log "pulling $image"
  docker pull "$image" >/dev/null 2>&1 || return 1
  mark_installed "$selection"
}

bundle_desktop() {
  if have Xvnc && have xfce4-session; then
    mark_installed desktop
    return 0
  fi
  log "installing the XFCE desktop and KasmVNC"
  pkg xfce4 xfce4-terminal xterm dbus-x11 x11-xserver-utils x11-utils \
    fonts-dejavu fonts-liberation >/dev/null 2>&1 || return 1
  # KasmVNC is only in its GitHub release package.
  local deb
  deb="$(mktemp "${TMPDIR:-/tmp}/kasmvncserver.XXXXXX.deb")"
  if ! curl --proto '=https' --tlsv1.2 -fL --retry 3 -o "$deb" \
    "https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb" \
    >/dev/null 2>&1 || ! apt-get install -y "$deb" >/dev/null 2>&1; then
    rm -f "$deb"
    return 1
  fi
  rm -f "$deb"
  [ -x /usr/local/bin/n8code-session ] && {
    systemctl enable n8code-kasmvnc.service >/dev/null 2>&1 || true
  }
  mark_installed desktop
}

uninstall_docker() {
  local selection="$1"
  log "removing Docker and CRIU"
  systemctl disable --now docker >/dev/null 2>&1 || true
  # /var/lib/docker (images/data) is deliberately left behind so a later
  # re-selection does not lose project containers' writable layers.
  purge_packages docker.io criu docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin || return 1
  ! have docker
}

uninstall_service() {
  local selection="$1" base="$2" version="$3" image=""
  case "$version" in
    ""|*[!A-Za-z0-9._-]*) log "invalid service version: ${version}"; return 1 ;;
  esac
  case "$base" in
    postgres) image="postgres:${version:-16}-alpine" ;;
    mysql) image="mysql:${version:-8.4}" ;;
    mongo) image="mongo:${version:-8}" ;;
    redis) image="redis:${version:-8}-alpine" ;;
    minio) image="minio/minio:latest" ;;
    *) log "unknown service bundle: $base"; return 1 ;;
  esac
  log "removing service image $image (data volumes are untouched)"
  if have docker && docker image inspect "$image" >/dev/null 2>&1; then
    # Best effort: an image still used by a project container must stay.
    docker rmi "$image" >/dev/null 2>&1 \
      || log "warning: $image is still in use by a container and was left in place"
  fi
  return 0
}

uninstall_desktop() {
  local selection="$1"
  log "removing the XFCE desktop and KasmVNC"
  systemctl disable --now n8code-kasmvnc.service >/dev/null 2>&1 || true
  # Generic fonts installed alongside stay: other apps use them too.
  purge_packages xfce4 xfce4-session xfce4-terminal xterm dbus-x11 \
    x11-xserver-utils x11-utils kasmvncserver || return 1
  ! have xfce4-session
}
