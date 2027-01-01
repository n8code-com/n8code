COMMAND="${1:-install}"
case "$COMMAND" in
  install|enroll) [ "$#" -gt 0 ] && shift ;;
  update) shift; run_update "$@"; exit 0 ;;
  uninstall|remove) shift; run_uninstall "$@"; exit 0 ;;
  enable-updates) shift; run_enable_updates "$@"; exit 0 ;;
  reboot) shift; run_reboot "$@"; exit 0 ;;
  status) run_status; exit 0 ;;
  -h|--help|help) usage; exit 0 ;;
  --*) : ;;
  *) die "Unknown command: ${COMMAND} (use --help)" ;;
esac

ASSUME_YES=0
FEATURES=""
BROWSERS=""
SWAP_GB=""
while [ $# -gt 0 ]; do
  case "$1" in
    --enroll|--token) TOKEN="${2:-}"; shift 2 ;;
    --enroll=*|--token=*) TOKEN="${1#*=}"; shift ;;
    --control-plane) CONTROL_PLANE="${2:-}"; shift 2 ;;
    --control-plane=*) CONTROL_PLANE="${1#*=}"; shift ;;
    --name) SERVER_NAME="${2:-}"; shift 2 ;;
    --name=*) SERVER_NAME="${1#*=}"; shift ;;
    --admin-cidr) ADMIN_CIDR="${2:-}"; shift 2 ;;
    --admin-cidr=*) ADMIN_CIDR="${1#*=}"; shift ;;
    --features) FEATURES="${2:-}"; shift 2 ;;
    --features=*) FEATURES="${1#*=}"; shift ;;
    --browsers) BROWSERS="${2:-}"; shift 2 ;;
    --browsers=*) BROWSERS="${1#*=}"; shift ;;
    --swap-gb) SWAP_GB="${2:-}"; shift 2 ;;
    --swap-gb=*) SWAP_GB="${1#*=}"; shift ;;
    --with-sites) FEATURES="${FEATURES:+$FEATURES,}sites"; shift ;;
    --with-display) FEATURES="${FEATURES:+$FEATURES,}display"; shift ;;
    --with-android) FEATURES="${FEATURES:+$FEATURES,}android"; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "Run as root: curl -fsSL https://get.n8code.com | sudo bash -s -- --enroll TOKEN"
[ -n "$TOKEN" ] || { usage; exit 2; }
CONTROL_PLANE="${CONTROL_PLANE%/}"

normalize_features() {
  local raw="${1:-}" token out=""
  local IFS=', '
  for token in $raw; do
    case "$token" in
      sites|display|android) ;;
      none|"") continue ;;
      *) die "Unknown feature '${token}' (expected sites, display or android)" ;;
    esac
    case ",${out}," in
      *",${token},"*) ;;
      *) [ -n "$out" ] && out="${out},${token}" || out="$token" ;;
    esac
  done
  if [ -z "$out" ]; then
    return 0
  fi
  printf '%s' "$out" | tr ',' '\n' | LC_ALL=C sort -u | paste -sd, -
}
normalize_browsers() {
  local raw="${1:-}" token out=""
  local IFS=', '
  for token in $raw; do
    case "$token" in
      firefox|chrome|edge|opera) ;;
      none|"") continue ;;
      *) die "Unknown browser '${token}' (expected firefox, chrome, edge or opera)" ;;
    esac
    case ",${out}," in
      *",${token},"*) ;;
      *) [ -n "$out" ] && out="${out},${token}" || out="$token" ;;
    esac
  done
  if [ -z "$out" ]; then
    return 0
  fi
  printf '%s' "$out" | tr ',' '\n' | LC_ALL=C sort -u | paste -sd, -
}
FEATURES="$(normalize_features "$FEATURES")"
BROWSERS="$(normalize_browsers "$BROWSERS")"
if [ -n "$BROWSERS" ] && [[ ",${FEATURES}," != *,display,* ]]; then
  die "Browsers require the display feature; pass --features display (or display,...) with --browsers"
fi
if [ -n "$SWAP_GB" ] && ! [[ "$SWAP_GB" =~ ^[0-9]+$ ]]; then
  die "Invalid --swap-gb value '${SWAP_GB}' (use an integer number of GiB, 0 to disable)"
fi

FAILURE_REPORTED=0
UI_FINISHED=0
on_exit() {
  local code=$?
  rm -f "${KEY_PATH:-}" "${ENROLL_JSON:-}" "${COMPLETE_JSON:-}" 2>/dev/null || true
  if [ "$code" -ne 0 ] && [ "$FAILURE_REPORTED" = "0" ] && [ -n "${TOKEN:-}" ]; then
    FAILURE_REPORTED=1
    local message="Installer failed with exit ${code}"
    local body
    body="$(jq -cn --arg token "$TOKEN" --arg message "$message" \
      '{token:$token,message:$message}' 2>/dev/null || true)"
    if [ -n "$body" ]; then
      curl -sS --max-time 10 -X POST "${CONTROL_PLANE}/api/fleet/enroll/fail" \
        -H 'content-type: application/json' \
        -H 'user-agent: n8code-installer' \
        --data "$body" >/dev/null 2>&1 || true
    fi
  fi
  if [ "$UI_FINISHED" = "0" ] && declare -F ui_finish >/dev/null 2>&1; then
    UI_FINISHED=1
    ui_finish "$code"
  fi
}
trap on_exit EXIT

# shellcheck disable=SC1091
. /etc/os-release
case "${ID:-}" in
  ubuntu|debian|linuxmint|pop|fedora|rhel|centos|almalinux|rocky|ol|arch|manjaro) ;;
  *)
    case " ${ID_LIKE:-} " in
      *" ubuntu "*|*" debian "*|*" fedora "*|*" rhel "*|*" arch "*) ;;
      *) die "n8code supports Ubuntu, Debian, Fedora, CentOS Stream/Alma/Rocky and Arch; found ${ID:-unknown}." ;;
    esac
    ;;
esac

case "$(uname -m)" in
  x86_64|amd64) ;;
  *) die "n8code supports x86_64 workspace hosts; this host is $(uname -m)." ;;
esac

# The installer needs curl, jq and git before it can claim the token. Install
# them quietly when the TUI is about to take over the terminal.
if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  case "${ID:-}" in
    ubuntu|debian|linuxmint|pop)
      apt-get -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT:-1800}" update >/dev/null 2>&1 || true
      apt-get -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT:-1800}" install -y --no-install-recommends ca-certificates curl git jq coreutils >/dev/null 2>&1
      ;;
    fedora|rhel|centos|almalinux|rocky|ol)
      dnf install -y ca-certificates curl git jq coreutils >/dev/null 2>&1
      ;;
    arch|manjaro)
      pacman -Sy --noconfirm ca-certificates curl git jq coreutils >/dev/null 2>&1
      ;;
    *)
      apt-get -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT:-1800}" update >/dev/null 2>&1 && apt-get -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT:-1800}" install -y --no-install-recommends ca-certificates curl git jq coreutils >/dev/null 2>&1
      ;;
  esac
fi

detect_public_ip() {
  local ip
  ip="$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  if [ -z "$ip" ]; then
    ip="$(curl -4 -fsS --max-time 8 https://ifconfig.me/ip 2>/dev/null || true)"
  fi
  if [ -z "$ip" ]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  printf '%s' "$ip"
}

HOST_IP="$(detect_public_ip)"
HOST_NAME="$(hostname -s 2>/dev/null || hostname)"
CPU_COUNT="$(nproc 2>/dev/null || echo 1)"
MEMORY_MB="$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
DISK_FREE_GB="$(df -BG /var 2>/dev/null | awk 'NR==2{gsub("G","",$4); print $4}' || echo 0)"
ARCH="$(uname -m)"
[ -n "$HOST_IP" ] || die "Could not determine the server's IP address. Pass --control-plane only after fixing networking."

if [ "${DISK_FREE_GB:-0}" -lt 10 ] 2>/dev/null; then
  warn "Only ${DISK_FREE_GB} GB free on /var. Workspace data and container images need room."
fi

if [ "$ASSUME_YES" != "1" ] && [ -t 0 ]; then
  if [ -n "$SWAP_GB" ]; then
    SWAP_SUMMARY="${SWAP_GB} GiB shared by all workspaces"
  else
    SWAP_SUMMARY="automatic (half of RAM, 2-8 GiB, shared by all workspaces)"
  fi
  cat <<EOF

This will:
  - install the Docker workspace runtime (docker 27.x + CRIU) and n8code core,
  - create the key-only n8code SSH user and SSH protection,
  - enable shared features: ${FEATURES:-none},
  - install shared desktop browsers: ${BROWSERS:-none},
  - configure shared host swap: ${SWAP_SUMMARY},
  - enroll this server (${HOST_NAME} / ${HOST_IP}) in the fleet.

EOF
  read -r -p "Continue? [y/N] " answer
  case "$answer" in y|Y|yes|YES) ;; *) die "Aborted." ;; esac
fi

# Full-screen terminal installer when attached to a TTY.
UI_INFO_LABEL="${SERVER_NAME:-$HOST_NAME}"
UI_INFO_HOST="$HOST_IP"
UI_INFO_OS="${PRETTY_NAME:-Linux}"
UI_INFO_CPU="$CPU_COUNT"
UI_INFO_MEM="$MEMORY_MB"
UI_INFO_FEATURES="${FEATURES:-none · core only}"
ui_init

ui_emit_step claim "Enrolling server"
report claim "Enrolled ${LABEL:-$HOST_NAME}" 5

ENROLL_PAYLOAD="$(jq -n \
  --arg token "$TOKEN" \
  --arg host "$HOST_IP" \
  --arg hostname "$HOST_NAME" \
  --arg os "${PRETTY_NAME:-Ubuntu}" \
  --arg arch "$ARCH" \
  --argjson cpu "$CPU_COUNT" \
  --argjson memoryMb "$MEMORY_MB" \
  --argjson diskFreeGb "${DISK_FREE_GB:-0}" \
  --arg adminCidr "$ADMIN_CIDR" \
  --arg label "$SERVER_NAME" \
  '{token:$token,host:$host,hostname:$hostname,os:$os,arch:$arch,cpu:$cpu,memoryMb:$memoryMb,diskFreeGb:$diskFreeGb,adminCidr:$adminCidr,label:$label}')"

install -d -m 0755 "$WORK_DIR"
install -d -m 0700 "$PRIVATE_DIR"
log "Claiming enrollment token"
ENROLL_HTTP="$(curl -sS --max-time 60 -o "$ENROLL_JSON" -w '%{http_code}' \
  -X POST "${CONTROL_PLANE}/api/fleet/enroll" \
  -H 'content-type: application/json' \
  -H 'user-agent: n8code-installer' \
  --data "$ENROLL_PAYLOAD" || true)"
if [ "$ENROLL_HTTP" != "200" ]; then
  cat "$ENROLL_JSON" 2>/dev/null || true
  die "Enrollment failed (HTTP ${ENROLL_HTTP:-unknown}). Create a fresh token in the n8code app."
fi

claim() {
  jq -r ".claim.$1 // empty" "$ENROLL_JSON"
}

NODE_ID="$(claim nodeId)"
PUBLIC_KEY="$(claim publicKey)"
LABEL="$(claim label)"
[ -n "$SERVER_NAME" ] && LABEL="$SERVER_NAME"
[ -n "$NODE_ID" ] && [ -n "$PUBLIC_KEY" ] \
  || die "The control plane returned an incomplete enrollment response."

# The control plane only registers the host. Everything that runs is downloaded
# from the public engine repository as text files.
log "Enrolled as ${LABEL} (${NODE_ID})"
report claim "Enrolled ${LABEL}" 5
ui_emit_step claim "Enrolled as ${LABEL}" 8

ui_emit_step runtime "Fetching n8code engine"
report runtime "Downloading the engine" 10
fetch_engine
activate_staged_release
STAGED_DISPLAY_REF="${ENGINE_COMMIT:0:12}"
[ -n "$STAGED_DISPLAY_REF" ] || STAGED_DISPLAY_REF="$ENGINE_VERSION"
ui_emit_step runtime "n8code ${STAGED_DISPLAY_REF} staged" 25

printf '%s\n' "$PUBLIC_KEY" >"$KEY_PATH"
chmod 0600 "$KEY_PATH"

INSTALL_ARGS=(--ssh-pubkey-file "$KEY_PATH" --ssh-user n8code --yes
  --engine-dir "$ENGINE_DIR"
  --engine-commit "$ENGINE_COMMIT"
  --control-plane "$CONTROL_PLANE"
  --features "$FEATURES"
  --browsers "$BROWSERS")
if [ -n "$SWAP_GB" ]; then
  INSTALL_ARGS+=(--swap-gb "$SWAP_GB")
fi
if [ -n "$ADMIN_CIDR" ]; then
  INSTALL_ARGS+=(--admin-cidr "$ADMIN_CIDR")
fi

report host "Installing the Docker runtime, n8code core and shared features" 40
ui_emit_step install "Installing host runtime, core & features" 30
log "Provisioning the host Docker runtime, n8code core and shared features (${FEATURES:-none})"
bash "$ENGINE_DIR/install-host.sh" "${INSTALL_ARGS[@]}"

# Provision the host-local relay agent credential. Written after install-host
# so the SSH user exists; the shared n8code-relay container reads it lazily.
RELAY_TOKEN="$(claim agentToken)"
RELAY_EDGES="$(claim relayEdges)"
if [ -n "$RELAY_TOKEN" ]; then
  RELAY_HOME="$(getent passwd n8code 2>/dev/null | cut -d: -f6 || true)"
  [ -n "$RELAY_HOME" ] || RELAY_HOME="/home/n8code"
  install -d -m 0700 -o n8code -g n8code "${RELAY_HOME}/.config/n8code" 2>/dev/null \
    || { mkdir -p "${RELAY_HOME}/.config/n8code"; chown n8code:n8code "${RELAY_HOME}/.config/n8code" 2>/dev/null || true; chmod 0700 "${RELAY_HOME}/.config/n8code"; }
  RELAY_ENV="${RELAY_HOME}/.config/n8code/relay.env"
  {
    printf 'N8CODE_NODE_ID=%s\n' "$NODE_ID"
    printf 'N8CODE_RELAY_TOKEN=%s\n' "$RELAY_TOKEN"
    printf 'N8CODE_RELAY_EDGES=%s\n' "$RELAY_EDGES"
  } >"$RELAY_ENV"
  chown n8code:n8code "$RELAY_ENV" 2>/dev/null || true
  chmod 0600 "$RELAY_ENV"
fi

report verify "Verifying the host" 94
ui_emit_step verify "Verifying the host"
DOCKER_VERSION="$(docker --version 2>/dev/null | sed -n 's/^Docker version \([^,]*\).*/\1/p' || true)"
IMAGE_FINGERPRINT="$(readlink "$CORE_ROOT/current" 2>/dev/null || true)"

log "Reporting the server to the fleet"
COMPLETE_PAYLOAD="$(jq -n \
  --arg token "$TOKEN" \
  --arg host "$HOST_IP" \
  --arg dockerVersion "$DOCKER_VERSION" \
  --arg imageFingerprint "$IMAGE_FINGERPRINT" \
  --arg features "$FEATURES" \
  --arg browsers "$BROWSERS" \
  '{token:$token,host:$host,dockerVersion:$dockerVersion,imageFingerprint:$imageFingerprint,features:$features,browsers:$browsers}')"
COMPLETE_HTTP="$(curl -sS --max-time 60 -o "$COMPLETE_JSON" -w '%{http_code}' \
  -X POST "${CONTROL_PLANE}/api/fleet/enroll/complete" \
  -H 'content-type: application/json' \
  -H 'user-agent: n8code-installer' \
  --data "$COMPLETE_PAYLOAD" || true)"
if [ "$COMPLETE_HTTP" != "200" ]; then
  cat "$COMPLETE_JSON" 2>/dev/null || true
  warn "The host is installed but the completion callback failed. The server will be retried by the control plane."
fi

if [ ! -x /usr/local/bin/n8code ]; then
  if [ -x "$ENGINE_DIR/n8code" ]; then
    install -m 0755 "$ENGINE_DIR/n8code" /usr/local/bin/n8code
  else
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 20 \
      https://get.n8code.com/n8code -o /usr/local/bin/n8code 2>/dev/null || true
    chmod 0755 /usr/local/bin/n8code 2>/dev/null || true
  fi
fi

rm -f "$KEY_PATH" "$ENROLL_JSON" "$COMPLETE_JSON"
report "done" "Server ready" 100
ui_emit_step verify "Server ready" 100
UI_FINISHED=1
ui_finish 0

cat <<EOF

n8code host is ready.

  Server:   ${LABEL} (${HOST_NAME} / ${HOST_IP})
  Docker:   ${DOCKER_VERSION:-see docker --version}
  Features: ${FEATURES:-none}
  Browsers: ${BROWSERS:-none}
  Core:     ${IMAGE_FINGERPRINT:-see ${CORE_ROOT}/current}

Open the n8code app or dashboard and the server will appear under Servers.
Create a workspace from it, then open the desktop or workbench.
EOF
