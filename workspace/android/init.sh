#!/bin/bash
# Shared Android container entrypoint: adb server on every interface (so
# workspace containers on the shared network can connect), one headless
# emulator, and a KasmVNC viewer on :2 running scrcpy for the panel.
# The container is never CRIU-checkpointed: the emulator is a KVM guest, and
# workspace suspend only drops its adb connection.
set -euo pipefail

export ANDROID_HOME=/opt/android-sdk
export ANDROID_SDK_ROOT=/opt/android-sdk
export ANDROID_USER_HOME=/home/dev/android
export ANDROID_AVD_HOME=/home/dev/android/avd
export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$ANDROID_HOME/cmdline-tools/latest/bin:/opt/scrcpy:$PATH"

PROFILE="${N8CODE_ANDROID_PROFILE:-lite}"
case "$PROFILE" in
  lite)
    AVD_NAME="n8code-lite"
    SYSTEM_IMAGE="system-images;android-33;default;x86_64"
    RAM_MB=1536
    DATA_SIZE=4G
    LCD="720 1280 320"
    ;;
  pixel)
    AVD_NAME="n8code-pixel"
    SYSTEM_IMAGE="system-images;android-35;google_apis;x86_64"
    RAM_MB=2048
    DATA_SIZE=6G
    LCD="1080 2400 420"
    ;;
  *)
    echo "unknown N8CODE_ANDROID_PROFILE '$PROFILE' (expected lite or pixel)" >&2
    exit 64
    ;;
esac
echo "android profile: $PROFILE ($AVD_NAME)"

# The pixel system image is not baked (several GB most hosts never need):
# install it the first time the profile is selected.
if [ "$PROFILE" = "pixel" ] && \
   ! runuser -u dev -- sdkmanager --list_installed 2>/dev/null | grep -q "system-images;android-35;google_apis;x86_64"; then
  echo "downloading the pixel system image (first use of this profile)…"
  yes | runuser -u dev -- sdkmanager --licenses >/dev/null 2>&1 || true
  runuser -u dev -- sdkmanager "platforms;android-35" "system-images;android-35;google_apis;x86_64" \
    > /tmp/pixel-sdk.log 2>&1 || (tail -5 /tmp/pixel-sdk.log; exit 1)
fi

# AVD state lives on the persistent ext4 volume, not the container layer.
mkdir -p "$ANDROID_AVD_HOME" /home/dev/android
chown -R dev:dev /home/dev/android 2>/dev/null || true
printf '%s' "$PROFILE" > /home/dev/android/profile
chown dev:dev /home/dev/android/profile

if ! runuser -u dev -- avdmanager list avd 2>/dev/null | grep -q "$AVD_NAME"; then
  echo no | runuser -u dev -- avdmanager create avd -n "$AVD_NAME" \
    -k "$SYSTEM_IMAGE" -d pixel_6 --force || true
fi
# The emulator rewrites the data-partition size from the system image, so keep
# the host volume roomy enough for the default and only tune RAM/CPU/screen.
AVD_CONFIG="${ANDROID_AVD_HOME}/${AVD_NAME}.avd/config.ini"
if [ -f "$AVD_CONFIG" ]; then
  read -r W H D <<<"$LCD"
  for pair in "hw.ramSize=$RAM_MB" "hw.cpu.ncore=2" "hw.lcd.width=$W" "hw.lcd.height=$H" "hw.lcd.density=$D"; do
    key="${pair%%=*}"
    sed -i -E "s|^${key}[[:space:]]*=.*|${pair}|" "$AVD_CONFIG"
    grep -q "^${key}=" "$AVD_CONFIG" || echo "$pair" >>"$AVD_CONFIG"
  done
  echo "AVD config: $(grep -E '^hw\.ramSize|^hw\.lcd\.width' "$AVD_CONFIG" | tr '\n' ' ')"
fi

# adb on all interfaces: workspace containers reach the emulator over the
# shared Docker network.
runuser -u dev -- adb -a nodaemon server &

accel="auto"
if [ -e /dev/kvm ]; then
  chmod 0666 /dev/kvm 2>/dev/null || true
else
  accel="off"
fi

# A previous container may have left an emulator running (the AVD data volume
# survives restarts); its locks make a new emulator refuse to start.
pkill -f qemu-system 2>/dev/null || true
rm -f "${ANDROID_AVD_HOME}/${AVD_NAME}.avd/"*.lock 2>/dev/null || true

# SDL (scrcpy) needs a runtime dir.
install -d -m 0700 -o dev -g dev /tmp/runtime-dev

# Keep the emulator's output in a file: inheriting this shell's stdout would
# keep a command substitution (or the log pipe) open for its whole lifetime.
runuser -u dev -- emulator -avd "$AVD_NAME" -no-window -no-audio \
  -gpu swiftshader_indirect -accel "$accel" -no-boot-anim -no-snapshot \
  >/tmp/emulator.log 2>&1 &
echo "emulator pid $!"
for _ in $(seq 1 90); do
  # `|| true`: adb exits non-zero while the emulator is still booting, and
  # pipefail would end the script.
  serial="$(runuser -u dev -- adb devices 2>/dev/null | awk '/\tdevice$/{print $1; exit}' || true)"
  # `[ -n ... ] && break` would exit the script under set -e while empty.
  if [ -n "$serial" ]; then break; fi
  sleep 2
done
serial="${serial:-emulator-5554}"
echo "emulator serial: $serial"

# scrcpy needs Android's input service, which is only published once the
# emulator has fully booted. Launching scrcpy against a still-booting
# emulator kills it permanently ("No service published for: input") and
# leaves the panel viewer on a bare black X root window.
boot_completed=""
for _ in $(seq 1 90); do
  boot_completed="$(runuser -u dev -- adb -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
  if [ "$boot_completed" = "1" ]; then break; fi
  sleep 2
done
echo "boot_completed: ${boot_completed:-timeout}"

# Panel viewer: KasmVNC on :2 whose X session runs scrcpy against the emulator.
mkdir -p /home/dev/.vnc /etc/ssl/private
chown dev:dev /home/dev/.vnc
# KasmVNC serves HTTPS and needs a certificate that dev can read.
if [ ! -f /etc/ssl/private/ssl-cert-snakeoil.key ]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/ssl/private/ssl-cert-snakeoil.key \
    -out /etc/ssl/certs/ssl-cert-snakeoil.pem \
    -subj "/CN=n8code-android" >/dev/null 2>&1 || true
fi
chown dev:dev /etc/ssl/private/ssl-cert-snakeoil.key /etc/ssl/certs/ssl-cert-snakeoil.pem 2>/dev/null || true
chmod 0755 /etc/ssl/private 2>/dev/null || true
runuser -u dev -- bash -c "printf 'n8codevnc\nn8codevnc\n' | kasmvncpasswd -u dev -w" >/dev/null 2>&1 || true
cat > /home/dev/.vnc/kasmvnc.yaml <<'EOF'
network:
  protocol: http
  interface: 0.0.0.0
  websocket_port: 6082
  ssl:
    require_ssl: false
desktop:
  resolution:
    width: 720
    height: 1280
  allow_resize: true
  pixel_depth: 24
EOF
chown -R dev:dev /home/dev/.vnc
# Same invocation as the workspace Android panel (workspace-android.sh):
# KasmVNC just provides display :2, scrcpy is started on it separately.
runuser -u dev -- env HOME=/home/dev kasmvncserver :2 \
  -fg -geometry 720x1280 -depth 24 -SecurityTypes None -disableBasicAuth \
  -select-de manual -interface 0.0.0.0 -websocketPort 6082 -noxstartup \
  >/tmp/kasm-android.log 2>&1 &
for _ in $(seq 1 30); do
  if (exec 3<>/dev/tcp/127.0.0.1/6082) 2>/dev/null; then break; fi
  sleep 2
done
# Supervised: scrcpy must come back after any early-boot or X-ready race
# instead of leaving the viewer black for the container's lifetime.
(
  while true; do
    runuser -u dev -- env HOME=/home/dev DISPLAY=:2 XDG_RUNTIME_DIR=/tmp/runtime-dev \
      scrcpy --serial "$serial" --no-audio --window-title Android \
      >>/tmp/scrcpy-android.log 2>&1 || true
    echo "scrcpy exited; restarting in 2s" >>/tmp/scrcpy-android.log
    sleep 2
  done
) &
echo "android viewer on :2 port 6082"

# Keep the container alive for as long as the emulator runs.
wait
