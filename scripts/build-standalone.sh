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

build() {
  local out="$1"
  shift
  local tmp="${TMP_DIR}/$(basename "$out")"
  : >"$tmp"
  local file
  for file in "$@"; do
    [ -f "${ROOT}/${file}" ] || { echo "missing source module: ${file}" >&2; exit 1; }
    cat "${ROOT}/${file}" >>"$tmp"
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
  src/install-host/00-preamble.sh \
  src/install-host/10-distro.sh \
  src/install-host/20-packages.sh \
  src/install-host/30-pool.sh \
  src/install-host/40-profile.sh \
  src/install-host/50-image.sh \
  src/install-host/60-site.sh \
  src/install-host/70-host-user.sh

build n8code \
  src/n8code/00-preamble.sh \
  src/n8code/10-update.sh \
  src/n8code/20-uninstall.sh \
  src/n8code/30-enable-updates.sh \
  src/n8code/40-install.sh

build scripts/workspace-inplace.sh \
  src/workspace-profile/00-preamble.sh \
  src/shared/workspace-helpers.sh \
  src/workspace-profile/10-metadata.sh \
  src/workspace-profile/20-runtimes.sh \
  src/workspace-profile/30-session.sh \
  src/workspace-profile/35-terminal.sh \
  src/workspace-profile/40-xfdesktop.sh \
  src/workspace-profile/45-units.sh \
  src/workspace-profile/50-wallpaper.sh \
  src/workspace-profile/55-cleanup-legacy.sh \
  src/workspace-profile/60-journald.sh \
  src/workspace-profile/65-desktop-extras.sh \
  src/workspace-profile/70-browser.sh \
  src/workspace-profile/75-services.sh \
  src/workspace-profile/80-restart.sh \
  src/workspace-profile/85-devtools.sh \
  src/workspace-profile/90-footer.sh

build scripts/workspace-bundles.sh \
  src/workspace-bundles/00-preamble.sh \
  src/shared/workspace-helpers.sh \
  src/workspace-bundles/10-core.sh \
  src/workspace-bundles/20-php.sh \
  src/workspace-bundles/30-desktop.sh \
  src/workspace-bundles/40-browsers.sh \
  src/workspace-bundles/50-runner.sh

build workspace/agent/n8code-history.mjs \
  src/n8code-history/00-header.mjs \
  src/n8code-history/10-util.mjs \
  src/n8code-history/20-config.mjs \
  src/n8code-history/30-store.mjs \
  src/n8code-history/40-diff.mjs \
  src/n8code-history/50-commands.mjs \
  src/n8code-history/60-watch.mjs \
  src/n8code-history/70-main.mjs

if [ "$CHECK" = "1" ]; then
  echo "engine artifacts are up to date"
else
  echo "rebuilt engine artifacts"
fi
