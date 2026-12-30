#!/bin/bash
# Shared Android viewer/controller entrypoint: adb connected to the Redroid
# device on the shared Android network, KasmVNC on display :1 (port 6082),
# and a supervised scrcpy window sized to the requested device dimensions.
set -u

TARGET="${N8CODE_ANDROID_TARGET:-n8code-android-device:5555}"
WIDTH="${N8CODE_ANDROID_WIDTH:-720}"
HEIGHT="${N8CODE_ANDROID_HEIGHT:-1280}"
WEB_PORT=6082

SERIAL=""
for _ in $(seq 1 60); do
  adb connect "$TARGET" >/dev/null 2>&1 || true
  SERIAL="$(adb devices 2>/dev/null | tr -d '\r' | awk -F'\t' -v target="$TARGET" '$1 == target && $2 == "device" { print $1; exit }' || true)"
  [ -n "$SERIAL" ] && break
  sleep 2
done
if [ -z "$SERIAL" ]; then
  SERIAL="$(adb devices 2>/dev/null | tr -d '\r' | awk -F'\t' '$2 == "device" { print $1; exit }' || true)"
fi
SERIAL="${SERIAL:-$TARGET}"
echo "android viewer target: $TARGET serial: $SERIAL ${WIDTH}x${HEIGHT}"

mkdir -p /home/dev/.vnc /etc/ssl/private
if [ ! -f /etc/ssl/private/ssl-cert-snakeoil.key ]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/ssl/private/ssl-cert-snakeoil.key \
    -out /etc/ssl/certs/ssl-cert-snakeoil.pem \
    -subj "/CN=n8code-android" >/dev/null 2>&1 || true
fi
chown dev:dev /etc/ssl/private/ssl-cert-snakeoil.key /etc/ssl/certs/ssl-cert-snakeoil.pem 2>/dev/null || true
chmod 0755 /etc/ssl/private 2>/dev/null || true
pw="$(openssl rand -hex 16)"; runuser -u dev -- bash -c "printf '%s\n%s\n' '$pw' '$pw' | kasmvncpasswd -u dev -w" >/dev/null 2>&1 || true
cat > /home/dev/.vnc/kasmvnc.yaml <<EOF
network:
  protocol: http
  interface: 0.0.0.0
  websocket_port: ${WEB_PORT}
  ssl:
    require_ssl: false
desktop:
  resolution:
    width: ${WIDTH}
    height: ${HEIGHT}
  allow_resize: true
  pixel_depth: 24
EOF
chown -R dev:dev /home/dev/.vnc

rm -f /tmp/.X1-lock /tmp/.X11-unix/X1 2>/dev/null || true
runuser -u dev -- env HOME=/home/dev kasmvncserver :1 \
  -fg -geometry "${WIDTH}x${HEIGHT}" -depth 24 -SecurityTypes None -disableBasicAuth \
  -select-de manual -interface 0.0.0.0 -websocketPort "$WEB_PORT" -noxstartup \
  >/tmp/kasm-android.log 2>&1 &
for _ in $(seq 1 30); do
  if (exec 3<>/dev/tcp/127.0.0.1/"$WEB_PORT") 2>/dev/null; then break; fi
  sleep 2
done

# scrcpy needs Android's input service: wait for full boot before launching it.
for _ in $(seq 1 90); do
  BOOT="$(adb -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
  [ "$BOOT" = "1" ] && break
  sleep 2
done

# Supervised: scrcpy must come back after any early-boot or X-ready race
# instead of leaving the viewer black for the container's lifetime.
(
  while true; do
    runuser -u dev -- env HOME=/home/dev DISPLAY=:1 XDG_RUNTIME_DIR=/tmp/runtime-dev \
      scrcpy --serial "$SERIAL" --no-audio --window-title Android \
      --window-width="$WIDTH" --window-height="$HEIGHT" \
      >>/tmp/scrcpy-android.log 2>&1 || true
    echo "scrcpy exited; restarting in 2s" >>/tmp/scrcpy-android.log
    sleep 2
  done
) &

# Keep the container alive for the supervised scrcpy loop. `wait` with no PID
# waits for every background job; kasmvncserver's runuser wrapper exits after
# launching Xvnc, so waiting on only that PID would immediately end the init.
wait
