# ---------------------------------------------------------------------------
# Legacy Incus workspace image: removed
# ---------------------------------------------------------------------------
# Docker workspace hosts run user workspaces from n8code core + the dev
# workspace base image built on demand by the Docker provider. There is no
# host-side Incus workspace image to build, import or retain anymore.
#
# `IMAGE_*` values stay empty for backwards-compatible host.env/probe fields;
# Incus itself is still used only for the site/edge/control-plane containers.
CURRENT_FP=""
IMAGE_PRESENT=0
ADOPTED_LEGACY_FP=""
log "Legacy Incus workspace image is not built (Docker workspaces use n8code core)"
