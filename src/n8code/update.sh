# The engine is a plain checkout of the public repository staged into
# /opt/n8code/core/releases/<id> and activated with an atomic `current`
# symlink. Running workspaces mount /opt/n8code/core read-only and resolve
# helpers through `current/...`, so switching the symlink updates every
# workspace immediately with no stop/restart/recreate.
STAGED_RELEASE_ID=""
STAGED_RELEASE_DIR=""

progress_event() {
  local stage="$1" percent="$2" done="${3:-0}" total="${4:-0}" speed="${5:-0}" eta="${6:-0}"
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

stage_event() {
  local stage="$1" message="${2:-}"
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

# Migrate a pre-release layout where the engine checkout lived directly at
# /opt/n8code/core. The stable core directory inode (mounted by running
# workspaces) must stay intact; only its contents move under releases/.
ensure_core_layout() {
  install -d -m 0755 "$CORE_ROOT" "$CORE_ROOT/releases" "$CORE_ROOT/toolchains"
  if [ ! -L "$CORE_ROOT/current" ] && [ -d "$CORE_ROOT/.git" ]; then
    log "Migrating legacy core checkout into staged releases layout"
    local legacy_rel="releases/legacy-$(date -u +%Y%m%d%H%M%S)"
    install -d -m 0755 "$CORE_ROOT/$legacy_rel"
    local entry base
    for entry in "$CORE_ROOT"/* "$CORE_ROOT"/.[!.]* "$CORE_ROOT"/..?*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      base="${entry##*/}"
      case "$base" in toolchains|releases|current|previous) continue ;; esac
      mv "$entry" "$CORE_ROOT/$legacy_rel/"
    done
    ln -s "$legacy_rel" "$CORE_ROOT/.current.$$"
    mv -Tf "$CORE_ROOT/.current.$$" "$CORE_ROOT/current"
  fi
}

activate_staged_release() {
  [ -n "${STAGED_RELEASE_ID:-}" ] || die "No staged release to activate"
  local old_target tmp
  old_target="$(readlink "$CORE_ROOT/current" 2>/dev/null || true)"
  tmp="$CORE_ROOT/.current.$$"
  ln -s "releases/$STAGED_RELEASE_ID" "$tmp"
  mv -Tf "$tmp" "$CORE_ROOT/current"
  if [ -n "$old_target" ] && [ "$old_target" != "releases/$STAGED_RELEASE_ID" ]; then
    tmp="$CORE_ROOT/.previous.$$"
    ln -s "$old_target" "$tmp"
    mv -Tf "$tmp" "$CORE_ROOT/previous"
  fi
  ENGINE_DIR="$CORE_ROOT/current"
  log "n8code core release $STAGED_RELEASE_ID is active"
}

# Fresh installs call fetch_engine then activate before install-host.
require_staged_release_path() {
  [ -n "${STAGED_RELEASE_DIR:-}" ] || die "No staged release directory"
  printf '%s\n' "$STAGED_RELEASE_DIR"
}

fetch_engine() {
  install -d -m 0755 "$WORK_DIR"
  report runtime "Fetching the public engine" 10
  ensure_core_layout
  local releases_dir="$CORE_ROOT/releases"
  local staging
  staging="$(mktemp -d "$releases_dir/.staging.XXXXXX")"
  log "Cloning ${REPO_URL} into a staged release"
  if ! git clone --depth 1 "$REPO_URL" "$staging" >/dev/null 2>&1; then
    rm -rf "$staging"
    die "Could not clone ${REPO_URL}"
  fi
  ENGINE_VERSION="$(jq -r '.version // empty' "$staging/version.json" 2>/dev/null || true)"
  IMAGE_VERSION_REPO="$(jq -r '.image // empty' "$staging/version.json" 2>/dev/null || true)"
  [ -n "$ENGINE_VERSION" ] || ENGINE_VERSION="$(git -C "$staging" rev-parse --short HEAD 2>/dev/null || true)"
  [ -n "$ENGINE_VERSION" ] || ENGINE_VERSION="unknown"

  local required
  for required in \
    n8code install-host.sh \
    scripts/n8code-core-setup.sh scripts/n8code-shared-containers.sh \
    scripts/n8code-android.sh scripts/n8code-android-binder.sh \
    scripts/workspace-bundles.sh workspace/dev/Dockerfile; do
    if [ ! -f "$staging/$required" ]; then
      rm -rf "$staging"
      die "Engine release validation failed: missing ${required}"
    fi
  done
  chmod 0755 "$staging/n8code" "$staging/install-host.sh" 2>/dev/null || true
  find "$staging/scripts" -name '*.sh' -exec chmod 0755 {} + 2>/dev/null || true
  if ! bash -n "$staging/n8code" >/dev/null 2>&1 \
    || ! bash -n "$staging/install-host.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/n8code-core-setup.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/n8code-android.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/n8code-android-binder.sh" >/dev/null 2>&1; then
    rm -rf "$staging"
    die "Engine release validation failed: shell syntax error"
  fi

  local stamp safe_version release_id release_dir
  stamp="$(date -u +%Y%m%d%H%M%S)"
  safe_version="$(printf '%s' "$ENGINE_VERSION" | tr -c 'A-Za-z0-9._-' '-')"
  release_id="${stamp}-${safe_version}"
  release_dir="$releases_dir/$release_id"
  if [ -e "$release_dir" ]; then
    release_id="${release_id}-$$"
    release_dir="$releases_dir/$release_id"
  fi
  mv "$staging" "$release_dir"
  # mktemp -d creates the staging directory 0700. Workspace containers and
  # the host user read release files through /opt/n8code/core/current, so the
  # active release directory must be traversable by non-root users.
  chmod 0755 "$release_dir"
  STAGED_RELEASE_ID="$release_id"
  STAGED_RELEASE_DIR="$release_dir"
  report build "Core release ${release_id} staged" 35
  log "Engine ${ENGINE_VERSION:0:12} staged at ${release_dir}"
}

run_update() {
  local rollback=0 scope=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --rollback) rollback=1; shift ;;
      --scope) scope="${2:-}"; shift 2 ;;
      --scope=*) scope="${1#*=}"; shift ;;
      --host-only) scope="host"; shift ;;
      --all) scope="all"; shift ;;
      *) shift ;;
    esac
  done
  local host_env
  host_env="$(find_host_env)"
  if [ -f "$host_env" ]; then
    # shellcheck disable=SC1090
    . "$host_env"
  fi
  local image_name="${N8CODE_IMAGE:-n8code}"
  local profile_name="${N8CODE_PROFILE:-n8code-ws}"
  local ssh_user="${N8CODE_SSH_USER:-${SUDO_USER:-n8code}}"
  local control_plane="${N8CODE_CONTROL_PLANE:-$CONTROL_PLANE}"
  control_plane="${control_plane%/}"
  control_plane="${control_plane/https:\/\/api.n8code.com/https:\/\/api.sg.n8code.com}"
  local docker_runtime=0
  [ "${N8CODE_DOCKER_RUNTIME:-0}" = "1" ] && docker_runtime=1
  CORE_ROOT="${N8CODE_CORE_ROOT:-/opt/n8code/core}"
  ENGINE_DIR="$CORE_ROOT/current"

  [ "$(id -u)" -eq 0 ] || die "Run as root: sudo n8code update"
  command -v jq >/dev/null 2>&1 || die "jq is required. Re-run the host installer."
  command -v git >/dev/null 2>&1 || die "git is required. Re-run the host installer."

  if [ "$rollback" = "1" ]; then
    ensure_core_layout
    local prev_target cur_target tmp
    prev_target="$(readlink "$CORE_ROOT/previous" 2>/dev/null || true)"
    cur_target="$(readlink "$CORE_ROOT/current" 2>/dev/null || true)"
    [ -n "$prev_target" ] || die "No previous core release to roll back to"
    [ -d "$CORE_ROOT/$prev_target" ] || die "Previous core release directory is missing: $prev_target"
    tmp="$CORE_ROOT/.current.$$"
    ln -s "$prev_target" "$tmp"
    mv -Tf "$tmp" "$CORE_ROOT/current"
    if [ -n "$cur_target" ]; then
      tmp="$CORE_ROOT/.previous.$$"
      ln -s "$cur_target" "$tmp"
      mv -Tf "$tmp" "$CORE_ROOT/previous"
    fi
    log "Rolled back n8code core to ${prev_target}"
    printf '%s\n' "$(jq -cn --arg version "$prev_target" '{event:"done",version:$version,restartRequired:false}')"
    return 0
  fi

  stage_event check "Starting the host update"
  stage_event runtime "Fetching the public engine"
  fetch_engine
  local version="$ENGINE_VERSION"
  local fingerprint=""
  local image_changed=0

  local key_file="/home/${ssh_user}/.ssh/authorized_keys"
  if [ ! -s "$key_file" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    local sudo_home
    sudo_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    [ -n "$sudo_home" ] && [ -s "$sudo_home/.ssh/authorized_keys" ] \
      && key_file="$sudo_home/.ssh/authorized_keys"
  fi
  [ -s "$key_file" ] || fail_update "No SSH public key found for ${ssh_user}"

  stage_event build "Validating and preparing core release ${version}"
  stage_event host "Applying the host update"
  local installer_path="${STAGED_RELEASE_DIR}/install-host.sh"
  [ -f "$installer_path" ] || fail_update "The staged engine has no install-host.sh"
  local -a installer_args=(
    --update --yes
    --ssh-pubkey-file "$key_file"
    --ssh-user "$ssh_user"
    --engine-dir "$STAGED_RELEASE_DIR"
    --image-name "$image_name"
    --profile "$profile_name"
    --image-version "$version"
    --image-fingerprint "$fingerprint"
    --control-plane "$control_plane"
    --no-image
  )
  bash "$installer_path" "${installer_args[@]}" || fail_update "Host installer failed"

  # Atomic activation: existing workspaces already mount /opt/n8code/core
  # read-only and resolve helper paths through current/...
  stage_event build "Activating core release ${STAGED_RELEASE_ID}"
  activate_staged_release

  if [ "$docker_runtime" = "1" ]; then
    progress_event done 100 0 0 0 0
    if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
      printf '%s\n' "$(jq -cn --arg version "$version" \
        '{event:"done",version:$version,restartRequired:false}')"
    fi
    log "n8code update complete (${version})"
    return 0
  fi

  progress_event done 100 0 0 0 0
  if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
    printf '%s\n' "$(jq -cn --arg version "$version" \
      --argjson restart "$([ "$image_changed" = "1" ] && echo true || echo false)" \
      '{event:"done",version:$version,restartRequired:$restart}')"
  fi
  log "n8code update complete (${version})"
}
