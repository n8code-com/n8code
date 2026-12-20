run_uninstall() {
  local force=0 purge_packages=0 detached=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force=1; shift ;;
      --purge-packages) purge_packages=1; shift ;;
      --detached) detached=1; shift ;;
      --yes|-y) ASSUME_YES=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown option: $1 (use --help)" ;;
    esac
  done
  [ "$(id -u)" -eq 0 ] || die "Run as root: sudo n8code uninstall"

  local host_env
  host_env="$(find_host_env)"
  local image_name="n8code" legacy_image_name="n8code-workspace"
  local profile_name="n8code-ws" pool_name="fast" pool_path="/var/lib/incus/fast.img"
  local ssh_user="n8code" edge_container="n8code-edge"
  local site_image="n8code-site" site_profile="n8code-site"
  if [ ! -f "$host_env" ]; then
    warn "No host.env found; assuming the default n8code names."
  else
    # host.env is root-owned 0644; source it instead of parsing lines so
    # quoted values written by the installer round-trip correctly.
    local saved_image="${N8CODE_IMAGE:-}" saved_profile="${N8CODE_PROFILE:-}"
    local saved_pool="${N8CODE_POOL:-}" saved_pool_path="${N8CODE_POOL_PATH:-}"
    local saved_user="${N8CODE_SSH_USER:-}" saved_edge="${N8CODE_EDGE_CONTAINER:-}"
    local saved_site_image="${N8CODE_SITE_IMAGE:-}" saved_site_profile="${N8CODE_SITE_PROFILE:-}"
    # shellcheck disable=SC1090
    . "$host_env"
    image_name="${N8CODE_IMAGE:-$saved_image}"
    profile_name="${N8CODE_PROFILE:-$saved_profile}"
    pool_name="${N8CODE_POOL:-$saved_pool}"
    pool_path="${N8CODE_POOL_PATH:-$saved_pool_path}"
    ssh_user="${N8CODE_SSH_USER:-$saved_user}"
    edge_container="${N8CODE_EDGE_CONTAINER:-$saved_edge}"
    site_image="${N8CODE_SITE_IMAGE:-$saved_site_image}"
    site_profile="${N8CODE_SITE_PROFILE:-$saved_site_profile}"
  fi
  image_name="${image_name:-n8code}"
  profile_name="${profile_name:-n8code-ws}"
  pool_name="${pool_name:-fast}"
  pool_path="${pool_path:-/var/lib/incus/fast.img}"
  ssh_user="${ssh_user:-n8code}"
  edge_container="${edge_container:-n8code-edge}"
  site_image="${site_image:-n8code-site}"
  site_profile="${site_profile:-n8code-site}"

  command -v incus >/dev/null 2>&1 || warn "Incus is not installed; only host files are removed."

  # Docker workspace runtime (host dockerd). Only n8code-created objects are
  # touched; the control plane container (n8code-cp*) and any unrelated
  # container/network/volume are never removed.
  local docker_runtime="${N8CODE_DOCKER_RUNTIME:-1}"
  local docker_containers=() docker_networks=() docker_volumes=()
  if command -v docker >/dev/null 2>&1; then
    local docker_candidate
    while IFS= read -r docker_candidate; do
      [ -n "$docker_candidate" ] || continue
      case "$docker_candidate" in n8code-cp*) continue ;; esac
      case "$docker_candidate" in n8code-*) docker_containers+=("$docker_candidate") ;; esac
    done < <(docker ps -a --format '{{.Names}}' 2>/dev/null || true)
    while IFS= read -r docker_candidate; do
      [ -n "$docker_candidate" ] || continue
      case "$docker_candidate" in n8code-*) docker_networks+=("$docker_candidate") ;; esac
    done < <(docker network ls --format '{{.Name}}' 2>/dev/null || true)
    while IFS= read -r docker_candidate; do
      [ -n "$docker_candidate" ] || continue
      case "$docker_candidate" in n8code-*) docker_volumes+=("$docker_candidate") ;; esac
    done < <(docker volume ls --format '{{.Name}}' 2>/dev/null || true)
  fi

  # Only remove containers n8code created: workspace (ws-*), site (site-*), the
  # per-host edge, and legacy pre-rename containers. Never touch unrelated
  # containers on the host, and never touch the control plane container
  # (n8code-cp*) that can share the host with workspaces.
  is_n8code_container() {
    local name="$1"
    case "$name" in
      n8code-cp*) return 1 ;;
      ws-*|site-*|cloud9-*) return 0 ;;
      "$edge_container"|n8code-edge) return 0 ;;
      *) return 1 ;;
    esac
  }
  local containers=()
  local candidate
  if command -v incus >/dev/null 2>&1; then
    while IFS= read -r candidate; do
      [ -n "$candidate" ] || continue
      is_n8code_container "$candidate" && containers+=("$candidate")
    done < <(incus list --all-projects --format csv -c n 2>/dev/null | cut -d, -f1 || true)
  fi
  if [ "${#containers[@]}" -gt 0 ] && [ "$force" != "1" ]; then
    warn "These n8code containers still exist:"
    printf '  %s\n' "${containers[@]}" >&2
    die "Delete them first, or re-run with --force to delete them with n8code."
  fi

  log "This host teardown will remove:"
  [ -f "$host_env" ] && echo "  host config      ${host_env}"
  echo "  containers       ${containers[*]:-none}"
  echo "  images           ${image_name}, ${site_image}, ${legacy_image_name}"
  echo "  profiles         ${profile_name}, ${site_profile}, cloud9-ws"
  echo "  storage pool     ${pool_name} (${pool_path})"
  echo "  units            n8code-binderfs.service (plus legacy n8code-incus-* if present)"
  echo "  files            /etc/n8code, /var/lib/n8code, /opt/n8code/core, /usr/local/bin/n8code,"
  echo "                   /etc/sudoers.d/n8code-update, /etc/sysctl.d/99-n8code-incus.conf,"
  echo "                   /etc/fail2ban/jail.d/n8code-sshd.local, binder modules-load/modprobe"
  echo "                   config, n8code-binderfs.service, docker binder drop-in"
  if [ "$docker_runtime" = "1" ] && command -v docker >/dev/null 2>&1; then
    echo "  docker           containers: ${docker_containers[*]:-none}"
    echo "                   networks:   ${docker_networks[*]:-none}"
    echo "                   volumes:    ${docker_volumes[*]:-none} (workspace data!)"
  fi
  echo "  host user        ${ssh_user} (home removed only when it holds nothing but .ssh)"
  if [ "$purge_packages" = "1" ]; then
    echo "  packages         docker, containerd, criu (purged; legacy incus too if installed)"
  else
    echo "  packages         docker and criu are kept (use --purge-packages to remove them)"
  fi
  echo "  kept             fail2ban, /home data of any other user, /opt/n8code/app (control plane)"
  if [ "$ASSUME_YES" != "1" ]; then
    read -r -p "Continue? [y/N] " answer
    case "$answer" in y|Y|yes|YES) ;; *) die "Aborted." ;; esac
  fi

  if [ "${#containers[@]}" -gt 0 ] && command -v incus >/dev/null 2>&1; then
    local name
    for name in "${containers[@]}"; do
      log "Deleting container ${name}"
      incus delete --force "$name" >/dev/null 2>&1 || warn "Could not delete ${name}"
    done
  fi

  if command -v incus >/dev/null 2>&1; then
    for alias in "$image_name" "$site_image" "$legacy_image_name"; do
      if incus image alias list --format csv | cut -d, -f1 | grep -qx "$alias"; then
        log "Deleting image ${alias}"
        incus image delete "$alias" >/dev/null 2>&1 || warn "Could not delete image ${alias}"
      fi
    done
    for profile in "$profile_name" "$site_profile" cloud9-ws; do
      if incus profile list --format csv -c n | grep -qx "$profile"; then
        log "Deleting profile ${profile}"
        incus profile delete "$profile" >/dev/null 2>&1 || warn "Could not delete profile ${profile}"
      fi
    done
    # Custom volumes and snapshots left behind by a force delete. This must run
    # before the pool is removed; afterwards the listing fails and `pipefail`
    # would abort the whole uninstall.
    incus storage volume list "$pool_name" --format csv -c n 2>/dev/null \
      | while read -r volume; do
          [ -n "$volume" ] && incus storage volume delete "$pool_name" "$volume" >/dev/null 2>&1 || true
        done || true
    if incus storage list --format csv -c n | grep -qx "$pool_name"; then
      log "Deleting storage pool ${pool_name}"
      timeout 120 incus storage delete "$pool_name" >/dev/null 2>&1 \
        || warn "Could not delete storage pool ${pool_name}; it may still hold volumes"
    fi
  fi

  if [ "$docker_runtime" = "1" ] && command -v docker >/dev/null 2>&1; then
    local docker_object
    for docker_object in ${docker_containers[@]+"${docker_containers[@]}"}; do
      log "Deleting Docker container ${docker_object}"
      docker rm -f "$docker_object" >/dev/null 2>&1 || warn "Could not delete Docker container ${docker_object}"
    done
    for docker_object in ${docker_networks[@]+"${docker_networks[@]}"}; do
      docker network rm "$docker_object" >/dev/null 2>&1 || true
    done
    for docker_object in ${docker_volumes[@]+"${docker_volumes[@]}"}; do
      log "Deleting Docker volume ${docker_object}"
      docker volume rm "$docker_object" >/dev/null 2>&1 || warn "Could not delete Docker volume ${docker_object}"
    done
  fi

  for unit in n8code-incus-forward.service n8code-incus-fast-loop.service n8code-binderfs.service; do
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${unit}"
  done
  rm -f /etc/systemd/system/docker.service.d/n8code-binder.conf \
    /etc/modules-load.d/n8code-binder.conf \
    /etc/modprobe.d/n8code-binder.conf \
    /etc/tmpfiles.d/n8code-binderfs.conf
  rmdir /etc/systemd/system/docker.service.d 2>/dev/null || true
  umount /dev/binderfs >/dev/null 2>&1 || true
  rmdir /dev/binderfs 2>/dev/null || true
  systemctl daemon-reload >/dev/null 2>&1 || true

  if [ -n "$pool_path" ] && [ -f "$pool_path" ]; then
    local loopdev
    loopdev="$(losetup -j "$pool_path" 2>/dev/null | cut -d: -f1 | head -1)"
    [ -n "$loopdev" ] && losetup -d "$loopdev" >/dev/null 2>&1 || true
    log "Removing ${pool_path}"
    rm -f "$pool_path"
  fi

  rm -f /usr/local/bin/n8code /etc/sudoers.d/n8code-update \
    /etc/sysctl.d/99-n8code-incus.conf /etc/fail2ban/jail.d/n8code-sshd.local
  # /opt/n8code/app belongs to the control plane and is never removed here.
  rm -rf /etc/n8code /var/lib/n8code /opt/n8code/core
  if systemctl is-active --quiet fail2ban 2>/dev/null; then
    systemctl reload fail2ban >/dev/null 2>&1 || true
  fi

  # The host user name comes from host.env. It is only ever passed as an argv
  # value here, never interpolated into a shell script.
  if ! printf '%s' "$ssh_user" | grep -Eq '^[a-z_][a-z0-9_-]*$'; then
    die "Refusing to remove an invalid host user name."
  fi
  if [ "$detached" = "1" ]; then
    # Called by the control plane over SSH as the key-only host user. Removing
    # that user would kill the session that is watching this run, so schedule
    # the final step once the session is gone.
    log "Scheduling the final host-user removal"
    systemd-run --on-active=45 --unit=n8code-uninstall-final --collect \
      /bin/sh -c 'userdel -r "$1" 2>/dev/null || userdel "$1" 2>/dev/null || true' _ "$ssh_user" \
      >/dev/null 2>&1 \
      || warn "Could not schedule it; remove ${ssh_user} manually with: userdel -r ${ssh_user}"
  elif id -u "$ssh_user" >/dev/null 2>&1; then
    local home_dir
    home_dir="$(getent passwd "$ssh_user" | cut -d: -f6)"
    local extra=""
    if [ -n "$home_dir" ] && [ -d "$home_dir" ]; then
      extra="$(find "$home_dir" -mindepth 1 -maxdepth 1 ! -name '.ssh' 2>/dev/null | head -1)"
    fi
    if [ -z "$extra" ]; then
      log "Removing host user ${ssh_user}"
      userdel -r "$ssh_user" >/dev/null 2>&1 || userdel "$ssh_user" >/dev/null 2>&1 \
        || warn "Could not remove host user ${ssh_user}"
    else
      warn "Host user ${ssh_user} owns files in ${home_dir}; removing the user but keeping the home"
      userdel "$ssh_user" >/dev/null 2>&1 || warn "Could not remove host user ${ssh_user}"
    fi
  fi

  if [ "$purge_packages" = "1" ]; then
    log "Purging the incus package"
    export DEBIAN_FRONTEND=noninteractive
    if command -v apt-get >/dev/null 2>&1; then
      apt-get remove --purge -y incus >/dev/null 2>&1 || warn "Could not purge incus"
    elif command -v dnf >/dev/null 2>&1; then
      dnf remove -y incus >/dev/null 2>&1 || warn "Could not remove incus"
    elif command -v pacman >/dev/null 2>&1; then
      pacman -Rns --noconfirm incus >/dev/null 2>&1 || warn "Could not remove incus"
    fi
    if command -v docker >/dev/null 2>&1; then
      log "Purging the docker packages"
      systemctl disable --now docker docker.socket containerd >/dev/null 2>&1 || true
      if command -v apt-get >/dev/null 2>&1; then
        apt-get remove --purge -y docker-ce docker-ce-cli containerd.io \
          docker-buildx-plugin docker-compose-plugin docker.io criu >/dev/null 2>&1 \
          || warn "Could not purge docker"
      fi
      rm -rf /etc/docker /etc/criu /var/lib/docker /var/lib/containerd
    fi
  fi

  log "n8code host teardown complete"
  echo "Kept on purpose: fail2ban and any package that predates n8code."
}

