#!/usr/bin/env bash
# N8code Android AVD runtime, installed inside the workspace as
# /usr/local/bin/n8code-android.
#
# The emulator itself is always headless. Two viewers exist:
#   panel   KasmVNC :2 + scrcpy (tunnelled as 16082 -> 6082)
#   desktop scrcpy window on the normal XFCE display :1
#
# Everything runs as the dev user. The script re-executes itself through
# runuser when the control plane calls it as root.
set -uo pipefail

ANDROID_HOME="${ANDROID_HOME:-/opt/android-sdk}"
AVD_NAME="${N8CODE_AVD_NAME:-n8code}"
HOME_DIR="/home/dev"
STATE_DIR="$HOME_DIR/.n8code/android"
LOG_DIR="$STATE_DIR/logs"
PANEL_DISPLAY=":2"
PANEL_WIDTH=540
PANEL_HEIGHT=1200
PANEL_WEB_PORT=6082
DESKTOP_DISPLAY=":1"

if [ "$(id -u)" -eq 0 ]; then
  exec runuser -u dev -- env \
    HOME="$HOME_DIR" \
    ANDROID_HOME="$ANDROID_HOME" \
    N8CODE_AVD_NAME="$AVD_NAME" \
    "$0" "$@"
fi

export HOME="${HOME:-$HOME_DIR}"
export ANDROID_HOME
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
# The scrcpy from the Ubuntu archive is 1.25 and cannot drive Android 15.
# The image bake installs scrcpy 5.x under /opt/scrcpy; fall back to PATH for
# older images.
SCRCPY="/opt/scrcpy/scrcpy"
[ -x "$SCRCPY" ] || SCRCPY="$(command -v scrcpy 2>/dev/null || true)"

ADB="$ANDROID_HOME/platform-tools/adb"
EMULATOR="$ANDROID_HOME/emulator/emulator"
AVD_CONFIG="$HOME/.android/avd/$AVD_NAME.avd/config.ini"
# Images baked before the n8code rename may carry a different AVD name.
# Prefer the AVDs the bake script creates today (pixel profile "n8code",
# lite profile "n8code-lite") over any legacy AVD still lying around.
if [ ! -f "$AVD_CONFIG" ]; then
  for candidate_name in n8code-lite n8code; do
    candidate_config="$HOME/.android/avd/$candidate_name.avd/config.ini"
    if [ -f "$candidate_config" ]; then
      AVD_NAME="$candidate_name"
      AVD_CONFIG="$candidate_config"
      break
    fi
  done
fi
if [ ! -f "$AVD_CONFIG" ]; then
  for candidate in "$HOME"/.android/avd/*.avd/config.ini; do
    [ -f "$candidate" ] || continue
    AVD_NAME="$(basename "$(dirname "$candidate")" .avd)"
    AVD_CONFIG="$candidate"
    break
  done
fi
EMULATOR_PID="$STATE_DIR/emulator.pid"
MODE_FILE="$STATE_DIR/mode"

mkdir -p "$STATE_DIR" "$LOG_DIR"

log() { printf '%s\n' "$*" >&2; }

json_escape() {
  if command -v jq >/dev/null 2>&1; then
    # jq -Rs produces a complete JSON string literal for every control char.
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

pid_alive() {
  [ -f "$1" ] || return 1
  local pid
  pid="$(cat "$1" 2>/dev/null)" || return 1
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null
}

stop_pid() {
  local file="$1"
  [ -f "$file" ] || return 0
  local pid
  pid="$(cat "$file" 2>/dev/null)" || true
  if [ -n "${pid:-}" ]; then
    kill "$pid" 2>/dev/null || true
  fi
  rm -f "$file"
}

port_open() {
  ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1$"
}

sdk_ready() {
  [ -x "$ADB" ] && [ -x "$EMULATOR" ]
}

avd_ready() {
  [ -f "$AVD_CONFIG" ]
}

avd_config_value() {
  [ -f "$AVD_CONFIG" ] || return 0
  grep "^$1=" "$AVD_CONFIG" 2>/dev/null | head -1 | cut -d= -f2-
}

# "6G" / "512M" / plain MB -> MB, for the preflight size estimate.
size_to_mb() {
  local v="${1:-}" n
  n="$(printf '%s' "$v" | sed 's/[^0-9.]//g')"
  [ -n "$n" ] || { printf '0'; return 0; }
  case "$v" in
    *[Gg]) awk -v n="$n" 'BEGIN{printf "%d", n*1024}' ;;
    *[Kk]) awk -v n="$n" 'BEGIN{printf "%d", n/1024}' ;;
    *) awk -v n="$n" 'BEGIN{printf "%d", n}' ;;
  esac
}

free_mb_at() {
  df -Pk "$1" 2>/dev/null | tail -n 1 | awk '{printf "%d", $4/1024}'
}

mem_available_mb() {
  awk '/^MemAvailable:/{printf "%d", $2/1024; exit}' /proc/meminfo 2>/dev/null
}

kvm_gid() {
  stat -c %g /dev/kvm 2>/dev/null || printf '0'
}

kvm_access() {
  [ -c /dev/kvm ] || return 1
  if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    return 0
  fi
  command -v sudo >/dev/null 2>&1 || return 1
  sudo -n true >/dev/null 2>&1 || return 1
  local gid
  gid="$(kvm_gid)"
  sudo -n -u dev -g "#$gid" test -r /dev/kvm >/dev/null 2>&1 &&
    sudo -n -u dev -g "#$gid" test -w /dev/kvm >/dev/null 2>&1
}

adb_serial() {
  [ -x "$ADB" ] || return 0
  "$ADB" devices 2>/dev/null |
    awk 'NR > 1 && $2 == "device" && $1 ~ /^emulator-/ { print $1; exit }'
}

emulator_running() {
  pid_alive "$EMULATOR_PID"
}

device_booted() {
  local serial="$1"
  [ -n "$serial" ] || return 1
  [ "$("$ADB" -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ]
}

last_error() {
  [ -s "$LOG_DIR/emulator.log" ] || return 0
  tail -n 3 "$LOG_DIR/emulator.log" 2>/dev/null | tr -d '\r' | tr '\n' ' '
}

# Start the emulator. KVM is used when available; software emulation is only
# used when the caller explicitly asked for it (--software).
run_emulator() {
  local software="$1"
  shift
  : >"$LOG_DIR/emulator.log"
  if [ "$software" = "1" ] || ! kvm_access; then
    ANDROID_I_WANT_MY_TCG=yes nohup "$EMULATOR" -avd "$AVD_NAME" -no-window -no-audio -no-boot-anim \
      -no-snapshot -no-metrics -gpu guest \
      -netdelay none -netspeed full -accel off "$@" \
      >>"$LOG_DIR/emulator.log" 2>&1 &
  else
    local gid
    gid="$(kvm_gid)"
    if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
      nohup "$EMULATOR" -avd "$AVD_NAME" -no-window -no-audio -no-boot-anim \
        -no-snapshot -no-metrics -gpu guest \
        -netdelay none -netspeed full -accel on "$@" \
        >>"$LOG_DIR/emulator.log" 2>&1 &
    else
      nohup sudo -n -u dev -g "#$gid" env \
        HOME="$HOME" ANDROID_HOME="$ANDROID_HOME" ANDROID_SDK_ROOT="$ANDROID_SDK_ROOT" \
        "$EMULATOR" -avd "$AVD_NAME" -no-window -no-audio -no-boot-anim \
        -no-snapshot -no-metrics -gpu guest \
        -netdelay none -netspeed full -accel on "$@" \
        >>"$LOG_DIR/emulator.log" 2>&1 &
    fi
  fi
  printf '%s\n' "$!" >"$EMULATOR_PID"
}

wait_for_device() {
  local seconds="$1"
  local deadline=$((SECONDS + seconds))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -n "$(adb_serial)" ]; then
      return 0
    fi
    if ! emulator_running; then
      return 1
    fi
    sleep 2
  done
  return 1
}

wait_for_boot() {
  local serial="$1"
  local seconds="$2"
  local deadline=$((SECONDS + seconds))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if device_booted "$serial"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

ensure_reverse() {
  local serial="$1"
  [ -n "$serial" ] || return 0
  "$ADB" -s "$serial" reverse tcp:8081 tcp:8081 >/dev/null 2>&1 || true
}

ensure_panel_kasmvnc() {
  if port_open "$PANEL_WEB_PORT"; then
    return 0
  fi
  # Clear a stale viewer from an older image (Xvfb + x11vnc + websockify) or a
  # previous KasmVNC attempt before taking display :2.
  stop_pid "$STATE_DIR/x11vnc.pid"
  stop_pid "$STATE_DIR/websockify.pid"
  stop_pid "$STATE_DIR/xvfb.pid"
  stop_pid "$STATE_DIR/kasmvnc-panel.pid"
  nohup kasmvncserver "$PANEL_DISPLAY" \
    -fg \
    -geometry "${PANEL_WIDTH}x${PANEL_HEIGHT}" \
    -depth 24 \
    -SecurityTypes None \
    -disableBasicAuth \
    -select-de XFCE \
    -interface 0.0.0.0 \
    -websocketPort "$PANEL_WEB_PORT" \
    -noxstartup \
    >>"$LOG_DIR/kasmvnc-panel.log" 2>&1 &
  printf '%s\n' "$!" >"$STATE_DIR/kasmvnc-panel.pid"
  local deadline=$((SECONDS + 20))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if port_open "$PANEL_WEB_PORT" && xdpyinfo -display "$PANEL_DISPLAY" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  log "KasmVNC did not open $PANEL_DISPLAY on port $PANEL_WEB_PORT"
  return 1
}

start_panel_viewer() {
  local serial="$1"
  local adb_ok
  adb_ok="$(adb_serial)"
  [ -n "$adb_ok" ] || return 1
  [ -x "$SCRCPY" ] || {
    log "scrcpy is not installed in this workspace image"
    return 1
  }
  ensure_panel_kasmvnc || return 1

  if ! pid_alive "$STATE_DIR/scrcpy-panel.pid"; then
    DISPLAY="$PANEL_DISPLAY" nohup "$SCRCPY" \
      --serial "$serial" \
      --no-audio \
      --max-fps=30 \
      --video-bit-rate=8M \
      --stay-awake \
      --window-title="N8code AVD" \
      --window-borderless \
      --window-x=0 --window-y=0 \
      --window-width="$PANEL_WIDTH" --window-height="$PANEL_HEIGHT" \
      >>"$LOG_DIR/scrcpy-panel.log" 2>&1 &
    printf '%s\n' "$!" >"$STATE_DIR/scrcpy-panel.pid"
  fi
  for _ in 1 2 3 4 5; do
    pid_alive "$STATE_DIR/scrcpy-panel.pid" || break
    sleep 0.2
  done
  if ! pid_alive "$STATE_DIR/scrcpy-panel.pid"; then
    log "scrcpy failed to start: $(tail -n 3 "$LOG_DIR/scrcpy-panel.log" 2>/dev/null | tr '\n' ' ')"
    return 1
  fi

  local deadline=$((SECONDS + 15))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if port_open "$PANEL_WEB_PORT"; then
      printf 'panel' >"$MODE_FILE"
      return 0
    fi
    sleep 1
  done
  return 1
}

start_desktop_viewer() {
  local serial="$1"
  if ! xdpyinfo -display "$DESKTOP_DISPLAY" >/dev/null 2>&1; then
    # The Desktop tab starts the same session. This keeps "Show on desktop"
    # working even when the user has not opened the desktop yet.
    sudo -n /usr/local/bin/n8code-session start >/dev/null 2>&1 || true
    local deadline=$((SECONDS + 30))
    while [ "$SECONDS" -lt "$deadline" ]; do
      if xdpyinfo -display "$DESKTOP_DISPLAY" >/dev/null 2>&1; then
        break
      fi
      sleep 1
    done
  fi
  xdpyinfo -display "$DESKTOP_DISPLAY" >/dev/null 2>&1 || {
    log "desktop display $DESKTOP_DISPLAY is not available"
    return 1
  }
  [ -x "$SCRCPY" ] || {
    log "scrcpy is not installed in this workspace image"
    return 1
  }
  if ! pid_alive "$STATE_DIR/scrcpy-desktop.pid"; then
    DISPLAY="$DESKTOP_DISPLAY" nohup "$SCRCPY" \
      --serial "$serial" \
      --no-audio \
      --max-fps=30 \
      --video-bit-rate=8M \
      --max-size=1000 \
      --stay-awake \
      --window-title="N8code AVD" \
      --window-x=100 --window-y=40 \
      >>"$LOG_DIR/scrcpy-desktop.log" 2>&1 &
    printf '%s\n' "$!" >"$STATE_DIR/scrcpy-desktop.pid"
  fi
  for _ in 1 2 3 4 5; do
    pid_alive "$STATE_DIR/scrcpy-desktop.pid" || break
    sleep 0.2
  done
  if ! pid_alive "$STATE_DIR/scrcpy-desktop.pid"; then
    log "scrcpy failed to start: $(tail -n 3 "$LOG_DIR/scrcpy-desktop.log" 2>/dev/null | tr '\n' ' ')"
    return 1
  fi
  printf 'desktop' >"$MODE_FILE"
  return 0
}

stop_viewers() {
  stop_pid "$STATE_DIR/scrcpy-panel.pid"
  stop_pid "$STATE_DIR/scrcpy-desktop.pid"
  stop_pid "$STATE_DIR/kasmvnc-panel.pid"
  # Older images used Xvfb + x11vnc + websockify for the panel viewer.
  stop_pid "$STATE_DIR/x11vnc.pid"
  stop_pid "$STATE_DIR/websockify.pid"
  stop_pid "$STATE_DIR/xvfb.pid"
}

cmd_status() {
  local sdk="false" avd="false" kvm="false" running="false" booted="false"
  local panel="false" serial="" mode="" api="" error="" message=""
  sdk_ready && sdk="true"
  avd_ready && avd="true"
  kvm_access && kvm="true"
  emulator_running && running="true"
  serial="$(adb_serial)"
  if [ "$running" = "true" ]; then
    booted="$(device_booted "$serial" && printf 'true' || printf 'false')"
    if [ "$booted" = "true" ]; then
      api="$("$ADB" -s "$serial" shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')"
    fi
  fi
  if [ -f "$MODE_FILE" ]; then
    mode="$(cat "$MODE_FILE" 2>/dev/null || true)"
  fi
  if [ "$mode" = "panel" ] && port_open "$PANEL_WEB_PORT" && pid_alive "$STATE_DIR/scrcpy-panel.pid"; then
    panel="true"
  fi
  # Only surface the emulator log when it is fresh (<1h) and an AVD actually
  # exists to boot. Replaying a weeks-old tail (e.g. from before the pool
  # grew) as the current error misled users into wrong disk conclusions.
  if [ "$running" != "true" ] && [ "$sdk" = "true" ] && [ "$avd" = "true" ] && [ -s "$LOG_DIR/emulator.log" ]; then
    local log_mtime now
    log_mtime="$(stat -c %Y "$LOG_DIR/emulator.log" 2>/dev/null || printf 0)"
    now="$(date +%s)"
    if [ "$log_mtime" -gt 0 ] && [ $((now - log_mtime)) -lt 3600 ]; then
      error="$(last_error)"
    fi
  fi
  local profile="" system_image=""
  if [ -f /etc/n8code/android-image ]; then
    profile="$(grep '^profile=' /etc/n8code/android-image 2>/dev/null | head -1 | cut -d= -f2-)"
    system_image="$(grep '^image=' /etc/n8code/android-image 2>/dev/null | head -1 | cut -d= -f2-)"
  fi
  if [ "$sdk" != "true" ] || [ "$avd" != "true" ]; then
    message="Android SDK/AVD is not baked into this workspace image"
  elif [ "$kvm" != "true" ]; then
    message="This host does not expose /dev/kvm; AVD will only run in slow software mode"
  fi

  printf '{"available":true,"sdk":%s,"avd":%s,"kvm":%s,"acceleration":"%s",' \
    "$sdk" "$avd" "$kvm" "$([ "$kvm" = "true" ] && printf kvm || printf none)"
  printf '"running":%s,"booted":%s,"serial":%s,"mode":%s,"apiLevel":%s,' \
    "$running" "$booted" "$(json_string_or_null "$serial")" \
    "$(json_string_or_null "$mode")" "$(json_string_or_null "$api")"
  if [ "$panel" = "true" ]; then
    printf '"panelReady":true,"panelUrl":"http://127.0.0.1:%s/?autoconnect=1&resize=scale&reconnect=1",' \
      "$PANEL_WEB_PORT"
  else
    printf '"panelReady":false,"panelUrl":null,'
  fi
  printf '"avdName":"%s","message":%s,"error":%s,"profile":%s,"systemImage":%s}\n' \
    "$(json_escape "$AVD_NAME")" "$(json_string_or_null "$message")" \
    "$(json_string_or_null "$error")" "$(json_string_or_null "$profile")" \
    "$(json_string_or_null "$system_image")"
}

cmd_start() {
  local mode="panel" software="0"
  while [ $# -gt 0 ]; do
    case "$1" in
      --mode) mode="${2:-panel}"; shift 2 ;;
      --mode=*) mode="${1#*=}"; shift ;;
      --software) software="1"; shift ;;
      *) shift ;;
    esac
  done
  case "$mode" in panel | desktop | headless) ;; *)
    printf '{"ok":false,"error":"bad_mode"}\n'
    exit 2
    ;;
  esac
  if ! sdk_ready || ! avd_ready; then
    printf '{"ok":false,"error":"not_installed","message":"Android SDK or AVD is missing from this image"}\n'
    exit 3
  fi
  if ! kvm_access && [ "$software" != "1" ]; then
    printf '{"ok":false,"error":"kvm_unavailable","message":"No usable /dev/kvm on this host; use software mode explicitly"}\n'
    exit 4
  fi

  if ! emulator_running; then
    # Fresh preflight with current numbers instead of letting the emulator
    # die with a FATAL we then have to explain. RAM: refuse only when free
    # RAM cannot cover the guest itself (the emulator's 2x suggestion is a
    # warning, not a hard requirement). Disk: on first boot the emulator
    # needs the data partition plus ~1.3 GB of cache/system/snapshot
    # overhead (observed: 6G partition -> 7372 MB required).
    local ram_mb avail_mb data_mb need_mb have_mb avd_dir
    avd_dir="$(dirname "$AVD_CONFIG")"
    ram_mb="$(avd_config_value hw.ramSize)"
    ram_mb="${ram_mb:-2048}"
    avail_mb="$(mem_available_mb)"
    if [ -n "$avail_mb" ] && [ "$avail_mb" -lt "$ram_mb" ]; then
      printf '{"ok":false,"error":"not_enough_ram","message":"Not enough free RAM to start this AVD: guest needs %s MiB, workspace has %s MiB available. Stop other workloads (Docker, dev servers) and try again."}\n' \
        "$ram_mb" "$avail_mb"
      exit 8
    fi
    if [ ! -f "$avd_dir/userdata-qemu.img" ]; then
      data_mb="$(size_to_mb "$(avd_config_value disk.dataPartition.size)")"
      need_mb=$(( ${data_mb:-2048} + 1300 ))
      have_mb="$(free_mb_at "$avd_dir")"
      if [ -n "$have_mb" ] && [ "$have_mb" -lt "$need_mb" ]; then
        printf '{"ok":false,"error":"not_enough_disk","message":"Not enough free disk for the first AVD boot: needs ~%s MB at %s, only %s MB free. Free space in the workspace or reinstall Android with the Lite profile."}\n' \
          "$need_mb" "$avd_dir" "$have_mb"
        exit 8
      fi
    fi
    run_emulator "$software"
    # KVM boots in well under a minute; software emulation can take much
    # longer, so only wait for the device here and let the caller poll boot.
    if ! wait_for_device 240; then
      printf '{"ok":false,"error":"boot_failed","message":"%s"}\n' \
        "$(json_escape "$(last_error)")"
      exit 5
    fi
  fi

  local serial
  serial="$(adb_serial)"
  if [ -z "$serial" ]; then
    printf '{"ok":false,"error":"no_device"}\n'
    exit 6
  fi
  wait_for_boot "$serial" 180 || true
  ensure_reverse "$serial"

  case "$mode" in
    panel)
      if ! start_panel_viewer "$serial"; then
        printf '{"ok":false,"error":"viewer_failed","message":"Could not start the panel viewer"}\n'
        exit 7
      fi
      ;;
    desktop)
      if ! start_desktop_viewer "$serial"; then
        printf '{"ok":false,"error":"viewer_failed","message":"Could not start the desktop viewer"}\n'
        exit 7
      fi
      ;;
    headless)
      printf 'headless' >"$MODE_FILE"
      ;;
  esac

  printf '{"ok":true,"serial":"%s","mode":"%s","booted":%s}\n' \
    "$(json_escape "$serial")" "$mode" \
    "$(device_booted "$serial" && printf true || printf false)"
}

cmd_view() {
  local mode="panel"
  while [ $# -gt 0 ]; do
    case "$1" in
      --mode) mode="${2:-panel}"; shift 2 ;;
      --mode=*) mode="${1#*=}"; shift ;;
      *) shift ;;
    esac
  done
  local serial
  serial="$(adb_serial)"
  if [ -z "$serial" ]; then
    printf '{"ok":false,"error":"not_running"}\n'
    exit 3
  fi
  if [ "$mode" = "desktop" ]; then
    start_desktop_viewer "$serial" || {
      printf '{"ok":false,"error":"viewer_failed"}\n'
      exit 7
    }
  else
    start_panel_viewer "$serial" || {
      printf '{"ok":false,"error":"viewer_failed"}\n'
      exit 7
    }
  fi
  printf '{"ok":true,"mode":"%s"}\n' "$mode"
}

cmd_stop() {
  local serial
  serial="$(adb_serial)"
  if [ -n "$serial" ]; then
    "$ADB" -s "$serial" emu kill >/dev/null 2>&1 || true
  fi
  stop_pid "$EMULATOR_PID"
  stop_viewers
  rm -f "$MODE_FILE"
  # A clean stop writes shutdown noise to the log; clear it so the panel does
  # not show a fake "error" after every stop.
  : >"$LOG_DIR/emulator.log"
  printf '{"ok":true}\n'
}

apk_package() {
  local apk="$1"
  local aapt2
  aapt2="$(find "$ANDROID_HOME/build-tools" -maxdepth 2 -type f -name aapt2 2>/dev/null | sort -V | tail -1)"
  [ -n "$aapt2" ] || return 0
  "$aapt2" dump badging "$apk" 2>/dev/null |
    sed -n "s/^package: name='\\([^']*\\)'.*/\\1/p" |
    head -1
}

apk_abis() {
  local apk="$1"
  local aapt2
  aapt2="$(find "$ANDROID_HOME/build-tools" -maxdepth 2 -type f -name aapt2 2>/dev/null | sort -V | tail -1)"
  [ -n "$aapt2" ] || return 0
  "$aapt2" dump badging "$apk" 2>/dev/null |
    sed -n "s/^native-code: //p" |
    tr -d "'" |
    tr ' ' ',' |
    sed 's/,$//'
}

cmd_install() {
  local apk="${1:-}"
  if [ -z "$apk" ]; then
    printf '{"ok":false,"error":"no_path"}\n'
    exit 2
  fi
  case "$apk" in
    /*) ;;
    *) apk="/home/dev/workspace/$apk" ;;
  esac
  apk="$(readlink -f "$apk" 2>/dev/null || printf '%s' "$apk")"
  case "$apk" in
    /home/dev/workspace/*) ;;
    *)
      printf '{"ok":false,"error":"outside_workspace"}\n'
      exit 2
      ;;
  esac
  if [ ! -f "$apk" ]; then
    printf '{"ok":false,"error":"missing_file"}\n'
    exit 2
  fi
  case "$(printf '%s' "$apk" | tr '[:upper:]' '[:lower:]')" in
    *.apk) ;;
    *)
      printf '{"ok":false,"error":"not_apk"}\n'
      exit 2
      ;;
  esac
  local serial
  serial="$(adb_serial)"
  if [ -z "$serial" ]; then
    printf '{"ok":false,"error":"not_running"}\n'
    exit 3
  fi

  local output
  output="$("$ADB" -s "$serial" install -r -t "$apk" 2>&1)"
  if ! printf '%s' "$output" | grep -q "Success"; then
    printf '{"ok":false,"error":"install_failed","message":"%s"}\n' \
      "$(json_escape "$output")"
    exit 4
  fi

  local package abis warning=""
  package="$(apk_package "$apk")"
  abis="$(apk_abis "$apk")"
  if [ -n "$abis" ]; then
    case ",$abis," in
      *,x86_64,* | *,x86,*) ;;
      *) warning="This APK contains only $abis; the x86_64 AVD may refuse to start it" ;;
    esac
  fi
  printf '{"ok":true,"package":%s,"abis":%s,"warning":%s}\n' \
    "$(json_string_or_null "$package")" "$(json_string_or_null "$abis")" \
    "$(json_string_or_null "$warning")"
}

cmd_launch() {
  local pkg="${1:-}"
  if [ -z "$pkg" ]; then
    printf '{"ok":false,"error":"no_package"}\n'
    exit 2
  fi
  local serial
  serial="$(adb_serial)"
  if [ -z "$serial" ]; then
    printf '{"ok":false,"error":"not_running"}\n'
    exit 3
  fi
  local output
  output="$("$ADB" -s "$serial" shell monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 2>&1)"
  if printf '%s' "$output" | grep -q "No activities found"; then
    printf '{"ok":false,"error":"no_launcher","message":"%s"}\n' "$(json_escape "$output")"
    exit 4
  fi
  printf '{"ok":true,"package":"%s"}\n' "$(json_escape "$pkg")"
}

cmd_reverse() {
  local serial
  serial="$(adb_serial)"
  if [ -z "$serial" ]; then
    printf '{"ok":false,"error":"not_running"}\n'
    exit 3
  fi
  local ports=("$@")
  [ "${#ports[@]}" -gt 0 ] || ports=(8081)
  local port
  for port in "${ports[@]}"; do
    "$ADB" -s "$serial" reverse "tcp:$port" "tcp:$port" >/dev/null 2>&1 || true
  done
  printf '{"ok":true,"ports":[%s]}\n' "$(printf '"%s",' "${ports[@]}" | sed 's/,$//')"
}

cmd_display() {
  local serial
  serial="$(adb_serial)"
  if [ -z "$serial" ]; then
    printf '{"ok":false,"error":"not_running"}\n'
    exit 3
  fi
  if [ "${1:-reset}" = "reset" ]; then
    "$ADB" -s "$serial" shell wm size reset >/dev/null 2>&1 || true
    "$ADB" -s "$serial" shell wm density reset >/dev/null 2>&1 || true
    printf '{"ok":true,"serial":"%s","message":"Display reset to native size"}\n' "$serial"
    return 0
  fi
  local size="$1" density="${2:-}"
  "$ADB" -s "$serial" shell wm size "$size" >/dev/null 2>&1 || true
  if [ -n "$density" ]; then
    "$ADB" -s "$serial" shell wm density "$density" >/dev/null 2>&1 || true
  fi
  printf '{"ok":true,"serial":"%s","message":"Display set to %s"}\n' "$serial" "$size"
}

cmd="${1:-status}"
shift || true
case "$cmd" in
  status) cmd_status ;;
  start) cmd_start "$@" ;;
  stop) cmd_stop ;;
  view) cmd_view "$@" ;;
  install) cmd_install "$@" ;;
  launch) cmd_launch "$@" ;;
  reverse) cmd_reverse "$@" ;;
  display) cmd_display "$@" ;;
  logs) tail -n 80 "$LOG_DIR/emulator.log" 2>/dev/null ;;
  *)
    cat >&2 <<'USAGE'
usage: n8code-android status|start|stop|view|install|launch|reverse|logs
  start  [--mode panel|desktop|headless] [--software]
  view   --mode panel|desktop
  install <workspace-relative-or-absolute.apk>
  launch <package>
  reverse [ports...]
USAGE
    exit 2
    ;;
esac
