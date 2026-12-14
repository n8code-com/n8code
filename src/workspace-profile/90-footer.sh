# ---------------------------------------------------------------------------
# Record the profile version and install this script for future bootstraps
# ---------------------------------------------------------------------------
install -d -m 0755 /etc/n8code
printf '%s\n' "$VERSION" > /etc/n8code/workspace-profile
case "${0:-}" in
  */n8code-workspace-profile|*/workspace-inplace.sh)
    install -m 0755 "$0" /usr/local/bin/n8code-workspace-profile 2>/dev/null || true
    ;;
esac

log "profile ${VERSION} applied"
exit 0
