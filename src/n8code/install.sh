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
    --yes|-y) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "Run as root: curl -fsSL https://get.n8code.com | sudo bash -s -- --enroll TOKEN"
[ -n "$TOKEN" ] || { usage; exit 2; }
CONTROL_PLANE="${CONTROL_PLANE%/}"

FAILURE_REPORTED=0
on_error() {
  local code=$?
  rm -f "${KEY_PATH:-}" "${ENROLL_JSON:-}" "${COMPLETE_JSON:-}" 2>/dev/null || true
  if [ "$code" -ne 0 ] && [ -n "${TOKEN:-}" ] && [ "$FAILURE_REPORTED" = "0" ]; then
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
  exit "$code"
}
trap on_error ERR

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
  *) die "The workspace image is amd64; this host is $(uname -m). Use an x86_64 server." ;;
esac

log "Installing n8code on ${PRETTY_NAME:-Ubuntu} ($(uname -r))"

if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  case "${ID:-}" in
    ubuntu|debian|linuxmint|pop)
      apt-get update
      apt-get install -y --no-install-recommends ca-certificates curl git jq coreutils ;;
    fedora|rhel|centos|almalinux|rocky|ol)
      dnf install -y ca-certificates curl git jq coreutils ;;
    arch|manjaro)
      pacman -Sy --noconfirm ca-certificates curl git jq coreutils ;;
    *)
      apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git jq coreutils ;;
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
  warn "Only ${DISK_FREE_GB} GB free on /var. The workspace pool needs room for the image and project data."
fi

if [ "$ASSUME_YES" != "1" ] && [ -t 0 ]; then
  cat <<EOF

This will:
  - install the host runtime (Docker workspace runtime + CRIU, and Incus for shared/site containers),
  - install n8code core and its shared toolchains on the host,
  - create the key-only n8code SSH user,
  - enroll this server (${HOST_NAME} / ${HOST_IP}) in the fleet.

EOF
  read -r -p "Continue? [y/N] " answer
  case "$answer" in y|Y|yes|YES) ;; *) die "Aborted." ;; esac
fi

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

report runtime "Downloading the engine" 10
fetch_engine
activate_staged_release

printf '%s\n' "$PUBLIC_KEY" >"$KEY_PATH"
chmod 0600 "$KEY_PATH"

INSTALL_ARGS=(--ssh-pubkey-file "$KEY_PATH" --ssh-user n8code --yes
  --engine-dir "$ENGINE_DIR"
  --control-plane "$CONTROL_PLANE")
# Legacy Incus workspace images are removed; Docker workspaces use n8code core
# and the dev base image built on demand. Incus only hosts site/edge containers.
INSTALL_ARGS+=(--no-image)

report host "Installing the host runtime and n8code core" 40
log "Provisioning the host Docker runtime, n8code core and shared containers"
if [ -n "$ADMIN_CIDR" ]; then
  INSTALL_ARGS+=(--admin-cidr "$ADMIN_CIDR")
fi
bash "$ENGINE_DIR/install-host.sh" "${INSTALL_ARGS[@]}"
report verify "Verifying the host" 94

INCUS_VERSION="$(incus version 2>/dev/null | head -1 | awk '{print $NF}' || true)"
IMAGE_FINGERPRINT="$(readlink "$CORE_ROOT/current" 2>/dev/null || true)"

log "Reporting the server to the fleet"
report verify "Reporting the server" 97
COMPLETE_PAYLOAD="$(jq -n \
  --arg token "$TOKEN" \
  --arg host "$HOST_IP" \
  --arg incusVersion "$INCUS_VERSION" \
  --arg imageFingerprint "$IMAGE_FINGERPRINT" \
  '{token:$token,host:$host,incusVersion:$incusVersion,imageFingerprint:$imageFingerprint}')"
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
report done "Server ready" 100

cat <<EOF

n8code host is ready.

  Server:  ${LABEL} (${HOST_NAME} / ${HOST_IP})
  Incus:   ${INCUS_VERSION:-see incus version}
  Core:    ${IMAGE_FINGERPRINT:-see ${CORE_ROOT}/current}

Open the n8code app or dashboard and the server will appear under Servers.
Create a workspace from it, then open the desktop or workbench.
EOF
