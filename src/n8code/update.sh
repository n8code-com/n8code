# The engine is a plain checkout of the public repository staged into
# /opt/n8code/core/releases/<id> and activated with an atomic `current`
# symlink. Running workspaces mount /opt/n8code/core read-only and resolve
# helpers through `current/...`, so switching the symlink updates every
# workspace immediately with no stop/restart/recreate.
STAGED_RELEASE_ID=""
STAGED_RELEASE_DIR=""

progress_event() {
  local stage="$1" percent="$2" done_bytes="${3:-0}" total="${4:-0}" speed="${5:-0}" eta="${6:-0}"
  if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
    printf '%s\n' "$(jq -cn \
      --arg stage "$stage" \
      --argjson percent "$percent" \
      --argjson doneBytes "$done_bytes" \
      --argjson total "$total" \
      --argjson speed "$speed" \
      --argjson eta "$eta" \
      '{event:"progress",stage:$stage,percent:$percent,bytesDone:$doneBytes,bytesTotal:$total,speedBps:$speed,etaSeconds:$eta}')"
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

restore_point_event() {
  local id="$1" created="$2"
  if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
    printf '%s\n' "$(jq -cn --arg id "$id" --arg createdAt "$created" \
      '{event:"restore_point",id:$id,createdAt:$createdAt}')"
  fi
}

RESTORE_POINT_ID=""
RESTORE_POINT_CREATED_AT=""

# Host-config restore points cover only n8code-owned host configuration.
# User workspace containers, their volumes and project data are never
# snapshotted, stopped or modified by an update.
restore_managed_paths() {
  local entry match pattern
  local root="${N8CODE_HOST_ROOT:-}"
  root="${root%/}"
  for entry in \
    etc/n8code \
    etc/sudoers.d/n8code-update \
    etc/sudoers.d/n8code-checkpoint-restore \
    usr/local/bin/n8code \
    usr/local/bin/n8code-checkpoint-restore \
    etc/fail2ban/jail.d/n8code-sshd.local \
    etc/sysctl.d/99-n8code-criu.conf \
    etc/systemd/system/n8code-zram.service \
    etc/systemd/system/docker.service.d/n8code-binder.conf \
    etc/modules-load.d/n8code-zram.conf \
    etc/modules-load.d/n8code-binder.conf \
    etc/modprobe.d/n8code-binder.conf \
    etc/tmpfiles.d/n8code-binderfs.conf \
    usr/local/lib/n8code/n8code-zram-setup.sh \
    etc/docker/daemon.json \
    etc/criu/runc.conf \
    etc/apt/sources.list.d/docker.list \
    etc/apt/keyrings/docker.asc; do
    [ -e "${root}/$entry" ] || [ -L "${root}/$entry" ] || continue
    printf '%s\n' "$entry"
  done
  for pattern in \
    "etc/systemd/system/n8code-*.service" \
    "etc/systemd/system/*.wants/n8code-*.service" \
    "etc/apt/sources.list.d/*criu*" \
    "etc/apt/keyrings/*criu*" \
    "usr/share/keyrings/*criu*"; do
    for match in "${root}"/$pattern; do
      [ -e "$match" ] || [ -L "$match" ] || continue
      printf '%s\n' "${match#"${root}/"}"
    done
  done
}

save_restore_point() {
  local points_dir="${N8CODE_RESTORE_ROOT:-$WORK_DIR/restore-points}"
  install -d -m 0700 "$points_dir" || fail_update "Could not create the host restore point directory"
  RESTORE_POINT_CREATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local id tmp
  id="$(date -u +%Y%m%dT%H%M%SZ)"
  [ -e "$points_dir/$id" ] && id="${id}-$$"
  tmp="$(mktemp -d "$points_dir/.restore-point.XXXXXX")" \
    || fail_update "Could not create a host restore point"
  chmod 0700 "$tmp"
  local -a paths=()
  mapfile -t paths < <(restore_managed_paths | LC_ALL=C sort -u)
  if [ "${#paths[@]}" -gt 0 ]; then
    local tar_root="${N8CODE_HOST_ROOT:-/}"
    tar_root="${tar_root%/}"
    [ -n "$tar_root" ] || tar_root="/"
    printf '%s\n' "${paths[@]}" >"$tmp/paths.txt"
    if ! tar -czf "$tmp/host-config.tar.gz" -C "$tar_root" "${paths[@]}"; then
      rm -rf "$tmp"
      fail_update "Could not archive the host configuration for the restore point"
    fi
  else
    : >"$tmp/paths.txt"
  fi
  local current_target previous_target
  current_target="$(readlink "$CORE_ROOT/current" 2>/dev/null || true)"
  previous_target="$(readlink "$CORE_ROOT/previous" 2>/dev/null || true)"
  if ! jq -cn \
    --arg id "$id" \
    --arg createdAt "$RESTORE_POINT_CREATED_AT" \
    --arg release "$current_target" \
    --arg previousRelease "$previous_target" \
    '{id:$id,createdAt:$createdAt,release:$release,previousRelease:$previousRelease}' \
    >"$tmp/meta.json"; then
    rm -rf "$tmp"
    fail_update "Could not write the restore point metadata"
  fi
  chmod 0600 "$tmp"/* 2>/dev/null || true
  if ! mv "$tmp" "$points_dir/$id"; then
    rm -rf "$tmp"
    fail_update "Could not store the host restore point"
  fi
  RESTORE_POINT_ID="$id"
  local old
  while IFS= read -r old; do
    [ -n "$old" ] || continue
    rm -rf "${points_dir:?}/${old:?}"
  done < <(find "$points_dir" -mindepth 1 -maxdepth 1 ! -name '.*' -printf '%f\n' 2>/dev/null | LC_ALL=C sort -r | tail -n +4)
  log "Host restore point saved: ${points_dir}/${id}"
}

latest_restore_point() {
  local points_dir="${N8CODE_RESTORE_ROOT:-$WORK_DIR/restore-points}"
  [ -d "$points_dir" ] || return 0
  find "$points_dir" -mindepth 1 -maxdepth 1 ! -name '.*' -printf '%f\n' 2>/dev/null | LC_ALL=C sort -r | head -1 || true
}

restore_host_config() {
  local id point archive
  id="$(latest_restore_point)"
  if [ -z "$id" ]; then
    log "No host restore point found; restoring the core release only"
    return 0
  fi
  point="${N8CODE_RESTORE_ROOT:-$WORK_DIR/restore-points}/$id"
  archive="$point/host-config.tar.gz"
  if [ ! -d "$point" ] || [ ! -f "$point/paths.txt" ] || [ ! -f "$archive" ]; then
    log "Restore point ${id} is incomplete; restoring the core release only"
    return 0
  fi
  local current_list snapshot_list
  current_list="$(mktemp)"
  snapshot_list="$(mktemp)"
  restore_managed_paths | LC_ALL=C sort -u >"$current_list"
  LC_ALL=C sort -u "$point/paths.txt" >"$snapshot_list"
  local root="${N8CODE_HOST_ROOT:-}"
  root="${root%/}"
  local tar_root="${root:-/}"
  local path remove_path etc_n8code
  if [ -n "$root" ]; then
    etc_n8code="$root/etc/n8code"
  else
    etc_n8code="/etc/n8code"
  fi
  # Remove managed host files created after the snapshot and replace /etc/n8code
  # so files added by the newer release do not survive the rollback.
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ -n "$root" ]; then
      remove_path="$root/$path"
    else
      remove_path="/$path"
    fi
    if [ "$path" = "etc/n8code" ]; then
      rm -rf -- "$remove_path"
    else
      rm -f -- "$remove_path"
    fi
  done < <(comm -23 "$current_list" "$snapshot_list")
  if grep -qx 'etc/n8code' "$snapshot_list"; then
    rm -rf -- "$etc_n8code"
  fi
  # Restore everything except the running CLI. The CLI is replaced atomically
  # so bash keeps reading the old inode while this rollback is still running.
  if ! tar -xzf "$archive" -C "$tar_root" --numeric-owner -p --exclude='usr/local/bin/n8code'; then
    rm -f "$current_list" "$snapshot_list"
    fail_update "Could not restore host configuration from restore point ${id}"
  fi
  if grep -qx 'usr/local/bin/n8code' "$snapshot_list"; then
    local cli_tmp
    cli_tmp="$(mktemp "${root}/usr/local/bin/.n8code-restore.XXXXXX")"
    if tar -xzf "$archive" -O 'usr/local/bin/n8code' >"$cli_tmp"; then
      chmod 0755 "$cli_tmp"
      mv -f "$cli_tmp" "${root}/usr/local/bin/n8code"
    else
      rm -f "$cli_tmp"
      rm -f "$current_list" "$snapshot_list"
      fail_update "Could not restore the n8code CLI from restore point ${id}"
    fi
  fi
  rm -f "$current_list" "$snapshot_list"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  log "Host configuration restored from restore point ${id}"
}

# Migrate a pre-release layout where the engine checkout lived directly at
# /opt/n8code/core. The stable core directory inode (mounted by running
# workspaces) must stay intact; only its contents move under releases/.
ensure_core_layout() {
  install -d -m 0755 "$CORE_ROOT" "$CORE_ROOT/releases" "$CORE_ROOT/toolchains"
  # Releases staged before the mktemp mode fix can still be 0700, and
  # workspaces read helpers through `current`. Repair every release directory
  # (including `previous`, used by rollback) before anything is activated.
  local release
  for release in "$CORE_ROOT"/releases/*; do
    if [ -d "$release" ] && [ ! -L "$release" ]; then
      chmod 0755 "$release" 2>/dev/null || true
    fi
  done
  if [ ! -L "$CORE_ROOT/current" ] && [ -d "$CORE_ROOT/.git" ]; then
    log "Migrating legacy core checkout into staged releases layout"
    local legacy_rel
    legacy_rel="releases/legacy-$(date -u +%Y%m%d%H%M%S)"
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

published_engine_commit() {
  local manifest ref
  manifest="$(curl -fsSL --max-time 15 "$MANIFEST_URL" 2>/dev/null || true)"
  [ -n "$manifest" ] || return 0
  ref="$(printf '%s' "$manifest" | jq -r '.engine // empty' 2>/dev/null || true)"
  case "$ref" in
    *[!0-9a-fA-F]*) return 0 ;;
  esac
  [ "${#ref}" -eq 40 ] || return 0
  printf '%s' "$ref" | tr '[:upper:]' '[:lower:]'
}

fetch_engine() {
  install -d -m 0755 "$WORK_DIR"
  report runtime "Fetching the public engine" 10
  ensure_core_layout
  local releases_dir="$CORE_ROOT/releases"
  local staging engine_ref pinned=0
  staging="$(mktemp -d "$releases_dir/.staging.XXXXXX")"
  engine_ref="$(published_engine_commit)"
  if [ -n "$engine_ref" ]; then
    log "Staging the published engine commit ${engine_ref:0:12}"
    if git -C "$staging" init -q \
      && git -C "$staging" remote add origin "$REPO_URL" \
      && git -C "$staging" fetch --depth 1 origin "$engine_ref" >/dev/null 2>&1 \
      && git -C "$staging" checkout -q FETCH_HEAD; then
      pinned=1
    else
      rm -rf "$staging"
      staging="$(mktemp -d "$releases_dir/.staging.XXXXXX")"
      log "warning: could not fetch published engine commit ${engine_ref:0:12}; using ${REPO_URL} HEAD"
    fi
  fi
  if [ "$pinned" != "1" ]; then
    log "Cloning ${REPO_URL} into a staged release"
    if ! git clone --depth 1 "$REPO_URL" "$staging" >/dev/null 2>&1; then
      rm -rf "$staging"
      die "Could not clone ${REPO_URL}"
    fi
  fi
  ENGINE_COMMIT="$(git -C "$staging" rev-parse HEAD 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
  ENGINE_VERSION="$(jq -r '.version // empty' "$staging/version.json" 2>/dev/null || true)"
  [ -n "$ENGINE_VERSION" ] || ENGINE_VERSION="$(git -C "$staging" rev-parse --short HEAD 2>/dev/null || true)"
  [ -n "$ENGINE_VERSION" ] || ENGINE_VERSION="unknown"

  local required
  for required in \
    n8code install-host.sh \
    scripts/n8code-core-setup.sh scripts/n8code-php-toolchain.sh \
    scripts/n8code-shared-containers.sh \
    scripts/n8code-sites.sh scripts/n8code-ui.sh \
    scripts/docker-host-setup.sh \
    scripts/n8code-android.sh scripts/n8code-android-binder.sh \
    scripts/n8code-mirrors.sh \
    scripts/workspace-bundles.sh workspace/dev/Dockerfile \
    workspace/dev/desktop-runtime-packages.txt \
    infra/apparmor/n8code-userns infra/seccomp/n8code-userns.json \
    workspace/site/Dockerfile workspace/relay/Dockerfile workspace/relay/agent.mjs \
    workspace/relay/lib/config.mjs workspace/relay/lib/ssh-master.mjs \
    workspace/edge/lib/proxy.mjs workspace/edge/lib/routes.mjs; do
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
    || ! bash -n "$staging/scripts/n8code-php-toolchain.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/n8code-shared-containers.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/n8code-sites.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/n8code-ui.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/docker-host-setup.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/n8code-android.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/n8code-android-binder.sh" >/dev/null 2>&1 \
    || ! bash -n "$staging/scripts/n8code-mirrors.sh" >/dev/null 2>&1; then
    rm -rf "$staging"
    die "Engine release validation failed: shell syntax error"
  fi

  local stamp safe_version release_id release_dir
  stamp="$(date -u +%Y%m%d%H%M%S)"
  safe_version="$(printf '%s' "${ENGINE_COMMIT:-$ENGINE_VERSION}" | cut -c1-12 | tr -c 'A-Za-z0-9._-' '-')"
  [ -n "$safe_version" ] || safe_version="unknown"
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
  local display_ref="${ENGINE_COMMIT:-$ENGINE_VERSION}"
  log "Engine ${display_ref:0:12} staged at ${release_dir}"
}

run_update() {
  # One host mutation at a time across update, rollback, reboot and uninstall.
  mkdir -p /run/lock
  exec 9>/run/lock/n8code-host.lock
  flock -n 9 || die "Another n8code host operation is already running"
  # --scope and the legacy --host-only/--all flags are accepted for sudoers
  # compatibility; Docker hosts always run the same full in-place core update.
  local rollback=0 _scope="" features_arg="" features_set=0
  local browsers_arg="" browsers_set=0 swap_gb_arg="" swap_gb_set=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --rollback) rollback=1; shift ;;
      --scope) _scope="${2:-}"; shift 2 ;;
      --scope=*) _scope="${1#*=}"; shift ;;
      --features) features_arg="${2:-}"; features_set=1; shift 2 ;;
      --features=*) features_arg="${1#*=}"; features_set=1; shift ;;
      --browsers) browsers_arg="${2:-}"; browsers_set=1; shift 2 ;;
      --browsers=*) browsers_arg="${1#*=}"; browsers_set=1; shift ;;
      --swap-gb) swap_gb_arg="${2:-}"; swap_gb_set=1; shift 2 ;;
      --swap-gb=*) swap_gb_arg="${1#*=}"; swap_gb_set=1; shift ;;
      --host-only) _scope="host"; shift ;;
      --all) _scope="all"; shift ;;
      *) die "Unknown option: $1 (use --help)" ;;
    esac
  done
  local host_env
  host_env="$(find_host_env)"
  local saved_features="" saved_browsers="" saved_swap=""
  if [ -f "$host_env" ]; then
    saved_features="$(grep -E '^N8CODE_FEATURES=' "$host_env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true)"
    saved_browsers="$(grep -E '^N8CODE_BROWSERS=' "$host_env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true)"
    saved_swap="$(grep -E '^N8CODE_SWAP_GB=' "$host_env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true)"
    # shellcheck disable=SC1090
    . "$host_env"
  fi
  local features="$features_arg"
  # `--features ""` explicitly clears shared features; only an omitted flag
  # falls back to the saved/installed selection.
  if [ "$features_set" = "1" ]; then
    [ -n "$features" ] || features="none"
  else
    features="${N8CODE_FEATURES:-$saved_features}"
  fi
  local browsers="$browsers_arg"
  # `--browsers none` explicitly clears desktop browsers; omitted preserves.
  if [ "$browsers_set" = "1" ]; then
    [ -n "$browsers" ] || browsers="none"
  else
    browsers="${N8CODE_BROWSERS:-$saved_browsers}"
  fi
  local swap_gb=""
  if [ "$swap_gb_set" = "1" ]; then
    swap_gb="$swap_gb_arg"
  else
    swap_gb="${N8CODE_SWAP_GB:-$saved_swap}"
  fi
  if [ -n "$swap_gb" ] && ! [[ "$swap_gb" =~ ^[0-9]+$ ]]; then
    die "Invalid --swap-gb value '${swap_gb}' (use an integer number of GiB)"
  fi
  local ssh_user="${N8CODE_SSH_USER:-${SUDO_USER:-n8code}}"
  local control_plane="${N8CODE_CONTROL_PLANE:-$CONTROL_PLANE}"
  control_plane="${control_plane%/}"
  control_plane="${control_plane/https:\/\/api.sg.n8code.com/https:\/\/api.n8code.com}"
  control_plane="${control_plane/https:\/\/api.eu.n8code.com/https:\/\/api.n8code.com}"
  control_plane="${control_plane/https:\/\/api.us.n8code.com/https:\/\/api.n8code.com}"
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
    restore_host_config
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
  stage_event restore-point "Saving host restore point"
  save_restore_point
  restore_point_event "$RESTORE_POINT_ID" "$RESTORE_POINT_CREATED_AT"
  stage_event runtime "Fetching the public engine"
  fetch_engine
  local version="$ENGINE_VERSION"
  [ -n "$ENGINE_COMMIT" ] && version="${ENGINE_COMMIT:0:12}"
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
    --engine-commit "$ENGINE_COMMIT"
    --image-version "$version"
    --image-fingerprint "$fingerprint"
    --control-plane "$control_plane"
  )
  if [ -n "$features" ]; then
    installer_args+=(--features "$features")
  fi
  if [ -n "$browsers" ]; then
    installer_args+=(--browsers "$browsers")
  else
    installer_args+=(--browsers "")
  fi
  if [ -n "$swap_gb" ]; then
    installer_args+=(--swap-gb "$swap_gb")
  fi
  local previous_active_version="" previous_active_commit=""
  if [ -f /etc/n8code/host.env ]; then
    previous_active_version="$(grep -E '^N8CODE_ENGINE_VERSION=' /etc/n8code/host.env 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true)"
    previous_active_commit="$(grep -E '^N8CODE_ENGINE_COMMIT=' /etc/n8code/host.env 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true)"
  fi
  bash "$installer_path" "${installer_args[@]}" || fail_update "Host installer failed"

  # Atomic activation: existing workspaces already mount /opt/n8code/core
  # read-only and resolve helper paths through current/...
  stage_event activate "Activating core release ${STAGED_RELEASE_ID}"
  if ! activate_staged_release; then
    # Do not leave host.env claiming the new release while `current` still
    # points at the old one.
    if [ -f /etc/n8code/host.env ]; then
      if [ -n "$previous_active_version" ]; then
        sed -i "s/^N8CODE_ENGINE_VERSION=.*/N8CODE_ENGINE_VERSION=${previous_active_version}/" /etc/n8code/host.env 2>/dev/null || true
      fi
      if [ -n "$previous_active_commit" ]; then
        sed -i "s/^N8CODE_ENGINE_COMMIT=.*/N8CODE_ENGINE_COMMIT=${previous_active_commit}/" /etc/n8code/host.env 2>/dev/null || true
      fi
    fi
    fail_update "Could not activate the staged core release"
  fi
  stage_event finalize "Verifying the updated host"

  if [ "$docker_runtime" = "1" ]; then
    progress_event "done" 100 0 0 0 0
    if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
      printf '%s\n' "$(jq -cn --arg version "$version" \
        '{event:"done",version:$version,restartRequired:false}')"
    fi
    log "n8code update complete (${version})"
    return 0
  fi

  progress_event "done" 100 0 0 0 0
  if [ "${N8CODE_UPDATE_PROGRESS:-0}" = "1" ] || [ ! -t 1 ]; then
    printf '%s\n' "$(jq -cn --arg version "$version" \
      --argjson restart "$([ "$image_changed" = "1" ] && echo true || echo false)" \
      '{event:"done",version:$version,restartRequired:$restart}')"
  fi
  log "n8code update complete (${version})"
}
