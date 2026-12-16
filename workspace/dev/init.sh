#!/bin/bash
# Dev workspace container entrypoint: prepare sshd and stay in the
# foreground so the container has a stable PID 1 tree for CRIU checkpoints.
set -euo pipefail
mkdir -p /run/sshd
ssh-keygen -A >/dev/null 2>&1 || true
exec /usr/sbin/sshd -D -e
