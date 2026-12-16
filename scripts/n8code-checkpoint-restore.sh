#!/usr/bin/env bash
# Root-owned helper: restore a Docker CRIU checkpoint.
#
# Docker 27 can commit the checkpoint image to containerd twice and fail with
# "commit failed: content sha256:... already exists" (the commit is racy; it
# happens on some restores and not others). A plain retry cannot recover
# because the orphaned blob blocks every later commit, but removing that blob
# and retrying restores the container correctly. The control plane's host user
# gets a narrow sudoers rule for exactly this helper.
#
# Usage: n8code-checkpoint-restore <container> <checkpoint>
set -uo pipefail

NAME="${1:-}"
CP="${2:-}"
if [ -z "$NAME" ] || [ -z "$CP" ]; then
  echo "usage: n8code-checkpoint-restore <container> <checkpoint>" >&2
  exit 64
fi
case "$NAME" in
  *[!A-Za-z0-9_.-]*) echo "n8code-checkpoint-restore: invalid container name" >&2; exit 64 ;;
esac
case "$CP" in
  *[!A-Za-z0-9_.-]*) echo "n8code-checkpoint-restore: invalid checkpoint name" >&2; exit 64 ;;
esac

err=""
status=1
for _attempt in 1 2 3; do
  err="$(docker start --checkpoint="$CP" "$NAME" 2>&1)"
  status=$?
  [ "$status" -eq 0 ] && exit 0
  digest="$(printf '%s' "$err" | grep -oE 'sha256:[0-9a-f]{64}' | head -1)"
  if [ -z "$digest" ] || ! printf '%s' "$err" | grep -q "already exists"; then
    printf '%s\n' "$err" >&2
    exit "$status"
  fi
  # Remove the orphaned content so the next commit can succeed.
  ctr -n moby content rm "$digest" >/dev/null 2>&1 || true
done
printf '%s\n' "$err" >&2
exit "$status"
