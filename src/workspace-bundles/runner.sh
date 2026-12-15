failed=""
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
    android) bundle_android || failed="$failed $selection" ;;
    *) log "unknown bundle: $selection" ;;
  esac
done

if [ -n "$failed" ]; then
  log "failed:$failed"
  exit 1
fi
log "installed: $(tr '\n' ',' <"$STATE_FILE" | sed 's/,$//')"
