# The engine is a plain checkout of the public repository. The customer can
# read every line and run git log on the host; nothing is downloaded as an
# opaque artifact and the workspace image is built from this tree.
fetch_engine() {
  install -d -m 0755 "$WORK_DIR"
  report runtime "Fetching the public engine" 10
  if [ -d "$ENGINE_DIR/.git" ]; then
    log "Updating the public engine checkout"
    git -C "$ENGINE_DIR" fetch --depth 1 origin main >/dev/null 2>&1 \
      && git -C "$ENGINE_DIR" reset --hard FETCH_HEAD >/dev/null 2>&1 \
      || die "Could not update the engine checkout in ${ENGINE_DIR}"
  else
    rm -rf "$ENGINE_DIR"
    install -d -m 0755 "$(dirname "$ENGINE_DIR")"
    log "Cloning ${REPO_URL}"
    git clone --depth 1 "$REPO_URL" "$ENGINE_DIR" >/dev/null 2>&1 \
      || die "Could not clone ${REPO_URL}"
  fi
  chmod 0755 "$ENGINE_DIR/n8code" "$ENGINE_DIR/install-host.sh" 2>/dev/null || true
  find "$ENGINE_DIR/scripts" -name "*.sh" -exec chmod 0755 {} + 2>/dev/null || true
  ENGINE_VERSION="$(jq -r '.version // empty' "$ENGINE_DIR/version.json" 2>/dev/null || true)"
  IMAGE_VERSION_REPO="$(jq -r '.image // empty' "$ENGINE_DIR/version.json" 2>/dev/null || true)"
  [ -n "$ENGINE_VERSION" ] || ENGINE_VERSION="$(git -C "$ENGINE_DIR" rev-parse --short HEAD 2>/dev/null || true)"
  log "Engine ${ENGINE_VERSION:0:12} ready at ${ENGINE_DIR}"
}

run_update() {
  # Update modules: `host` re-applies the host only, `image` also rebuilds the
  # workspace image (default), `all` also moves every workspace onto it.
  local scope="image"
  while [ $# -gt 0 ]; do
    case "$1" in
      --scope) scope="${2:-image}"; shift 2 ;;
      --scope=*) scope="${1#*=}"; shift ;;
      --host-only) scope="host"; shift ;;
      --all) scope="all"; shift ;;
      *) shift ;;
    esac
  done
  case "$scope" in
    host|image|all) ;;
    *) die "Unknown --scope '${scope}' (use host, image or all)" ;;
  esac
  local host_env
  host_env="$(find_host_env)"
  if [ -f "$host_env" ]; then
    # shellcheck disable=SC1090
    . "$host_env"
  fi
  local image_name="${N8CODE_IMAGE:-n8code}"
  local legacy_image_name="${N8CODE_LEGACY_IMAGE:-n8code-workspace}"
  local profile_name="${N8CODE_PROFILE:-n8code-ws}"
  local ssh_user="${N8CODE_SSH_USER:-${SUDO_USER:-n8code}}"
  local control_plane="${N8CODE_CONTROL_PLANE:-$CONTROL_PLANE}"
  control_plane="${control_plane%/}"
  # Legacy alias from hosts enrolled before the regional split.
  control_plane="${control_plane/https:\/\/api.n8code.com/https:\/\/api.sg.n8code.com}"
  local update_tmp="/var/lib/n8code/n8code-update.tar.gz"

  [ "$(id -u)" -eq 0 ] || die "Run as root: sudo n8code update"
  command -v jq >/dev/null 2>&1 || die "jq is required. Re-run the host installer."
  command -v incus >/dev/null 2>&1 || die "Incus is not installed."

  progress_event() {
    local stage="$1"
    local percent="$2"
    local done="${3:-0}"
    local total="${4:-0}"
    local speed="${5:-0}"
    local eta="${6:-0}"
    if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
      printf '%s\n' "$(jq -cn \
        --arg stage "$stage" \
        --argjson percent "$percent" \
        --argjson done "$done" \
        --argjson total "$total" \
        --argjson speed "$speed" \
        --argjson eta "$eta" \
        '{event:"progress",stage:$stage,percent:$percent,bytesDone:$done,bytesTotal:$total,speedBps:$speed,etaSeconds:$eta}')"
    fi
  }
  image_alias_for_fingerprint() {
    incus image list --format json 2>/dev/null \
      | jq -r --arg fp "$1" '.[] | select(.fingerprint == $fp) | .aliases[]?.name' 2>/dev/null \
      | head -1
  }
  stage_event() {
    local stage="$1"
    local message="${2:-}"
    if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
      printf '%s\n' "$(jq -cn --arg stage "$stage" --arg message "$message" \
        '{event:"stage",stage:$stage,message:$message}')"
    fi
  }
  fail_update() {
    local message="$1"
    if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
      printf '%s\n' "$(jq -cn --arg message "$message" '{event:"error",message:$message}')"
    fi
    die "$message"
  }

  stage_event check "Starting the host update"

  stage_event runtime "Fetching the public engine"
  fetch_engine
  local version="$IMAGE_VERSION_REPO"
  local fingerprint=""
  local host_image_version="${N8CODE_IMAGE_VERSION:-}"
  local image_alias_present=0
  incus image alias list --format csv | cut -d, -f1 | grep -qx "$image_name" && image_alias_present=1
  if [ "$scope" = "host" ]; then
    stage_event build "Host-only update: keeping workspace image ${host_image_version:-current}"
    local image_changed=0
  elif [ "$image_alias_present" = "1" ] && [ -n "$IMAGE_VERSION_REPO" ]     && [ "$host_image_version" = "$IMAGE_VERSION_REPO" ]; then
    stage_event build "Workspace image ${IMAGE_VERSION_REPO} is already built; skipping"
    local image_changed=0
  else
    stage_event build "Rebuilding the workspace image ${IMAGE_VERSION_REPO:-from source}"
    local build_log="/var/lib/n8code/image-build.log"
    mkdir -p /var/lib/n8code
    : >"$build_log"
    if ! N8CODE_IMAGE_ALIAS="$image_name" N8CODE_EXPORT_PATH="" \
      N8CODE_IMAGE_VERSION="$IMAGE_VERSION_REPO" \
      bash "${ENGINE_DIR}/scripts/build-image.sh" >"$build_log" 2>&1; then
      tail -n 40 "$build_log" >&2 || true
      fail_update "Image build failed; see ${build_log}"
    fi
    local image_changed=1
  fi
  fingerprint="$(incus image alias list --format csv | awk -F, -v n="$image_name" '$1==n{print $2; exit}')"
  if [ "$scope" != "host" ]; then
    [ -n "$fingerprint" ] || fail_update "The image build did not publish ${image_name}"
    stage_event build "Workspace image ${IMAGE_VERSION_REPO:-ready} (${fingerprint:0:12})"
  fi


  local key_file="/home/${ssh_user}/.ssh/authorized_keys"
  if [ ! -s "$key_file" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    local sudo_home
    sudo_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    [ -n "$sudo_home" ] && [ -s "$sudo_home/.ssh/authorized_keys" ] \
      && key_file="$sudo_home/.ssh/authorized_keys"
  fi
  [ -s "$key_file" ] || fail_update "No SSH public key found for ${ssh_user}"

  stage_event host "Applying the host update"
  local installer_path="${ENGINE_DIR}/install-host.sh"
  [ -f "$installer_path" ] || fail_update "The engine has no install-host.sh"
  bash "$installer_path" --update --yes \
    --ssh-pubkey-file "$key_file" \
    --ssh-user "$ssh_user" \
    --engine-dir "$ENGINE_DIR" \
    --image-name "$image_name" \
    --profile "$profile_name" \
    --image-version "$version" \
    --image-fingerprint "$fingerprint" \
    --control-plane "$control_plane" \
    || fail_update "Host installer failed"

  # Optional third module: move every workspace onto the new image. The rootfs
  # is replaced, so this only touches workspaces whose data lives in a custom
  # volume (ws-<id>-data); anything else is skipped with a clear message.
  if [ "$scope" = "all" ]; then
    local rebuilt=0 skipped=0
    for ws in $(incus list --format csv -c n | cut -d, -f1 | grep '^ws-' || true); do
      if incus config device get "$ws" data path >/dev/null 2>&1; then
        stage_event workspaces "Rebuilding ${ws} onto ${IMAGE_VERSION_REPO:-the new image}"
        incus stop "$ws" >/dev/null 2>&1 || true
        if incus rebuild "$image_name" "$ws" --force >/dev/null 2>&1; then
          incus start "$ws" >/dev/null 2>&1 || warn "Could not start ${ws}"
          rebuilt=$((rebuilt + 1))
        else
          warn "Could not rebuild ${ws}; starting it on the old rootfs"
          incus start "$ws" >/dev/null 2>&1 || true
          skipped=$((skipped + 1))
        fi
      else
        warn "${ws} keeps its rootfs: no data volume (migrate it first)"
        skipped=$((skipped + 1))
      fi
    done
    stage_event workspaces "Workspaces rebuilt=${rebuilt} skipped=${skipped}"
  fi

  # Host updates never write into a workspace rootfs. Running workspaces keep
  # their rootfs unless --scope all rebuilt them above; profile changes reach
  # them on their next start.
  progress_event done 100 0 0 0 0
  if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
    printf '%s\n' "$(jq -cn --arg version "$version" \
      --argjson restart "$([ "$image_changed" = "1" ] && echo true || echo false)" \
      '{event:"done",version:$version,restartRequired:$restart}')"
  fi
  log "n8code update complete (${version})"
  if [ "$image_changed" = "1" ]; then
    log "Restart running workspaces to use the new image."
  fi
}

