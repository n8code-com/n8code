# Shared Android container image (one per server, KVM hosts for acceleration).
#
# The emulator is itself a VM (KVM), so it can never be CRIU-checkpointed and
# lives outside workspace containers: workspaces reach it over the shared adb
# port. Built on the customer's host from the official Ubuntu base; the SDK
# comes from Google's command-line tools (same versions as the workspace bake).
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
      openjdk-17-jdk-headless adb x11-utils \
      libpulse0 libx11-xcb1 libxcb1 libxcb-dri3-0 libxcb-present0 libxcb-sync1 \
      libxcb-xfixes0 libxshmfence1 libgbm1 libglu1-mesa libnspr4 libnss3 \
      libxcursor1 libxi6 libxtst6 libxrandr2 libxcomposite1 libxdamage1 \
      libasound2t64 libatomic1 \
 && rm -rf /var/lib/apt/lists/* \
 && (groupadd -g 1001 dev || true) \
 && (useradd -m -u 1001 -g dev -s /bin/bash dev || true) \
 && mkdir -p /opt/android-sdk/cmdline-tools /home/dev/android \
 && chown -R dev:dev /home/dev

ENV PATH=/opt/android-sdk/platform-tools:/opt/android-sdk/emulator:/opt/android-sdk/cmdline-tools/latest/bin:$PATH

RUN curl -fsSL -o /tmp/cmdline-tools.zip \
      "https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip" \
 && unzip -q /tmp/cmdline-tools.zip -d /opt/android-sdk/cmdline-tools \
 && mv /opt/android-sdk/cmdline-tools/cmdline-tools /opt/android-sdk/cmdline-tools/latest \
 && rm -f /tmp/cmdline-tools.zip

RUN yes | sdkmanager --licenses >/dev/null 2>&1 || true
RUN sdkmanager \
      "platform-tools" "emulator" \
      "platforms;android-33" "build-tools;35.0.0" \
      "system-images;android-33;default;x86_64" \
      > /tmp/sdkmanager.log 2>&1 || (tail -20 /tmp/sdkmanager.log; exit 1)

COPY init.sh /usr/local/bin/n8code-android-init
RUN chmod 0755 /usr/local/bin/n8code-android-init

# adb server, emulator console and emulator adb port.
EXPOSE 5037 5554 5555

ENTRYPOINT ["/usr/local/bin/n8code-android-init"]
