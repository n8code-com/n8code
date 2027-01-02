#!/usr/bin/env bash
# Assemble the single-file engine artifacts from their source modules.
#
# The published files (n8code, install-host.sh) must stay single opaque files
# for get.n8code.com and `n8code update`, and the workspace helpers are pushed
# into containers one file at a time. Their source lives in src/ as smaller
# modules; this script concatenates them deterministically.
#
#   bash scripts/build-standalone.sh          # rebuild the tracked artifacts
#   bash scripts/build-standalone.sh --check  # fail if any artifact is stale
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK=0
if [ "${1:-}" = "--check" ]; then
  CHECK=1
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# Copy one source module into an artifact. A line of the form
#
#   #@embed workspace/config/x.sh /target/path
#
# is expanded into a quoted heredoc that writes the repository file to that
# path inside the container. That keeps one source of truth for the desktop
# helpers and systemd units while the published profile stays a single file.
append_module() {
  local file="$1" tmp="$2" line source target delimiter
  local counter=0
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^[[:space:]]*#@embed[[:space:]]+([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]*$ ]]; then
      source="${BASH_REMATCH[1]}"
      target="${BASH_REMATCH[2]}"
      [ -f "${ROOT}/${source}" ] || { echo "missing embedded file: ${source}" >&2; exit 1; }
      counter=$((counter + 1))
      delimiter="N8CODE_EMBED_${counter}"
      printf "cat > %s <<'%s'\n" "$target" "$delimiter" >>"$tmp"
      cat "${ROOT}/${source}" >>"$tmp"
      if [ -s "$tmp" ] && [ "$(tail -c 1 "$tmp" | wc -l)" -eq 0 ]; then
        printf '\n' >>"$tmp"
      fi
      printf '%s\n' "$delimiter" >>"$tmp"
    else
      printf '%s\n' "$line" >>"$tmp"
    fi
  done <"${ROOT}/${file}"
}

build() {
  local out="$1"
  shift
  local tmp
  tmp="${TMP_DIR}/$(basename "$out")"
  : >"$tmp"
  local file
  for file in "$@"; do
    [ -f "${ROOT}/${file}" ] || { echo "missing source module: ${file}" >&2; exit 1; }
    append_module "$file" "$tmp"
    # Guarantee a newline between modules.
    if [ -s "$tmp" ] && [ "$(tail -c 1 "$tmp" | wc -l)" -eq 0 ]; then
      printf '\n' >>"$tmp"
    fi
  done
  if [ "$CHECK" = "1" ]; then
    if ! cmp -s "$tmp" "${ROOT}/${out}"; then
      echo "stale artifact: ${out} (run bash scripts/build-standalone.sh)" >&2
      exit 1
    fi
  else
    install -m 0755 "$tmp" "${ROOT}/${out}"
  fi
}

build install-host.sh \
  src/install-host/preamble.sh \
  src/install-host/distro.sh \
  src/install-host/packages.sh \
  src/install-host/host-user.sh

build n8code \
  src/n8code/preamble.sh \
  src/n8code/tui.sh \
  src/n8code/update.sh \
  src/n8code/uninstall.sh \
  src/n8code/enable-updates.sh \
  src/n8code/reboot.sh \
  src/n8code/install.sh

build scripts/workspace-inplace.sh \
  src/workspace-profile/preamble.sh \
  src/shared/workspace-helpers.sh \
  src/workspace-profile/metadata.sh \
  src/workspace-profile/runtimes.sh \
  src/workspace-profile/session.sh \
  src/workspace-profile/terminal.sh \
  src/workspace-profile/xfdesktop.sh \
  src/workspace-profile/units.sh \
  src/workspace-profile/wallpaper.sh \
  src/workspace-profile/cleanup-legacy.sh \
  src/workspace-profile/journald.sh \
  src/workspace-profile/desktop-extras.sh \
  src/workspace-profile/browser.sh \
  src/workspace-profile/services.sh \
  src/workspace-profile/restart.sh \
  src/workspace-profile/devtools.sh \
  src/workspace-profile/footer.sh

build scripts/workspace-bundles.sh \
  src/workspace-bundles/preamble.sh \
  src/shared/workspace-helpers.sh \
  src/workspace-bundles/core.sh \
  src/workspace-bundles/server-toolchains.sh \
  src/workspace-bundles/php.sh \
  src/workspace-bundles/desktop.sh \
  src/workspace-bundles/browsers.sh \
  src/workspace-bundles/runner.sh

build workspace/agent/n8code-history.mjs \
  src/n8code-history/header.mjs \
  src/n8code-history/util.mjs \
  src/n8code-history/config.mjs \
  src/n8code-history/store.mjs \
  src/n8code-history/diff.mjs \
  src/n8code-history/commands-write.mjs \
  src/n8code-history/commands-read.mjs \
  src/n8code-history/watch.mjs \
  src/n8code-history/main.mjs

build workspace/agent/n8code-events.mjs \
  src/n8code-events/header.mjs \
  src/n8code-events/util.mjs \
  src/n8code-events/watcher.mjs \
  src/n8code-events/metrics-host.mjs \
  src/n8code-events/metrics-sampler.mjs \
  src/n8code-events/server.mjs \
  src/n8code-events/main.mjs

build workspace/agent/n8code-terminal-history.mjs \
  src/n8code-terminal-history/main.mjs

build workspace/agent/n8code-terminal-attach.mjs \
  src/n8code-terminal-attach/main.mjs

if [ "$CHECK" = "1" ]; then
  echo "engine artifacts are up to date"
else
  echo "rebuilt engine artifacts"
fi
