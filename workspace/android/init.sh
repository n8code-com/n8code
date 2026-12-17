#!/bin/bash
# Shared Android container entrypoint: adb server on every interface (so
# workspace containers on the shared network can connect) plus one headless
# emulator. The container is never CRIU-checkpointed: the emulator is a KVM
# guest, and workspace suspend only drops its adb connection.
set -euo pipefail

export ANDROID_HOME=/opt/android-sdk
export ANDROID_SDK_ROOT=/opt/android-sdk
export ANDROID_USER_HOME=/home/dev/android
export ANDROID_AVD_HOME=/home/dev/android/avd
export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"

# AVD state lives on the persistent ext4 volume, not the container layer.
mkdir -p "$ANDROID_AVD_HOME" /home/dev/android
chown -R dev:dev /home/dev/android 2>/dev/null || true

if ! runuser -u dev -- avdmanager list avd 2>/dev/null | grep -q "n8code-lite"; then
  echo no | runuser -u dev -- avdmanager create avd -n n8code-lite \
    -k "system-images;android-33;default;x86_64" -d pixel_6 --force || true
fi
# Lean profile (plans/android-avd.md lite): the default pixel_6 image asks for a
# 7.4 GB userdata partition, more than a typical server volume has.
AVD_CONFIG="${ANDROID_AVD_HOME}/n8code-lite.avd/config.ini"
if [ -f "$AVD_CONFIG" ]; then
  # avdmanager writes `key = value` with spaces: replace each line in place.
  for pair in \
    "disk.dataPartition.size=4G" \
    "sdcard.size=128M" \
    "hw.ramSize=1536" \
    "hw.cpu.ncore=2" \
    "hw.lcd.width=720" \
    "hw.lcd.height=1280" \
    "hw.lcd.density=320"; do
    key="${pair%%=*}"
    sed -i -E "s|^${key}[[:space:]]*=.*|${pair}|" "$AVD_CONFIG"
    grep -q "^${key}=" "$AVD_CONFIG" || echo "$pair" >>"$AVD_CONFIG"
  done
  chown dev:dev "$AVD_CONFIG"
  echo "AVD config: $(grep -E '^disk\.dataPartition\.size|^hw\.ramSize' "$AVD_CONFIG" | tr '\n' ' ')"
fi

# `-a` binds adb to 0.0.0.0:5037 instead of loopback, which is what lets a
# workspace container reach the emulator over the shared Docker network.
runuser -u dev -- adb -a nodaemon server &

accel="auto"
if [ -e /dev/kvm ]; then
  # The host device is root:kvm 0660; the emulator runs as dev.
  chmod 0666 /dev/kvm 2>/dev/null || true
else
  accel="off"
fi
# -partition-size caps the userdata partition (the system image default asks
# for more than a typical server volume has).
exec runuser -u dev -- emulator -avd n8code-lite \
  -no-window -no-audio -gpu swiftshader_indirect \
  -accel "$accel" -no-boot-anim -no-snapshot \
  -partition-size 4096
