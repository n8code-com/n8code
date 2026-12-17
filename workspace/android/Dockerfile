# Shared Android container image (one per server, KVM hosts for acceleration).
#
# The emulator is itself a VM (KVM), so it can never be CRIU-checkpointed and
# lives outside workspace containers: workspaces reach it over the shared adb
# port. The panel viewer is a KasmVNC session on :2 running scrcpy against the
# emulator, so the Android screen is visible in the workbench panel.
# Built on the customer's host from the official Ubuntu base; the SDK comes
# from Google's command-line tools (same versions as the workspace bake).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    ANDROID_HOME=/opt/android-sdk \
    ANDROID_SDK_ROOT=/opt/android-sdk \
    ANDROID_USER_HOME=/home/dev/android \
    ANDROID_AVD_HOME=/home/dev/android/avd

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git jq less openssh-server procps python3 unzip zip \
      openjdk-17-jdk-headless adb x11-utils x11-xserver-utils xauth dbus-x11 \
      libpulse0 libx11-xcb1 libxcb1 libxcb-dri3-0 libxcb-present0 libxcb-sync1 \
      libxcb-xfixes0 libxshmfence1 libgbm1 libglu1-mesa libnspr4 libnss3 \
      libxcursor1 libxi6 libxtst6 libxrandr2 libxcomposite1 libxdamage1 \
      libasound2t64 libatomic1 \
 && apt-get install -y --no-install-recommends \
      ffmpeg libsdl2-2.0-0 libusb-1.0-0 \
 && curl -fsSL -o /tmp/kasmvnc.deb \
      "https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb" \
 && apt-get install -y /tmp/kasmvnc.deb \
 && rm -f /tmp/kasmvnc.deb \
 && rm -rf /var/lib/apt/lists/* \
 && (groupadd -g 1001 dev || true) \
 && (useradd -m -u 1001 -g dev -s /bin/bash dev || true) \
 && mkdir -p /opt/android-sdk/cmdline-tools /home/dev/android \
 && chown -R dev:dev /home/dev

# scrcpy 5.x from the upstream release (Ubuntu's 1.25 cannot drive newer Android).
RUN curl -fsSL -o /tmp/scrcpy.tar.gz \
      "https://github.com/Genymobile/scrcpy/releases/download/v5.0.1/scrcpy-linux-x86_64-v5.0.1.tar.gz" \
 && mkdir -p /opt/scrcpy \
 && tar -xzf /tmp/scrcpy.tar.gz -C /opt/scrcpy --strip-components=1 \
 && rm -f /tmp/scrcpy.tar.gz \
 && ln -sf /opt/scrcpy/scrcpy /usr/local/bin/scrcpy

ENV PATH=/opt/android-sdk/platform-tools:/opt/android-sdk/emulator:/opt/android-sdk/cmdline-tools/latest/bin:/opt/scrcpy:$PATH

RUN curl -fsSL -o /tmp/cmdline-tools.zip \
      "https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip" \
 && unzip -q /tmp/cmdline-tools.zip -d /opt/android-sdk/cmdline-tools \
 && mv /opt/android-sdk/cmdline-tools/cmdline-tools /opt/android-sdk/cmdline-tools/latest \
 && rm -f /tmp/cmdline-tools.zip

# The lite profile is baked (Android 13 AOSP, small). The pixel profile
# (Android 15, Google APIs) is pulled on demand when it is selected: its system
# image is several GB and most hosts never need it.
RUN yes | sdkmanager --licenses >/dev/null 2>&1 || true
RUN sdkmanager \
      "platform-tools" "emulator" \
      "platforms;android-33" "build-tools;35.0.0" \
      "system-images;android-33;default;x86_64" \
      > /tmp/sdkmanager.log 2>&1 || (tail -20 /tmp/sdkmanager.log; exit 1)

# Small late layer on purpose: adding a package to the big RUN above would
# invalidate the multi-gigabyte SDK layer below it.
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssl \
 && rm -rf /var/lib/apt/lists/*

COPY init.sh /usr/local/bin/n8code-android-init
RUN chmod 0755 /usr/local/bin/n8code-android-init

# adb server, emulator console/adb and the KasmVNC panel viewer.
EXPOSE 5037 5554 5555 6082

ENTRYPOINT ["/usr/local/bin/n8code-android-init"]
