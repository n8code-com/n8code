#!/usr/bin/env bash
# Bake the Android SDK, emulator and one AVD into a N8code workspace image.
#
# Run as root inside a temporary container created from the current image, then
# publish the container (see infra/incus/README.md). This is intentionally a
# separate script: scripts/workspace-inplace.sh runs on every workspace start
# and must stay cheap.
#
# The x86_64 system image only runs with hardware acceleration through
# /dev/kvm. Hosts without nested virtualization (the current Contabo VPS) can
# still boot it with `--software`, but that is extremely slow.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=l
export NEEDRESTART_SUSPEND=1

ANDROID_HOME="${ANDROID_HOME:-/opt/android-sdk}"
# AVD profile presets. "lite" is the default: AOSP system image (no Play
# services), 1.5 GB guest RAM, 2 GB data partition and a panel-sized screen,
# so it fits small shared hosts. "pixel" keeps the full Pixel 6 / Android 15
# google_apis setup. "build-only" installs SDK tooling with no system image
# or AVD (compile APKs without running a device).
ANDROID_PROFILE="${N8CODE_ANDROID_PROFILE:-lite}"
case "$ANDROID_PROFILE" in
  lite)
    ANDROID_API="${N8CODE_ANDROID_API:-33}"
    AVD_NAME="${N8CODE_AVD_NAME:-n8code-lite}"
    SYSTEM_IMAGE="${N8CODE_ANDROID_IMAGE:-system-images;android-${ANDROID_API};default;x86_64}"
    AVD_DEVICE="${N8CODE_ANDROID_DEVICE:-pixel_4}"
    AVD_RAM_MB=1536; AVD_HEAP_MB=512; AVD_DATA_SIZE=2G; AVD_CORES=2
    AVD_LCD_WIDTH=720; AVD_LCD_HEIGHT=1280; AVD_LCD_DENSITY=320
    ;;
  pixel)
    ANDROID_API="${N8CODE_ANDROID_API:-35}"
    AVD_NAME="${N8CODE_AVD_NAME:-n8code}"
    SYSTEM_IMAGE="${N8CODE_ANDROID_IMAGE:-system-images;android-${ANDROID_API};google_apis;x86_64}"
    AVD_DEVICE="${N8CODE_ANDROID_DEVICE:-pixel_6}"
    AVD_RAM_MB=2048; AVD_HEAP_MB=512; AVD_DATA_SIZE=6G; AVD_CORES=4
    AVD_LCD_WIDTH=1080; AVD_LCD_HEIGHT=2400; AVD_LCD_DENSITY=420
    ;;
  build-only)
    ANDROID_API="${N8CODE_ANDROID_API:-35}"
    AVD_NAME="${N8CODE_AVD_NAME:-n8code}"
    SYSTEM_IMAGE="${N8CODE_ANDROID_IMAGE:-system-images;android-${ANDROID_API};google_apis;x86_64}"
    AVD_DEVICE="${N8CODE_ANDROID_DEVICE:-pixel_6}"
    AVD_RAM_MB=2048; AVD_HEAP_MB=512; AVD_DATA_SIZE=6G; AVD_CORES=4
    AVD_LCD_WIDTH=1080; AVD_LCD_HEIGHT=2400; AVD_LCD_DENSITY=420
    ;;
  *)
    echo "unknown N8CODE_ANDROID_PROFILE '$ANDROID_PROFILE' (expected lite, pixel or build-only)" >&2
    exit 1
    ;;
esac
SKIP_IMAGE="${N8CODE_ANDROID_SKIP_IMAGE:-0}"
[ "$ANDROID_PROFILE" = "build-only" ] && SKIP_IMAGE=1
BUILD_TOOLS="${N8CODE_ANDROID_BUILD_TOOLS:-35.0.0}"
SCRCPY_VERSION="${N8CODE_SCRCPY_VERSION:-5.0.1}"
SCRCPY_DIR="${N8CODE_SCRCPY_DIR:-/opt/scrcpy}"
CMDLINE_URL="${N8CODE_ANDROID_CMDLINE_URL:-https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip}"
JAVA_HOME="${JAVA_HOME:-/usr/lib/jvm/java-17-openjdk-amd64}"
SDKMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
AVDMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager"
AVD_CONFIG="/home/dev/.android/avd/${AVD_NAME}.avd/config.ini"

log() { printf '\n\033[1;34m[n8code-android]\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[n8code-android]\033[0m %s\n' "$*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
  echo "workspace-android-bake.sh must run as root" >&2
  exit 1
fi
if ! id -u dev >/dev/null 2>&1; then
  echo "the dev user is missing; run scripts/workspace-inplace.sh first" >&2
  exit 1
fi

log "Installing host-side Android/emulator dependencies"
apt-get update
apt-get install -y --no-install-recommends \
  openjdk-17-jdk-headless unzip zip curl ca-certificates \
  x11-utils scrcpy \
  libpulse0 libx11-xcb1 libxcb1 libxcb-dri3-0 libxcb-present0 libxcb-sync1 \
  libxcb-xfixes0 libxshmfence1 libgbm1 libglu1-mesa libnspr4 libnss3 \
  libxcursor1 libxi6 libxtst6 libxrandr2 libxcomposite1 libxdamage1 \
  libasound2t64 libatomic1

install -d -m 0755 "$ANDROID_HOME"

# Ubuntu 24.04 ships scrcpy 1.25, which cannot drive Android 15 (the
# SurfaceControl signature changed). Install the portable 5.x release; the
# archive package still supplies the SDL/ffmpeg dependencies.
if [ ! -x "$SCRCPY_DIR/scrcpy" ]; then
  log "Installing scrcpy ${SCRCPY_VERSION} from the upstream release"
  scrcpy_archive="$(mktemp "${TMPDIR:-/tmp}/n8code-scrcpy.XXXXXX.tar.gz")"
  curl --proto '=https' --tlsv1.2 -fL --retry 3 --retry-delay 2 -o "$scrcpy_archive" \
    "https://github.com/Genymobile/scrcpy/releases/download/v${SCRCPY_VERSION}/scrcpy-linux-x86_64-v${SCRCPY_VERSION}.tar.gz" \
    || { rm -f "$scrcpy_archive"; exit 1; }
  rm -rf "$SCRCPY_DIR"
  install -d -m 0755 "$SCRCPY_DIR"
  tar -xzf "$scrcpy_archive" -C "$SCRCPY_DIR" --strip-components=1
  rm -f "$scrcpy_archive"
fi
chmod 0755 "$SCRCPY_DIR/scrcpy"
ln -sf "$SCRCPY_DIR/scrcpy" /usr/local/bin/scrcpy
"$SCRCPY_DIR/scrcpy" --version 2>/dev/null | head -1 || true

if [ ! -x "$SDKMANAGER" ]; then
  log "Downloading Android command-line tools"
  tools_zip="$(mktemp "${TMPDIR:-/tmp}/n8code-cmdline-tools.XXXXXX.zip")"
  curl --proto '=https' --tlsv1.2 -fL --retry 3 --retry-delay 2 -o "$tools_zip" "$CMDLINE_URL" \
    || { rm -f "$tools_zip"; exit 1; }
  rm -rf "$ANDROID_HOME/cmdline-tools"
  install -d -m 0755 "$ANDROID_HOME/cmdline-tools"
  unzip -q "$tools_zip" -d "$ANDROID_HOME/cmdline-tools"
  mv "$ANDROID_HOME/cmdline-tools/cmdline-tools" "$ANDROID_HOME/cmdline-tools/latest"
  rm -f "$tools_zip"
fi

export JAVA_HOME
export ANDROID_HOME
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"

# The SDK licence files live under $ANDROID_HOME/licenses, so accepting them as
# root is enough for the dev-user AVD manager later.
# sdkmanager stops reading stdin when it finishes, which gives `yes` SIGPIPE.
# Disable pipefail for these two pipelines so the exit status is sdkmanager's.
log "Accepting Android SDK licences"
(set +o pipefail; yes | "$SDKMANAGER" --licenses >/dev/null 2>&1) || true

log "Installing platform-tools, emulator, build-tools and ${SYSTEM_IMAGE}"
# Keep the system image optional at call sites that only want the tooling:
# N8CODE_ANDROID_SKIP_IMAGE=1 skips the multi-gigabyte download.
PACKAGES=("platform-tools" "emulator" "platforms;android-${ANDROID_API}" "build-tools;${BUILD_TOOLS}")
if [ "$SKIP_IMAGE" != "1" ]; then
  PACKAGES+=("$SYSTEM_IMAGE")
fi
if ! (set +o pipefail; yes | "$SDKMANAGER" --install "${PACKAGES[@]}"); then
  echo "sdkmanager failed to install the Android packages" >&2
  exit 1
fi

# Pre-rename images created a "cloud9" AVD whose first boot never completed
# (no userdata image), so removing it loses nothing and stops the runtime
# helper from adopting the stale AVD instead of the one created below.
if [ -d /home/dev/.android/avd/cloud9.avd ]; then
  log "Removing legacy cloud9 AVD (pre-rename, never booted)"
  rm -rf /home/dev/.android/avd/cloud9.avd /home/dev/.android/avd/cloud9.ini
fi

if [ "$SKIP_IMAGE" != "1" ] && [ ! -f "$AVD_CONFIG" ]; then
  log "Creating the ${AVD_NAME} AVD (${ANDROID_PROFILE} profile)"
  install -d -m 0755 -o dev -g dev /home/dev/.android /home/dev/.android/avd
  runuser -u dev -- env \
    HOME=/home/dev \
    ANDROID_HOME="$ANDROID_HOME" \
    ANDROID_SDK_ROOT="$ANDROID_HOME" \
    JAVA_HOME="$JAVA_HOME" \
    PATH="$PATH" \
    bash -lc "echo no | '$AVDMANAGER' create avd -n '$AVD_NAME' -k '$SYSTEM_IMAGE' -d '$AVD_DEVICE' --force"
fi

set_avd() {
  local key="$1"
  local value="$2"
  [ -f "$AVD_CONFIG" ] || return 0
  if grep -q "^${key}=" "$AVD_CONFIG"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$AVD_CONFIG"
  else
    printf '%s=%s\n' "$key" "$value" >>"$AVD_CONFIG"
  fi
}

if [ -f "$AVD_CONFIG" ]; then
  log "Tuning the AVD for a headless workspace (${AVD_RAM_MB} MB guest RAM, ${AVD_DATA_SIZE} data, ${AVD_CORES} cores)"
  set_avd hw.ramSize "$AVD_RAM_MB"
  set_avd hw.heapSize "$AVD_HEAP_MB"
  set_avd hw.cpu.ncore "$AVD_CORES"
  set_avd disk.dataPartition.size "$AVD_DATA_SIZE"
  set_avd hw.lcd.width "$AVD_LCD_WIDTH"
  set_avd hw.lcd.height "$AVD_LCD_HEIGHT"
  set_avd hw.lcd.density "$AVD_LCD_DENSITY"
  set_avd hw.keyboard yes
  set_avd hw.gpu.enabled yes
  set_avd hw.gpu.mode guest
  set_avd showDeviceFrame no
  chown -R dev:dev /home/dev/.android
fi

cat >/etc/profile.d/n8code-android.sh <<'PROFILE'
export ANDROID_HOME="${ANDROID_HOME:-/opt/android-sdk}"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
case ":$PATH:" in
  *":$ANDROID_HOME/platform-tools:"*) ;;
  *) export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH" ;;
esac
PROFILE
chmod 0644 /etc/profile.d/n8code-android.sh

install -d -m 0755 /etc/n8code
printf 'sdk=%s\napi=%s\navd=%s\nimage=%s\nprofile=%s\n' \
  "$ANDROID_HOME" "$ANDROID_API" "$AVD_NAME" "$SYSTEM_IMAGE" "$ANDROID_PROFILE" >/etc/n8code/android-image

log "Android image contents"
du -sh "$ANDROID_HOME" 2>/dev/null || true
du -sh /home/dev/.android/avd 2>/dev/null || true
if [ -x "$ANDROID_HOME/emulator/emulator" ]; then
  "$ANDROID_HOME/emulator/emulator" -version 2>/dev/null | head -2 || true
fi
log "Done. Publish the container to keep the AVD in the stable image."
