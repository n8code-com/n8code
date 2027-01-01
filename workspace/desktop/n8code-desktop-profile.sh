# shellcheck shell=bash
# N8 Code per-workspace desktop environment (sourced by login shells and
# interactive bash). Each workspace folder gets its own desktop X display and
# Xauthority cookie written under /etc/n8code/desktops/projects/<projectId>/.
_n8code_desktop_apply() {
  local dir="${PWD:-}"
  local meta=""
  local project_id=""
  local slug=""
  local user=""
  local env_file=""
  while [ -n "$dir" ] && [ "$dir" != "/" ]; do
    if [ -f "$dir/.n8code/project.json" ]; then
      meta="$dir/.n8code/project.json"
      break
    fi
    dir="${dir%/*}"
  done
  if [ -n "$meta" ]; then
    project_id="$(sed -n 's/^[[:space:]]*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$meta" 2>/dev/null | head -n 1)"
    slug="$(sed -n 's/^[[:space:]]*"slug"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$meta" 2>/dev/null | head -n 1)"
  fi
  if [ -z "$project_id" ]; then
    unset DISPLAY XAUTHORITY
    export N8CODE_PROJECT_ID=""
    export N8CODE_PROJECT_SLUG=""
    export N8CODE_DESKTOP_PROJECT=""
    return 0
  fi
  if [ "${N8CODE_DESKTOP_PROJECT:-}" = "$project_id" ] && [ -n "${DISPLAY:-}" ]; then
    export N8CODE_PROJECT_ID="$project_id"
    export N8CODE_PROJECT_SLUG="$slug"
    return 0
  fi
  user="$(id -un 2>/dev/null || whoami 2>/dev/null || true)"
  env_file="/etc/n8code/desktops/projects/${project_id}/${user}.env"
  if [ -r "$env_file" ]; then
    # shellcheck disable=SC1090
    . "$env_file"
    export DISPLAY
    [ -n "${XAUTHORITY:-}" ] && export XAUTHORITY
  else
    unset DISPLAY XAUTHORITY
  fi
  export N8CODE_PROJECT_ID="$project_id"
  export N8CODE_PROJECT_SLUG="$slug"
  export N8CODE_DESKTOP_PROJECT="$project_id"
}

_n8code_desktop_prompt() {
  _n8code_desktop_apply
}

_n8code_desktop_apply

if [ -n "${BASH_VERSION:-}" ]; then
  cd() {
    builtin cd "$@" || return
    _n8code_desktop_apply
  }
fi

case "$-" in
  *i*)
    case ";${PROMPT_COMMAND:-};" in
      *";_n8code_desktop_prompt;"*) ;;
      *)
        if [ -n "${PROMPT_COMMAND:-}" ]; then
          PROMPT_COMMAND="_n8code_desktop_prompt;${PROMPT_COMMAND}"
        else
          PROMPT_COMMAND="_n8code_desktop_prompt"
        fi
        ;;
    esac
    ;;
esac
