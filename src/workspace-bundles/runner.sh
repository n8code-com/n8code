failed=""

if [ "${1:-}" = "--server-toolchains" ]; then
  sync_server_toolchains
  exit 0
fi

# Declarative removal first: selections recorded in the state file but not
# in the wanted list are uninstalled, then unmarked. Callers always pass
# the full normalized selection, so required bundles (git, docker) never
# appear here; the git/docker guard is defence in depth for direct runs.
# A snapshot is read because unmarking rewrites the state file in place.
installed_tmp="$(mktemp "${STATE_FILE}.XXXXXX")"
cp "$STATE_FILE" "$installed_tmp"
while IFS= read -r installed_selection; do
  [ -n "$installed_selection" ] || continue
  wanted=0
  for selection in "$@"; do
    [ "$selection" = "$installed_selection" ] && wanted=1
  done
  [ "$wanted" = 1 ] && continue
  base="${installed_selection%%@*}"
  version="${installed_selection#*@}"
  [ "$version" = "$installed_selection" ] && version=""
  case "$base" in
    git|docker) log "keeping required bundle: $installed_selection"; continue ;;
    build) uninstall_build "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    node) uninstall_node "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    python) uninstall_python "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    php) uninstall_php "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    java) uninstall_java "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    go) uninstall_go "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    rust) uninstall_rust "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    dotnet) uninstall_dotnet "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    postgres|mysql|mongo|redis|minio) uninstall_service "$installed_selection" "$base" "$version" || failed="$failed $installed_selection" ;;
    desktop) uninstall_desktop "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    firefox) uninstall_firefox "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    chrome) uninstall_chrome "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    edge) uninstall_edge "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    opera) uninstall_opera "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    android) uninstall_android "$installed_selection" "$version" || failed="$failed $installed_selection" ;;
    browser-scrcpy) uninstall_browser_scrcpy "$installed_selection" || failed="$failed $installed_selection" ;;
    *) log "no uninstaller for $base; leaving $installed_selection installed"; continue ;;
  esac
  case "$failed" in
    *" $installed_selection"*) ;;
    *) unmark_installed "$installed_selection" ;;
  esac
done <"$installed_tmp"
rm -f "$installed_tmp"

for selection in "$@"; do
  [ -n "$selection" ] || continue
  case "$selection" in " ") continue ;; esac
  base="${selection%%@*}"
  version="${selection#*@}"
  [ "$version" = "$selection" ] && version=""
  case "$base" in
    git) bundle_git || failed="$failed $selection" ;;
    build) bundle_build || failed="$failed $selection" ;;
    node) bundle_node "$selection" "${version:-26}" || failed="$failed $selection" ;;
    python) bundle_python "$selection" "${version:-3.15}" || failed="$failed $selection" ;;
    php) bundle_php "$selection" "${version:-8.6}" || failed="$failed $selection" ;;
    java) bundle_java "$selection" "${version:-27}" || failed="$failed $selection" ;;
    go) bundle_go "$selection" "${version:-1.27}" || failed="$failed $selection" ;;
    rust) bundle_rust "$selection" "${version:-1.100}" || failed="$failed $selection" ;;
    dotnet) bundle_dotnet "$selection" "${version:-11}" || failed="$failed $selection" ;;
    docker) bundle_docker || failed="$failed $selection" ;;
    postgres|mysql|mongo|redis|minio) bundle_service "$selection" "$base" "$version" || failed="$failed $selection" ;;
    desktop) bundle_desktop || failed="$failed $selection" ;;
    firefox) bundle_firefox || failed="$failed $selection" ;;
    chrome) bundle_chrome || failed="$failed $selection" ;;
    edge) bundle_edge || failed="$failed $selection" ;;
    opera) bundle_opera || failed="$failed $selection" ;;
    android) bundle_android "$selection" "${version:-15}" || failed="$failed $selection" ;;
    browser-scrcpy) bundle_browser_scrcpy "$selection" || failed="$failed $selection" ;;
    *) log "unknown bundle: $selection" ;;
  esac
done

if [ -n "$failed" ]; then
  log "failed:$failed"
  exit 1
fi
log "installed: $(tr '\n' ',' <"$STATE_FILE" | sed 's/,$//')"
