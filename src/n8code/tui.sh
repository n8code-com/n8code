# ---------------------------------------------------------------------------
# Full-screen terminal installer (TTY only; N8CODE_NO_UI=1 or pipes use logs)
# ---------------------------------------------------------------------------
UI_ACTIVE=0
UI_EVENTS_FILE=""
UI_STOP_FILE=""
UI_RENDER_PID=""
UI_LOG_PATH=""
UI_START_TIME=0
UI_FRAME=0
UI_LINE_CURSOR=0
UI_ERROR_TEXT=""
UI_DETAIL_TEXT=""
UI_PROGRESS_DONE=0
UI_PROGRESS_TOTAL=0
UI_STEP_IDS=()
UI_STEP_LABELS=()
UI_STEP_STATES=()
UI_STEP_PERCENTS=()
UI_CURRENT_STEP=-1

ui_color_enabled() {
  [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ]
}

ui_color() {
  if ui_color_enabled; then printf '\033[%sm' "$1"; fi
}

# Sanitize one event field. The pipe delimiter is structural; only values are
# passed through this, then the fields are joined with '|' untouched.
ui_clean_field() {
  printf '%s' "${1:-}" | tr '|\r\n' '   '
}

# Append one event line: ui_emit_event KIND [field ...]
ui_emit_event() {
  [ "$UI_ACTIVE" = "1" ] && [ -n "$UI_EVENTS_FILE" ] || return 0
  local kind="$1" line field
  shift
  line="$kind"
  for field in "$@"; do
    line="${line}|$(ui_clean_field "$field")"
  done
  printf '%s\n' "$line" >>"$UI_EVENTS_FILE" 2>/dev/null || true
}

# Append a pre-formatted event line (newlines stripped only; callers must
# sanitize field values themselves).
ui_emit_line() {
  [ "$UI_ACTIVE" = "1" ] && [ -n "$UI_EVENTS_FILE" ] || return 0
  local line
  line="$(printf '%s' "$*" | tr '\r\n' '  ')"
  printf '%s\n' "$line" >>"$UI_EVENTS_FILE" 2>/dev/null || true
}

ui_emit_step() {
  ui_emit_event STEP "$1" "$2" "${3:-0}"
}

ui_handle_event() {
  local line="$1" kind a b c d
  IFS='|' read -r kind a b c d <<<"$line"
  case "$kind" in
    STEP)
      local idx=-1 i
      for i in "${!UI_STEP_IDS[@]}"; do
        if [ "${UI_STEP_IDS[$i]}" = "$a" ]; then idx=$i; break; fi
      done
      if [ "$idx" -lt 0 ]; then
        idx="${#UI_STEP_IDS[@]}"
        UI_STEP_IDS+=("$a")
        UI_STEP_LABELS+=("$b")
        UI_STEP_STATES+=("active")
        UI_STEP_PERCENTS+=("${c:-0}")
      else
        UI_STEP_LABELS[$idx]="$b"
        UI_STEP_STATES[$idx]="active"
        UI_STEP_PERCENTS[$idx]="${c:-0}"
      fi
      for i in "${!UI_STEP_IDS[@]}"; do
        if [ "$i" -lt "$idx" ] && [ "${UI_STEP_STATES[$i]}" = "active" ]; then
          UI_STEP_STATES[$i]="done"
        fi
      done
      UI_CURRENT_STEP="$idx"
      UI_PROGRESS_DONE=0
      UI_PROGRESS_TOTAL=0
      UI_DETAIL_TEXT=""
      ;;
    PROGRESS)
      UI_PROGRESS_DONE="${a:-0}"
      UI_PROGRESS_TOTAL="${b:-0}"
      UI_DETAIL_TEXT="$c"
      ;;
    DETAIL)
      UI_DETAIL_TEXT="$a"
      ;;
    ERROR)
      UI_ERROR_TEXT="$a"
      if [ "$UI_CURRENT_STEP" -ge 0 ]; then
        UI_STEP_STATES[$UI_CURRENT_STEP]="failed"
      fi
      ;;
    DONE)
      local i
      for i in "${!UI_STEP_IDS[@]}"; do
        UI_STEP_STATES[$i]="done"
      done
      UI_CURRENT_STEP=-1
      UI_PROGRESS_DONE=0
      UI_PROGRESS_TOTAL=0
      ;;
  esac
}

ui_step_icon() {
  local state="$1" frame="$2"
  local -a spinners=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
  case "$state" in
    done) printf '✓' ;;
    failed) printf '✗' ;;
    active) printf '%s' "${spinners[$((frame % 10))]}" ;;
    *) printf '·' ;;
  esac
}

ui_render_line() {
  printf '\033[2K%s\n' "$1"
}

ui_draw() {
  local C0 C1 C2 C3 C4 CB CD CR
  C0="$(ui_color '0')"
  C1="$(ui_color '38;5;51')"
  C2="$(ui_color '38;5;213')"
  C3="$(ui_color '38;5;114')"
  C4="$(ui_color '38;5;220')"
  CB="$(ui_color '1')"
  CD="$(ui_color '2')"
  CR="$(ui_color '31')"
  local elapsed=$((SECONDS - UI_START_TIME))
  local etime
  etime="$(printf '%02d:%02d' $((elapsed / 60)) $((elapsed % 60)))"
  local logo=(
    '  ███╗   ██╗ █████╗   ██████╗ ██████╗ ██████╗ ███████╗'
    '  ████╗  ██║██╔══██╗ ██╔════╝██╔═══██╗██╔══██╗██╔════╝'
    '  ██╔██╗ ██║╚█████╔╝ ██║     ██║   ██║██║  ██║█████╗  '
    '  ██║╚██╗██║██╔══██╗ ██║     ██║   ██║██║  ██║██╔══╝  '
    '  ██║ ╚████║╚█████╔╝ ╚██████╗╚██████╔╝██████╔╝███████╗'
    '  ╚═╝  ╚═══╝ ╚════╝   ╚═════╝ ╚═════╝ ╚═════╝ ╚══════╝'
  )
  printf '\033[H'
  printf '\033[2K\n'
  local l
  for l in "${logo[@]}"; do
    printf '\033[2K%b%s%b\n' "$CB$C1" "$l" "$C0"
  done
  printf '\033[2K  %bN8 CODE%b %b//%b %bHOST INSTALLER%b  %b self-hosted workspace node · docker + criu + core %b\n' \
    "$CB$C2" "$C0" "$CD" "$C0" "$CB$CD" "$C0" "$CD" "$C0"
  printf '\033[2K\n'
  printf '\033[2K  %bnode%b    %s (%s)\n' "$CD" "$C0" "${UI_INFO_LABEL:-server}" "${UI_INFO_HOST:-unknown}"
  printf '\033[2K  %bsystem%b  %s · %s vCPU · %s MB RAM\n' "$CD" "$C0" "${UI_INFO_OS:-Linux}" "${UI_INFO_CPU:-?}" "${UI_INFO_MEM:-?}"
  printf '\033[2K  %bfeatures%b %s\n' "$CD" "$C0" "${UI_INFO_FEATURES:-none}"
  printf '\033[2K  %b%s%b\n' "$CD" "──────────────────────────────────────────────────────────────────────────" "$C0"

  local i state label icon percent row_color extra suffix
  for i in "${!UI_STEP_IDS[@]}"; do
    state="${UI_STEP_STATES[$i]}"
    label="${UI_STEP_LABELS[$i]}"
    icon="$(ui_step_icon "$state" "$UI_FRAME")"
    case "$state" in
      done) row_color="$C3" ;;
      failed) row_color="$CR" ;;
      active) row_color="$C4" ;;
      *) row_color="$CD" ;;
    esac
    suffix=""
    if [ "$i" = "$UI_CURRENT_STEP" ] && [ "$state" = "active" ] && [ "$UI_PROGRESS_TOTAL" -gt 0 ] 2>/dev/null; then
      suffix=" (${UI_PROGRESS_DONE}/${UI_PROGRESS_TOTAL})"
    fi
    printf '\033[2K  %b[%s]%b %bStep %d:%b %s%s\n' "$row_color" "$icon" "$C0" "$CD" "$((i + 1))" "$C0" "$label" "$suffix"
    if [ "$i" = "$UI_CURRENT_STEP" ] && [ "$state" = "active" ]; then
      if [ "$UI_PROGRESS_TOTAL" -gt 0 ] 2>/dev/null; then
        local width=24 filled=0 pct=0
        pct=$((UI_PROGRESS_DONE * 100 / UI_PROGRESS_TOTAL))
        [ "$pct" -gt 100 ] && pct=100
        filled=$((UI_PROGRESS_DONE * width / UI_PROGRESS_TOTAL))
        local bar="" j
        for ((j = 0; j < width; j += 1)); do
          if [ "$j" -lt "$filled" ]; then bar="${bar}█"; else bar="${bar}░"; fi
        done
        printf '\033[2K      %b%s%b %d/%d  %b%s%b\n' "$C1" "$bar" "$C0" "$UI_PROGRESS_DONE" "$UI_PROGRESS_TOTAL" "$CD" "${UI_DETAIL_TEXT}" "$C0"
      elif [ -n "$UI_DETAIL_TEXT" ]; then
        printf '\033[2K      %b→ %s%b\n' "$CD" "$UI_DETAIL_TEXT" "$C0"
      fi
    fi
  done
  if [ -n "$UI_ERROR_TEXT" ]; then
    printf '\033[2K\n'
    printf '\033[2K  %bERROR%b %s\n' "$CR$CB" "$C0" "$UI_ERROR_TEXT"
  fi
  printf '\033[2K\n'
  printf '\033[2K  %belapsed%b %s   %blog%b %s\n' "$CD" "$C0" "$etime" "$CD" "$C0" "${UI_LOG_PATH:-/var/lib/n8code/install.log}"
  printf '\033[2K\033[J'
}

ui_render_loop() {
  local line total=0 i count
  local -a ui_new_lines
  while true; do
    if [ -s "$UI_EVENTS_FILE" ]; then
      total="$(wc -l <"$UI_EVENTS_FILE" 2>/dev/null || echo 0)"
      total="${total// /}"
      [ -n "$total" ] || total=0
      if [ "$total" -gt "$UI_LINE_CURSOR" ]; then
        ui_new_lines=()
        mapfile -t ui_new_lines < <(tail -n +$((UI_LINE_CURSOR + 1)) "$UI_EVENTS_FILE")
        count=$((total - UI_LINE_CURSOR))
        for ((i = 0; i < count; i += 1)); do
          line="${ui_new_lines[$i]:-}"
          [ -n "$line" ] && ui_handle_event "$line"
        done
        UI_LINE_CURSOR="$total"
      fi
    fi
    UI_FRAME=$((UI_FRAME + 1))
    ui_draw
    if [ -f "$UI_STOP_FILE" ]; then
      break
    fi
    sleep 0.1
  done
}

ui_init() {
  [ "${N8CODE_NO_UI:-0}" = "1" ] && return 0
  [ -t 1 ] || return 0
  [ -r /dev/tty ] || return 0
  [ -w /dev/tty ] || return 0
  UI_ACTIVE=1
  UI_EVENTS_FILE="$(mktemp "${TMPDIR:-/tmp}/n8code-ui-events.XXXXXX")"
  UI_STOP_FILE="$(mktemp "${TMPDIR:-/tmp}/n8code-ui-stop.XXXXXX")"
  rm -f "$UI_STOP_FILE"
  UI_LOG_PATH="${N8CODE_LOG_FILE:-/var/lib/n8code/install.log}"
  mkdir -p "$(dirname "$UI_LOG_PATH")" 2>/dev/null || true
  : >"$UI_LOG_PATH" 2>/dev/null || true
  export N8CODE_UI_EVENTS="$UI_EVENTS_FILE"
  export N8CODE_LOG_FILE="$UI_LOG_PATH"
  UI_START_TIME=$SECONDS
  printf '\033[?1049h\033[?25l\033[2J\033[H' >/dev/tty
  # Hide the installer's raw output; it goes to the log file and the TUI shows
  # curated progress events instead.
  exec >>"$UI_LOG_PATH" 2>&1
  ui_render_loop </dev/null >/dev/tty 2>&1 &
  UI_RENDER_PID=$!
}

ui_finish() {
  local rc="${1:-0}"
  [ "$UI_ACTIVE" = "1" ] || return 0
  if [ "$rc" -eq 0 ]; then
    ui_emit_event DONE 100
  elif [ -z "$UI_ERROR_TEXT" ] && ! grep -q '^ERROR|' "$UI_EVENTS_FILE" 2>/dev/null; then
    ui_emit_event ERROR "Installer failed (exit ${rc}); see ${UI_LOG_PATH}"
  fi
  sleep 0.25
  touch "$UI_STOP_FILE" 2>/dev/null || true
  if [ -n "$UI_RENDER_PID" ]; then
    wait "$UI_RENDER_PID" 2>/dev/null || true
  fi
  printf '\033[?25h\033[?1049l' >/dev/tty 2>/dev/null || true
  rm -f "$UI_EVENTS_FILE" "$UI_STOP_FILE" 2>/dev/null || true
  UI_ACTIVE=0
  if [ -e /dev/tty ] && [ -w /dev/tty ]; then
    exec >/dev/tty 2>&1
  fi
  if [ "$rc" -ne 0 ] && [ -f "$UI_LOG_PATH" ]; then
    printf '\n\033[1;31m[n8code]\033[0m Installer failed (exit %s). Last lines of %s:\n' "$rc" "$UI_LOG_PATH" >&2
    tail -n 20 "$UI_LOG_PATH" >&2 || true
  fi
}
