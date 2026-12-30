run_uninstall() {
  mkdir -p /run/lock
  exec 9>/run/lock/n8code-host.lock
  flock -n 9 || die "Another n8code host operation is already running"
  local purge_packages=0 detached=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) shift ;;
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
  local ssh_user="n8code" edge_container="n8code-edge"
  local site_image="n8code-site"
  if [ ! -f "$host_env" ]; then
    warn "No host.env found; assuming the default n8code names."
  else
    # host.env is root-owned 0644; source it instead of parsing lines so
    # quoted values written by the installer round-trip correctly.
    local saved_user="${N8CODE_SSH_USER:-}" saved_edge="${N8CODE_EDGE_CONTAINER:-}"
    local saved_site_image="${N8CODE_SITE_IMAGE:-}"
    # shellcheck disable=SC1090
    . "$host_env"
    ssh_user="${N8CODE_SSH_USER:-$saved_user}"
    edge_container="${N8CODE_EDGE_CONTAINER:-$saved_edge}"
    site_image="${N8CODE_SITE_IMAGE:-$saved_site_image}"
  fi
  ssh_user="${ssh_user:-n8code}"
  edge_container="${edge_container:-n8code-edge}"
  site_image="${site_image:-n8code-site}"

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
      case "$docker_candidate" in n8code-*|site-*) docker_containers+=("$docker_candidate") ;; esac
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

  log "This host teardown will remove:"
  [ -f "$host_env" ] && echo "  host config      ${host_env}"
  echo "  units            n8code-binderfs.service, n8code-zram.service"
  echo "  files            /etc/n8code, /var/lib/n8code, /opt/n8code/core, /usr/local/bin/n8code,"
  echo "                   /etc/sudoers.d/n8code-update, /etc/fail2ban/jail.d/n8code-sshd.local,"
  echo "                   /usr/local/lib/n8code, zram modules-load config, binder config"
  echo "  swap             /swapfile.n8code* and its /etc/fstab entry"
  if [ "$docker_runtime" = "1" ] && command -v docker >/dev/null 2>&1; then
    echo "  docker           containers: ${docker_containers[*]:-none}"
    echo "                   networks:   ${docker_networks[*]:-none}"
    echo "                   volumes:    ${docker_volumes[*]:-none} (workspace data!)"
  fi
  echo "  host user        ${ssh_user} (home removed only when it holds nothing but .ssh)"
  if [ "$purge_packages" = "1" ]; then
    echo "  packages         docker, containerd, criu (purged)"
  else
    echo "  packages         docker and criu are kept (use --purge-packages to remove them)"
  fi
  echo "  kept             fail2ban, unrelated swap/zram, /home data of any other user, /opt/n8code/app (control plane)"
  if [ "$ASSUME_YES" != "1" ]; then
    read -r -p "Continue? [y/N] " answer
    case "$answer" in y|Y|yes|YES) ;; *) die "Aborted." ;; esac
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

  # Remove the host-shared swap/zram pool owned by n8code. Unrelated swap
  # files and swap devices are left untouched.
  local zram_managed=0
  if [ -f /etc/systemd/system/n8code-zram.service ] || [ -f /usr/local/lib/n8code/n8code-zram-setup.sh ]; then
    zram_managed=1
  fi
  systemctl disable --now n8code-zram.service >/dev/null 2>&1 || true
  if [ "$zram_managed" = "1" ] && [ -b /dev/zram0 ]; then
    if awk 'NR>1 && $1=="/dev/zram0" {found=1} END{exit(found?0:1)}' /proc/swaps 2>/dev/null; then
      swapoff /dev/zram0 >/dev/null 2>&1 || warn "Could not swap off /dev/zram0"
    fi
    if [ -e /sys/block/zram0/disksize ]; then
      echo 1 > /sys/block/zram0/reset 2>/dev/null || echo 0 > /sys/block/zram0/disksize 2>/dev/null || true
    fi
  fi
  local swapfile
  for swapfile in /swapfile.n8code /swapfile.n8code.*; do
    [ -e "$swapfile" ] || continue
    if awk -v p="$swapfile" 'NR>1 && $1==p {found=1} END{exit(found?0:1)}' /proc/swaps 2>/dev/null; then
      swapoff "$swapfile" >/dev/null 2>&1 || warn "Could not swap off ${swapfile}; it will stop on reboot"
    fi
    if ! awk -v p="$swapfile" 'NR>1 && $1==p {found=1} END{exit(found?0:1)}' /proc/swaps 2>/dev/null; then
      rm -f "$swapfile" 2>/dev/null || warn "Could not remove ${swapfile}"
    fi
  done
  if [ -f /etc/fstab ] && grep -qE '^/swapfile\.n8code([.[:space:]]|$)' /etc/fstab; then
    local fstab_tmp
    fstab_tmp="$(mktemp /etc/fstab.n8code.XXXXXX)" || fstab_tmp=""
    if [ -n "$fstab_tmp" ]; then
      awk '$1 !~ /^\/swapfile\.n8code(\.|$)/' /etc/fstab >"$fstab_tmp"
      chmod 0644 "$fstab_tmp"
      mv -f "$fstab_tmp" /etc/fstab
    fi
  fi

  for unit in n8code-binderfs.service n8code-zram.service; do
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${unit}"
  done
  rm -f /etc/modules-load.d/n8code-zram.conf \
    /etc/systemd/system/docker.service.d/n8code-binder.conf \
    /etc/modules-load.d/n8code-binder.conf \
    /etc/modprobe.d/n8code-binder.conf \
    /etc/tmpfiles.d/n8code-binderfs.conf
  rm -rf /usr/local/lib/n8code
  rmdir /etc/systemd/system/docker.service.d 2>/dev/null || true
  umount /dev/binderfs >/dev/null 2>&1 || true
  rmdir /dev/binderfs 2>/dev/null || true
  systemctl daemon-reload >/dev/null 2>&1 || true

  rm -f /usr/local/bin/n8code /etc/sudoers.d/n8code-update \
    /etc/sysctl.d/99-n8code-criu.conf /etc/fail2ban/jail.d/n8code-sshd.local
  # /opt/n8code/app belongs to the control plane and is never removed here.
  rm -rf /etc/n8code /var/lib/n8code /opt/n8code/core
  if systemctl is-active --quiet fail2ban 2>/dev/null; then
    systemctl reload fail2ban >/dev/null 2>&1 || true
  fi

  # The host user name comes from host.env. It is only ever passed as an argv
  # value here, never interpolated into a shell script.
  if [[ ! "$ssh_user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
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
    if command -v docker >/dev/null 2>&1; then
      log "Purging the docker packages"
      systemctl disable --now docker docker.socket containerd >/dev/null 2>&1 || true
      if command -v apt-get >/dev/null 2>&1; then
        apt-get -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT:-1800}" remove --purge -y docker-ce docker-ce-cli containerd.io \
          docker-buildx-plugin docker-compose-plugin docker.io criu >/dev/null 2>&1 \
          || warn "Could not purge docker"
      fi
      rm -rf /etc/docker /etc/criu /var/lib/docker /var/lib/containerd
    fi
  fi

  log "n8code host teardown complete"
  echo "Kept on purpose: fail2ban and any package that predates n8code."
}
