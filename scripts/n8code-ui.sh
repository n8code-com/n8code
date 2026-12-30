#!/usr/bin/env bash
# Shared progress-event helpers for the terminal installer TUI.
#
# When the install wrapper runs with a TTY it points N8CODE_UI_EVENTS at a file
# and renders a full-screen installer. Host scripts append plain pipe-separated
# event lines to that file:
#   STEP|id|label|percent
#   PROGRESS|done|total|detail
#   DETAIL|text
#   ERROR|text
#   DONE|percent
# Without N8CODE_UI_EVENTS (non-interactive runs, `install-host.sh` run by
# hand) every helper is a no-op and the normal output is printed.

# apt lock handling. unattended-upgrades runs shortly after boot and can hold
# /var/lib/dpkg/lock-frontend for several minutes; apt-get's lock timeout makes
# install/update wait for it instead of failing the host install. Override with
# N8CODE_APT_LOCK_TIMEOUT (seconds, default 30 minutes).
N8CODE_APT_LOCK_TIMEOUT="${N8CODE_APT_LOCK_TIMEOUT:-1800}"
n8code_apt_get() {
  DEBIAN_FRONTEND=noninteractive apt-get \
    -o "DPkg::Lock::Timeout=${N8CODE_APT_LOCK_TIMEOUT}" "$@"
}

# Sanitize one field of an event line. Newlines and the pipe delimiter would
# corrupt the line structure, so only per-field values are passed through this;
# the delimiters joining the fields stay intact.
n8code_ui_clean() {
  printf '%s' "${1:-}" | tr '|\r\n' '   '
}

# Append one event line: n8code_ui_event KIND [field ...]
n8code_ui_event() {
  [ -n "${N8CODE_UI_EVENTS:-}" ] || return 0
  local kind="$1" line field
  shift
  line="$kind"
  for field in "$@"; do
    line="${line}|$(n8code_ui_clean "$field")"
  done
  printf '%s\n' "$line" >>"$N8CODE_UI_EVENTS" 2>/dev/null || true
}

n8code_ui_step() {
  n8code_ui_event STEP "$1" "$2" "${3:-0}"
}

n8code_ui_progress() {
  n8code_ui_event PROGRESS "${1:-0}" "${2:-0}" "${3:-}"
}

n8code_ui_detail() {
  n8code_ui_event DETAIL "$*"
}

n8code_ui_error() {
  n8code_ui_event ERROR "$*"
}

n8code_ui_done() {
  n8code_ui_event DONE "${1:-100}"
}

# Run a command with its output appended to the installer log (or to the
# terminal when no TUI is active). A spinner detail line is emitted first.
n8code_ui_run() {
  local detail="$1"
  shift
  if [ -z "${N8CODE_UI_EVENTS:-}" ]; then
    "$@"
    return
  fi
  n8code_ui_detail "$detail"
  local log="${N8CODE_LOG_FILE:-/dev/null}"
  "$@" >>"$log" 2>&1 &
  local pid=$! rc=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.15
  done
  wait "$pid" || rc=$?
  return "$rc"
}

# Install apt packages while reporting a "label (done/total)" counter.
n8code_apt_install() {
  local label="$1"
  shift
  local log="${N8CODE_LOG_FILE:-}"
  if [ -z "${N8CODE_UI_EVENTS:-}" ] || [ -z "$log" ]; then
    n8code_apt_get install -y --no-install-recommends "$@"
    return
  fi
  n8code_ui_detail "$label"
  local total=0 baseline=0
  total="$(n8code_apt_get -s install -y --no-install-recommends "$@" 2>/dev/null \
    | grep -c '^Inst ' || true)"
  [ -n "$total" ] && [ "$total" -gt 0 ] 2>/dev/null || total="$#"
  baseline="$(grep -c '^Setting up ' "$log" 2>/dev/null || true)"
  [ -n "$baseline" ] || baseline=0
  n8code_ui_progress 0 "$total" "Preparing packages"
  n8code_apt_get install -y --no-install-recommends "$@" >>"$log" 2>&1 &
  local pid=$! rc=0 done_count=0 line
  while kill -0 "$pid" 2>/dev/null; do
    done_count="$(grep -c '^Setting up ' "$log" 2>/dev/null || true)"
    [ -n "$done_count" ] || done_count=0
    done_count=$((done_count - baseline))
    [ "$done_count" -lt 0 ] && done_count=0
    [ "$done_count" -gt "$total" ] && done_count="$total"
    line="$(grep '^Setting up ' "$log" 2>/dev/null | tail -1 | awk '{print $3}' | tr -d '()' || true)"
    n8code_ui_progress "$done_count" "$total" "${line:-Installing packages}"
    sleep 0.2
  done
  wait "$pid" || rc=$?
  if [ "$rc" -eq 0 ]; then
    n8code_ui_progress "$total" "$total" "Packages installed"
  else
    n8code_ui_progress "$done_count" "$total" "Package installation failed"
  fi
  return "$rc"
}

n8code_apt_update() {
  local label="${1:-Refreshing package lists}"
  local log="${N8CODE_LOG_FILE:-}"
  if [ -z "${N8CODE_UI_EVENTS:-}" ] || [ -z "$log" ]; then
    n8code_apt_get update
    return
  fi
  n8code_ui_progress 0 0 "$label"
  n8code_apt_get update >>"$log" 2>&1 &
  local pid=$! rc=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.2
  done
  wait "$pid" || rc=$?
  return "$rc"
}

# Run a docker/network command quietly with a spinner detail. Falls back to
# visible output when the TUI is not active.
n8code_quiet() {
  local detail="$1"
  shift
  if [ -z "${N8CODE_UI_EVENTS:-}" ]; then
    "$@"
    return
  fi
  n8code_ui_detail "$detail"
  "$@" >>"${N8CODE_LOG_FILE:-/dev/null}" 2>&1
}
