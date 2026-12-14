# ---------------------------------------------------------------------------
# Golden image
# ---------------------------------------------------------------------------
CURRENT_FP=""
IMAGE_PRESENT=0
ADOPTED_LEGACY_FP=""
if incus image alias list --format csv | cut -d, -f1 | grep -qx "$IMAGE_NAME"; then
  CURRENT_FP="$(incus image alias list --format csv | awk -F, -v n="$IMAGE_NAME" '$1==n{print $2; exit}')"
  IMAGE_PRESENT=1
  log "Image alias ${IMAGE_NAME} already exists (${CURRENT_FP:0:12})"
elif incus image alias list --format csv | cut -d, -f1 | grep -Eq -- '-workspace$'; then
  # Rename compatibility: adopt a pre-rename alias instead of rebuilding.
  OLD_FINGERPRINT="$(incus image alias list --format csv | awk -F, '$1 ~ /-workspace$/ {print $2; exit}')"
  [ -n "$OLD_FINGERPRINT" ] || die "A legacy workspace image alias exists but has no fingerprint"
  log "Creating ${IMAGE_NAME} alias for existing image ${OLD_FINGERPRINT}"
  incus image alias create "$IMAGE_NAME" "$OLD_FINGERPRINT"
  CURRENT_FP="$OLD_FINGERPRINT"
  ADOPTED_LEGACY_FP="$OLD_FINGERPRINT"
  IMAGE_PRESENT=1
fi

# ---------------------------------------------------------------------------
# Golden image: built on this host from official upstream sources
# ---------------------------------------------------------------------------
# There is no downloadable image. The build script installs every package from
# its own upstream repository and the workspace files from this repository, so
# the customer can read exactly what runs. `n8code update` rebuilds it explicitly
# before calling this script with --update.
if [ "$NO_IMAGE" = "1" ]; then
  log "Skipping the workspace image (--no-image)"
elif [ "$IMAGE_PRESENT" = "1" ]; then
  log "Image ${IMAGE_NAME} is already built; skipping the build"
else
  [ -x "$ENGINE_DIR/scripts/build-image.sh" ] \
    || die "Image build script missing at ${ENGINE_DIR}/scripts/build-image.sh"
  log "Building the workspace image from official sources (this takes a few minutes)"
  # An empty export path now means "do not export": the image is used locally
  # from the Incus alias and a 4 GB tarball is never written on the host.
  N8CODE_IMAGE_ALIAS="$IMAGE_NAME" N8CODE_EXPORT_PATH="" \
    bash "$ENGINE_DIR/scripts/build-image.sh" >&2
  incus image alias list --format csv | cut -d, -f1 | grep -qx "$IMAGE_NAME" \
    || die "The image build did not publish ${IMAGE_NAME}"
  CURRENT_FP="$(incus image alias list --format csv | awk -F, -v n="$IMAGE_NAME" '$1==n{print $2; exit}')"
  IMAGE_PRESENT=1
fi

if [ "$IMAGE_PRESENT" = "1" ]; then
  incus image list "$IMAGE_NAME" --format csv -c l,f,s
fi

# The source image carries an expiry date. A golden image must not disappear
# a few weeks after import.
if [ "$IMAGE_PRESENT" = "1" ] && incus image show "$IMAGE_NAME" | grep -q '^expires_at: [0-9]'; then
  log "Extending image expiry"
  incus image show "$IMAGE_NAME" \
    | sed 's/^expires_at:.*/expires_at: 2099-01-01T00:00:00Z/' \
    | incus image edit "$IMAGE_NAME" \
    || warn "Could not extend expires_at; run: incus image edit ${IMAGE_NAME}"
fi

# Remove the pre-rename alias after the new one exists. Deleting an alias does
# not delete the image or any container created from it.
if [ "$IMAGE_NAME" != "$LEGACY_IMAGE_NAME" ] \
  && incus image alias list --format csv | cut -d, -f1 | grep -qx "$LEGACY_IMAGE_NAME"; then
  log "Removing legacy image alias ${LEGACY_IMAGE_NAME}"
  incus image alias delete "$LEGACY_IMAGE_NAME" \
    || warn "Could not delete legacy alias ${LEGACY_IMAGE_NAME}"
fi

# Remove only the image this run adopted from the pre-rename alias once it has
# no aliases left. Never delete every untagged image on the host: other
# products and future n8code images may legitimately live there.
if [ -n "$ADOPTED_LEGACY_FP" ] && [ "$ADOPTED_LEGACY_FP" != "$CURRENT_FP" ]; then
  if ! incus image alias list --format csv 2>/dev/null \
    | awk -F, -v fp="$ADOPTED_LEGACY_FP" '$2 == fp { found = 1 } END { exit found ? 0 : 1 }'; then
    incus image delete "$ADOPTED_LEGACY_FP" >/dev/null 2>&1 \
      || warn "Could not delete the replaced legacy image ${ADOPTED_LEGACY_FP:0:12}"
  fi
fi
