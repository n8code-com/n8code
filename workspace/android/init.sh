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

# `-a` binds adb to 0.0.0.0:5037 instead of loopback, which is what lets a
# workspace container reach the emulator over the shared Docker network.
runuser -u dev -- adb -a nodaemon server &

accel="auto"
[ -e /dev/kvm ] || accel="off"
exec runuser -u dev -- emulator -avd n8code-lite \
  -no-window -no-audio -gpu swiftshader_indirect \
  -accel "$accel" -no-boot-anim -no-snapshot
