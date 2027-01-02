#!/usr/bin/env bash
# N8code Windows KVM runtime, installed inside a workspace as
# /usr/local/bin/n8code-windows.
#
# The VM is headless: RDP is the desktop, forwarded to 127.0.0.1:<rdpPort> by
# QEMU user networking (default 13389 -> guest 3389). The base image is
# read-only; every workspace boots its own qcow2 overlay.
#
# Commands:
#   status [--json]                       print JSON status
#   start [--memory MB] [--cpus N] [--rdp-port P]
#   stop                                  graceful powerdown, then quit
#   reset                                 stop and delete the overlay disk
#   view                                  start KasmVNC + xfreerdp viewer
#   rdp                                   print RDP connection JSON
#   logs                                  tail the guest COM1 serial log
set -uo pipefail

WINDOWS_DIR="${N8CODE_WINDOWS_DIR:-/home/dev/.n8code/windows}"
BASE_IMAGE="${N8CODE_WINDOWS_BASE_IMAGE:-$WINDOWS_DIR/windows-base.qcow2}"
OVERLAY_IMAGE="${N8CODE_WINDOWS_OVERLAY_IMAGE:-$WINDOWS_DIR/windows-overlay.qcow2}"
STATE_DIR="${N8CODE_WINDOWS_STATE_DIR:-$WINDOWS_DIR/run}"
RDP_PORT="${N8CODE_WINDOWS_RDP_PORT:-13389}"
MEMORY_MB="${N8CODE_WINDOWS_MEMORY_MB:-3072}"
CPUS="${N8CODE_WINDOWS_CPUS:-2}"
QEMU_BIN="${N8CODE_QEMU_BIN:-qemu-system-x86_64}"
QEMU_IMG="${N8CODE_QEMU_IMG:-qemu-img}"
FREERDP_BIN="${N8CODE_FREERDP_BIN:-}"
PANEL_DISPLAY="${N8CODE_WINDOWS_PANEL_DISPLAY:-:3}"
PANEL_PORT="${N8CODE_WINDOWS_PANEL_PORT:-6094}"
PANEL_WIDTH="${N8CODE_WINDOWS_PANEL_WIDTH:-1280}"
PANEL_HEIGHT="${N8CODE_WINDOWS_PANEL_HEIGHT:-800}"
CREDENTIALS_FILE="$WINDOWS_DIR/credentials.json"
IMAGE_META="$WINDOWS_DIR/image.json"
PID_FILE="$STATE_DIR/qemu.pid"
MONITOR_SOCK="$STATE_DIR/monitor.sock"
SERIAL_LOG="$STATE_DIR/serial.log"
LAUNCH_LOG="$STATE_DIR/qemu-launch.log"
LOG_DIR="$STATE_DIR/logs"
KASMVNC_PID="$STATE_DIR/kasmvnc-panel.pid"
FREERDP_PID="$STATE_DIR/xfreerdp.pid"

# Everything runs as dev (same convention as n8code-android). Preserve the
# supported env overrides across the runuser re-exec.
if [ "$(id -u)" -eq 0 ] && id -u dev >/dev/null 2>&1; then
  exec runuser -u dev -- env \
    HOME=/home/dev \
    PATH="$PATH" \
    N8CODE_WINDOWS_DIR="$WINDOWS_DIR" \
    N8CODE_WINDOWS_BASE_IMAGE="$BASE_IMAGE" \
    N8CODE_WINDOWS_OVERLAY_IMAGE="$OVERLAY_IMAGE" \
    N8CODE_WINDOWS_STATE_DIR="$STATE_DIR" \
    N8CODE_WINDOWS_RDP_PORT="$RDP_PORT" \
    N8CODE_WINDOWS_MEMORY_MB="$MEMORY_MB" \
    N8CODE_WINDOWS_CPUS="$CPUS" \
    N8CODE_QEMU_BIN="$QEMU_BIN" \
    N8CODE_QEMU_IMG="$QEMU_IMG" \
    N8CODE_FREERDP_BIN="$FREERDP_BIN" \
    N8CODE_WINDOWS_PANEL_DISPLAY="$PANEL_DISPLAY" \
    N8CODE_WINDOWS_PANEL_PORT="$PANEL_PORT" \
    N8CODE_WINDOWS_PANEL_WIDTH="$PANEL_WIDTH" \
    N8CODE_WINDOWS_PANEL_HEIGHT="$PANEL_HEIGHT" \
    "$0" "$@"
fi

log() { printf '%s\n' "$*" >&2; }

json_escape() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "${1:-}" | jq -Rs . | sed 's/^"//; s/"$//'
    return
  fi
  printf '%s' "${1:-}" |
    tr -d '\r' |
    sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' |
    tr '\n' ' '
}

json_string_or_null() {
  if [ -n "${1:-}" ]; then
    printf '"%s"' "$(json_escape "$1")"
  else
    printf 'null'
  fi
}

json_field() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 0
  if command -v jq >/dev/null 2>&1; then
    jq -r --arg key "$key" '.[$key] // empty' "$file" 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); v = d.get(sys.argv[2]); print("" if v is None else v)' \
      "$file" "$key" 2>/dev/null
  fi
}

is_uint() {
  case "${1:-}" in
    '' | *[!0-9]*) return 1 ;;
  esac
}

pid_alive() {
  [ -f "$1" ] || return 1
  local pid
  pid="$(cat "$1" 2>/dev/null)" || return 1
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null
}

port_open() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    grep -qE "[:.]${port}$" < <(ss -ltn 2>/dev/null | awk '{print $4}')
    return
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$port" <<'PY'
import socket
import sys

sock = socket.socket()
sock.settimeout(0.5)
try:
    sock.connect(("127.0.0.1", int(sys.argv[1])))
    sys.exit(0)
except OSError:
    sys.exit(1)
finally:
    sock.close()
PY
    return
  fi
  (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null
}

mem_available_mb() {
  awk '/^MemAvailable:/{printf "%d", $2 / 1024; exit}' /proc/meminfo 2>/dev/null
}

image_ready() {
  [ -f "$BASE_IMAGE" ]
}

qemu_available() {
  command -v "$QEMU_BIN" >/dev/null 2>&1 && command -v "$QEMU_IMG" >/dev/null 2>&1
}

kvm_gid() {
  stat -c %g /dev/kvm 2>/dev/null || printf '0'
}

kvm_group_name() {
  getent group "$(kvm_gid)" 2>/dev/null | cut -d: -f1 || true
}

# Run a command as dev with the kvm group when dev cannot open /dev/kvm
# directly. A numeric supplementary group via setpriv avoids requiring the
# host's gid to exist in the container's /etc/group.
with_kvm_group() {
  local gid
  gid="$(kvm_gid)"
  if command -v setpriv >/dev/null 2>&1; then
    sudo -n setpriv --reuid=dev --regid=dev \
      --groups="$(id -g),$gid" --inh-caps=-all "$@"
    return
  fi
  local group_name
  group_name="$(kvm_group_name)"
  if [ -n "$group_name" ]; then
    sudo -n -u dev -g "$group_name" "$@"
    return
  fi
  return 1
}

kvm_access() {
  [ -c /dev/kvm ] || return 1
  if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    return 0
  fi
  command -v sudo >/dev/null 2>&1 || return 1
  sudo -n true >/dev/null 2>&1 || return 1
  with_kvm_group test -r /dev/kvm >/dev/null 2>&1 &&
    with_kvm_group test -w /dev/kvm >/dev/null 2>&1
}

run_qemu() {
  local qemu_path="$1"
  shift
  if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    "$qemu_path" "$@"
    return
  fi
  with_kvm_group env HOME="$HOME" "$qemu_path" "$@"
}

stop_pid_file() {
  local file="$1"
  [ -f "$file" ] || return 0
  local pid
  pid="$(cat "$file" 2>/dev/null)" || true
  if [ -n "${pid:-}" ]; then
    kill "$pid" 2>/dev/null || true
  fi
  rm -f "$file"
}

freerdp_path() {
  if [ -n "$FREERDP_BIN" ] && command -v "$FREERDP_BIN" >/dev/null 2>&1; then
    command -v "$FREERDP_BIN"
    return 0
  fi
  if command -v xfreerdp >/dev/null 2>&1; then
    command -v xfreerdp
    return 0
  fi
  if command -v xfreerdp3 >/dev/null 2>&1; then
    command -v xfreerdp3
    return 0
  fi
  return 1
}

viewer_tools_ready() {
  command -v kasmvncserver >/dev/null 2>&1 && freerdp_path >/dev/null 2>&1
}

# After a workspace rebuild the home volume (baked image + overlays) survives
# but QEMU/KasmVNC/xfreerdp packages in the container rootfs do not. Reinstall
# them through the bake script's --deps-only mode when it is available.
ensure_runtime_deps() {
  local need_viewer="$1"
  local missing=0
  if ! qemu_available; then
    missing=1
  fi
  if [ "$need_viewer" = "1" ] && ! viewer_tools_ready; then
    missing=1
  fi
  [ "$missing" = "1" ] || return 0
  if [ -x /usr/local/bin/n8code-windows-bake ] &&
    command -v sudo >/dev/null 2>&1 &&
    sudo -n true >/dev/null 2>&1; then
    sudo -n /usr/local/bin/n8code-windows-bake --deps-only >/dev/null 2>&1 || true
  fi
}

xdpyinfo_ready() {
  if command -v xdpyinfo >/dev/null 2>&1; then
    xdpyinfo -display "$PANEL_DISPLAY" >/dev/null 2>&1
  else
    [ -S "/tmp/.X11-unix/X${PANEL_DISPLAY#:}" ]
  fi
}

ensure_panel_kasmvnc() {
  if port_open "$PANEL_PORT"; then
    return 0
  fi
  stop_pid_file "$KASMVNC_PID"
  install -d -m 0700 "$STATE_DIR" "$LOG_DIR" "$HOME/.vnc"
  # Skip KasmVNC's interactive first-run prompts: pre-select a desktop (we use
  # -noxstartup, xfreerdp draws the whole screen) and create a write-access
  # user. Its password is unused because the panel disables VNC auth.
  touch "$HOME/.vnc/.de-was-selected"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.vnc/xstartup"
  chmod 0755 "$HOME/.vnc/xstartup"
  if [ ! -s "$HOME/.vnc/passwd" ] && command -v kasmvncpasswd >/dev/null 2>&1; then
    local kpw
    kpw="$(head -c 18 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 16)"
    printf '%s\n%s\n' "$kpw" "$kpw" |
      kasmvncpasswd -u dev -w >/dev/null 2>&1 || true
  fi
  cat >"$HOME/.vnc/kasmvnc.yaml" <<YAML
network:
  protocol: http
  interface: 0.0.0.0
  websocket_port: ${PANEL_PORT}
  ssl:
    require_ssl: false
desktop:
  resolution:
    width: ${PANEL_WIDTH}
    height: ${PANEL_HEIGHT}
  allow_resize: true
  pixel_depth: 24
YAML
  # KasmVNC validates the snakeoil certificate at startup even for plain HTTP.
  # That file must be readable by dev (/etc/ssl/private is 0710 root:ssl-cert).
  if [ ! -r /etc/ssl/private/ssl-cert-snakeoil.key ] &&
    command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
    sudo -n sh -c '
      mkdir -p /etc/ssl/private /etc/ssl/certs
      if [ ! -f /etc/ssl/private/ssl-cert-snakeoil.key ]; then
        openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
          -keyout /etc/ssl/private/ssl-cert-snakeoil.key \
          -out /etc/ssl/certs/ssl-cert-snakeoil.pem \
          -subj "/CN=n8code-windows" >/dev/null 2>&1
      fi
      chown dev:dev /etc/ssl/private/ssl-cert-snakeoil.key /etc/ssl/certs/ssl-cert-snakeoil.pem 2>/dev/null || true
      chmod 0600 /etc/ssl/private/ssl-cert-snakeoil.key 2>/dev/null || true
      chmod 0755 /etc/ssl/private 2>/dev/null || true
    ' >/dev/null 2>&1 || true
  fi
  : >"$LOG_DIR/kasmvnc-panel.log"
  nohup kasmvncserver "$PANEL_DISPLAY" \
    -fg \
    -geometry "${PANEL_WIDTH}x${PANEL_HEIGHT}" \
    -depth 24 \
    -SecurityTypes None \
    -disableBasicAuth \
    -interface 0.0.0.0 \
    -websocketPort "$PANEL_PORT" \
    -noxstartup \
    >>"$LOG_DIR/kasmvnc-panel.log" 2>&1 </dev/null &
  printf '%s\n' "$!" >"$KASMVNC_PID"
  local deadline=$((SECONDS + 20))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if port_open "$PANEL_PORT" && xdpyinfo_ready; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

start_viewer() {
  ensure_panel_kasmvnc || return 1
  if pid_alive "$FREERDP_PID"; then
    return 0
  fi
  local free_rdp password user
  free_rdp="$(freerdp_path)" || return 1
  user="$(rdp_user)"
  password="$(rdp_password)"
  if [ -z "$password" ]; then
    return 1
  fi
  install -d -m 0700 "$LOG_DIR"
  : >"$LOG_DIR/xfreerdp.log"
  local _
  for _ in 1 2 3; do
    DISPLAY="$PANEL_DISPLAY" nohup "$free_rdp" \
      "/v:127.0.0.1:${RDP_PORT}" \
      "/u:${user}" \
      "/p:${password}" \
      /cert:ignore \
      /sec:tls \
      /f \
      /bpp:32 \
      +clipboard \
      /log-level:WARN \
      >>"$LOG_DIR/xfreerdp.log" 2>&1 &
    printf '%s\n' "$!" >"$FREERDP_PID"
    sleep 1
    if pid_alive "$FREERDP_PID"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

stop_viewer() {
  stop_pid_file "$FREERDP_PID"
  stop_pid_file "$KASMVNC_PID"
  pkill -f "Xvnc ${PANEL_DISPLAY} " 2>/dev/null || true
}

viewer_panel_ready() {
  port_open "$PANEL_PORT" && pid_alive "$FREERDP_PID"
}

last_viewer_error() {
  if [ -s "$LOG_DIR/xfreerdp.log" ]; then
    tail -n 5 "$LOG_DIR/xfreerdp.log" | tr '\n' ' '
  elif [ -s "$LOG_DIR/kasmvnc-panel.log" ]; then
    tail -n 5 "$LOG_DIR/kasmvnc-panel.log" | tr '\n' ' '
  fi
}

vm_running() {
  pid_alive "$PID_FILE"
}

monitor_cmd() {
  local command="$1"
  [ -S "$MONITOR_SOCK" ] || return 1
  python3 - "$MONITOR_SOCK" "$command" <<'PY'
import socket
import sys
import time

socket_path, command = sys.argv[1], sys.argv[2]
client = None
for _ in range(40):
    try:
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(2)
        client.connect(socket_path)
        break
    except OSError:
        if client is not None:
            client.close()
        client = None
        time.sleep(0.1)
if client is None:
    sys.exit(1)
try:
    client.sendall((command + "\n").encode())
    time.sleep(0.15)
    try:
        client.recv(4096)
    except OSError:
        pass
finally:
    client.close()
PY
}

last_launch_error() {
  if [ -s "$LAUNCH_LOG" ]; then
    tail -n 5 "$LAUNCH_LOG" | tr '\n' ' '
  fi
}

rdp_password() {
  local value
  value="$(json_field "$CREDENTIALS_FILE" password)"
  printf '%s' "$value"
}

rdp_user() {
  local value
  value="$(json_field "$CREDENTIALS_FILE" username)"
  [ -n "$value" ] || value="Administrator"
  printf '%s' "$value"
}

error_json() {
  local code="$1" message="${2:-}"
  printf '{"ok":false,"error":"%s","message":%s}\n' "$code" "$(json_string_or_null "$message")"
}

cmd_status() {
  local image="false" qemu="false" kvm="false" running="false" rdp_ready="false"
  local viewer="false" panel_ready="false" message="" image_name=""
  image_ready && image="true"
  qemu_available && qemu="true"
  kvm_access && kvm="true"
  viewer_tools_ready && viewer="true"
  vm_running && running="true"
  if [ "$running" = "true" ] && port_open "$RDP_PORT"; then
    rdp_ready="true"
  fi
  if [ "$running" = "true" ] && viewer_panel_ready; then
    panel_ready="true"
  fi
  image_name="$(json_field "$IMAGE_META" imageName)"
  if [ "$image" != "true" ]; then
    message="Windows image is not baked yet; run n8code-windows-bake with a Windows ISO"
  elif [ "$qemu" != "true" ]; then
    message="QEMU is not installed; run n8code-windows-bake or install qemu-system-x86"
  elif [ "$kvm" != "true" ]; then
    message="This host does not expose a usable /dev/kvm; Windows KVM cannot start"
  fi
  printf '{"available":true,"image":%s,"qemu":%s,"kvm":%s,"acceleration":"%s",' \
    "$image" "$qemu" "$kvm" "$([ "$kvm" = "true" ] && printf kvm || printf none)"
  printf '"running":%s,"rdpReady":%s,"rdpHost":"127.0.0.1","rdpPort":%s,' \
    "$running" "$rdp_ready" "$RDP_PORT"
  printf '"viewer":%s,"panelReady":%s,"panelPort":%s,' \
    "$viewer" "$panel_ready" "$PANEL_PORT"
  printf '"rdpUser":%s,"rdpPassword":%s,"imageName":%s,"memoryMb":%s,"cpus":%s,' \
    "$(json_string_or_null "$(rdp_user)")" "$(json_string_or_null "$(rdp_password)")" \
    "$(json_string_or_null "$image_name")" "$MEMORY_MB" "$CPUS"
  printf '"message":%s,"error":null}\n' "$(json_string_or_null "$message")"
}

cmd_rdp() {
  printf '{"ok":true,"host":"127.0.0.1","port":%s,"user":%s,"password":%s,"rdpReady":%s}\n' \
    "$RDP_PORT" "$(json_string_or_null "$(rdp_user)")" \
    "$(json_string_or_null "$(rdp_password)")" \
    "$(port_open "$RDP_PORT" && printf true || printf false)"
}

cmd_start() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --memory) MEMORY_MB="${2:-}"; shift 2 ;;
      --memory=*) MEMORY_MB="${1#*=}"; shift ;;
      --cpus) CPUS="${2:-}"; shift 2 ;;
      --cpus=*) CPUS="${1#*=}"; shift ;;
      --rdp-port) RDP_PORT="${2:-}"; shift 2 ;;
      --rdp-port=*) RDP_PORT="${1#*=}"; shift ;;
      *) shift ;;
    esac
  done
  if ! is_uint "$MEMORY_MB" || [ "$MEMORY_MB" -lt 1024 ] || [ "$MEMORY_MB" -gt 65536 ]; then
    error_json "bad_memory" "memory must be 1024-65536 MiB"
    exit 2
  fi
  if ! is_uint "$CPUS" || [ "$CPUS" -lt 1 ] || [ "$CPUS" -gt 64 ]; then
    error_json "bad_cpus" "cpus must be 1-64"
    exit 2
  fi
  if ! is_uint "$RDP_PORT" || [ "$RDP_PORT" -lt 1024 ] || [ "$RDP_PORT" -gt 65535 ]; then
    error_json "bad_port" "rdp port must be 1024-65535"
    exit 2
  fi
  if vm_running; then
    printf '{"ok":true,"running":true,"alreadyRunning":true,"rdpHost":"127.0.0.1","rdpPort":%s,"rdpUser":%s,"rdpPassword":%s,"rdpReady":%s}\n' \
      "$RDP_PORT" "$(json_string_or_null "$(rdp_user)")" \
      "$(json_string_or_null "$(rdp_password)")" \
      "$(port_open "$RDP_PORT" && printf true || printf false)"
    return 0
  fi
  if ! image_ready; then
    error_json "not_installed" "Windows image is missing; run n8code-windows-bake first"
    exit 3
  fi
  ensure_runtime_deps 0
  if ! qemu_available; then
    error_json "qemu_missing" "QEMU is not installed in this workspace"
    exit 4
  fi
  if ! kvm_access; then
    error_json "kvm_unavailable" "No usable /dev/kvm on this host; Windows KVM needs hardware acceleration"
    exit 4
  fi
  local avail_mb
  avail_mb="$(mem_available_mb)"
  if [ -n "$avail_mb" ] && [ "$avail_mb" -lt "$MEMORY_MB" ]; then
    error_json "not_enough_ram" "Not enough free RAM to start this VM: guest needs ${MEMORY_MB} MiB, workspace has ${avail_mb} MiB available"
    exit 8
  fi
  if port_open "$RDP_PORT"; then
    error_json "rdp_port_in_use" "RDP port ${RDP_PORT} is already in use; pass --rdp-port with a free port"
    exit 8
  fi

  install -d -m 0700 "$STATE_DIR" || {
    error_json "state_dir_failed" "Could not create ${STATE_DIR}"
    exit 5
  }
  rm -f "$PID_FILE" "$MONITOR_SOCK"
  : >"$SERIAL_LOG"
  : >"$LAUNCH_LOG"

  if [ ! -f "$OVERLAY_IMAGE" ]; then
    if ! "$QEMU_IMG" create -q -f qcow2 -F qcow2 -b "$BASE_IMAGE" "$OVERLAY_IMAGE" >"$LAUNCH_LOG" 2>&1; then
      error_json "overlay_failed" "Could not create the qcow2 overlay: $(last_launch_error)"
      exit 5
    fi
  fi

  local qemu_path
  qemu_path="$(command -v "$QEMU_BIN")"
  [ -n "$qemu_path" ] || qemu_path="$QEMU_BIN"
  local qemu_args=(
    -name n8code-windows
    -machine "pc,accel=kvm"

    -cpu host
    -smp "$CPUS"
    -m "$MEMORY_MB"
    -drive "file=$OVERLAY_IMAGE,if=none,id=disk,format=qcow2,cache=writeback"
    -device "virtio-scsi-pci,id=scsi"

    -device "scsi-hd,drive=disk,bootindex=1"

    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${RDP_PORT}-:3389"
    -device "virtio-net-pci,netdev=net0"

    -device qemu-xhci
    -device usb-kbd
    -device usb-tablet
    -vga std
    -display none
    -daemonize
    -pidfile "$PID_FILE"
    -monitor "unix:$MONITOR_SOCK,server,nowait"
    -serial "file:$SERIAL_LOG"
  )

  local rc=0
  run_qemu "$qemu_path" "${qemu_args[@]}" >"$LAUNCH_LOG" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    error_json "launch_failed" "QEMU failed to start: $(last_launch_error)"
    exit 5
  fi
  local _
  for _ in $(seq 1 25); do
    [ -s "$PID_FILE" ] && pid_alive "$PID_FILE" && break
    sleep 0.2
  done
  if ! pid_alive "$PID_FILE"; then
    error_json "launch_failed" "QEMU did not stay up: $(last_launch_error)"
    exit 5
  fi
  printf '{"ok":true,"running":true,"rdpHost":"127.0.0.1","rdpPort":%s,"rdpUser":%s,"rdpPassword":%s,"message":"Windows is booting; RDP becomes ready on port %s once Windows finishes starting"}\n' \
    "$RDP_PORT" "$(json_string_or_null "$(rdp_user)")" \
    "$(json_string_or_null "$(rdp_password)")" "$RDP_PORT"
}

cmd_view() {
  if ! vm_running; then
    error_json "not_running" "Windows is not running; start the Windows VM first"
    exit 3
  fi
  ensure_runtime_deps 1
  if ! viewer_tools_ready; then
    error_json "viewer_missing" "KasmVNC/xfreerdp are not installed; bake the Windows image with the updated n8code-windows-bake"
    exit 4
  fi
  if ! port_open "$RDP_PORT"; then
    error_json "rdp_not_ready" "Windows is still booting; RDP is not ready yet"
    exit 6
  fi
  if ! start_viewer; then
    error_json "viewer_failed" "Could not start the Windows viewer: $(last_viewer_error)"
    exit 7
  fi
  printf '{"ok":true,"panelReady":true,"panelPort":%s,"message":"Windows desktop viewer started"}\n' "$PANEL_PORT"
}

cmd_stop() {
  stop_viewer
  local pid=""
  if [ -f "$PID_FILE" ]; then
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  fi
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    monitor_cmd "system_powerdown" >/dev/null 2>&1 || true
    local _
    for _ in $(seq 1 30); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
      monitor_cmd "quit" >/dev/null 2>&1 || true
      sleep 2
    fi
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      sleep 1
    fi
    if kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  fi
  rm -f "$PID_FILE" "$MONITOR_SOCK"
  printf '{"ok":true,"running":false}\n'
}

cmd_reset() {
  cmd_stop >/dev/null
  rm -f "$OVERLAY_IMAGE"
  : >"$SERIAL_LOG" 2>/dev/null || true
  printf '{"ok":true,"reset":true,"message":"Removed the workspace Windows overlay; the base image is untouched"}\n'
}

cmd_logs() {
  if [ -f "$SERIAL_LOG" ]; then
    tail -n 80 "$SERIAL_LOG"
  fi
}

cmd="${1:-status}"
shift || true
case "$cmd" in
  status) cmd_status ;;
  start) cmd_start "$@" ;;
  stop) cmd_stop ;;
  reset) cmd_reset ;;
  view) cmd_view ;;
  rdp) cmd_rdp ;;
  logs) cmd_logs ;;
  *)
    cat >&2 <<'USAGE'
usage: n8code-windows status|start|stop|reset|view|rdp|logs
  start [--memory MB] [--cpus N] [--rdp-port P]
  stop    graceful ACPI powerdown (then quit/terminate)
  reset   stop and delete the workspace overlay disk
  view    start the KasmVNC + xfreerdp desktop viewer
  rdp     print RDP connection JSON
  logs    tail the guest COM1 serial log
USAGE
    exit 2
    ;;
esac
