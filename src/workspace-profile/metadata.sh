# ---------------------------------------------------------------------------
# Project metadata: one-time migration from the pre-rename folder
# ---------------------------------------------------------------------------
# Pre-rename control planes wrote project metadata to .cloud9. Move it to
# .n8code before any project bootstrap or environment apply runs. If both
# folders exist, merge without overwriting the newer .n8code files.
if [ -d /home/dev/workspace ]; then
  while IFS= read -r -d '' project_dir; do
    legacy_meta="$project_dir/.cloud9"
    [ -d "$legacy_meta" ] || continue
    mkdir -p "$project_dir/.n8code" || continue
    # Never delete the old folder unless the copy actually succeeded.
    if ! cp -an "$legacy_meta/." "$project_dir/.n8code/" 2>/dev/null; then
      log "warning: could not copy legacy metadata in $(basename "$project_dir"); leaving .cloud9 in place"
      continue
    fi
    rm -rf "$legacy_meta"
    if [ -f "$project_dir/.n8code/project.json" ]; then
      sed -i 's/cloud9-/n8code-/g; s/cloud9-shared/n8code-shared/g' \
        "$project_dir/.n8code/project.json" 2>/dev/null || true
    fi
    if [ -d "$project_dir/.git" ]; then
      mkdir -p "$project_dir/.git/info"
      sed -i '/^\.cloud9\/$/d' "$project_dir/.git/info/exclude" 2>/dev/null || true
      grep -qxF '.n8code/' "$project_dir/.git/info/exclude" 2>/dev/null || \
        echo '.n8code/' >> "$project_dir/.git/info/exclude"
    fi
    chown -R dev:dev "$project_dir/.n8code" 2>/dev/null || true
    log "migrated project metadata in $(basename "$project_dir") to .n8code"
  done < <(find /home/dev/workspace -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
fi
