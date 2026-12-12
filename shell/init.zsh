# dir-navigator shell integration for zsh
# Author: Tim Lee <hwiorn@gmail.com>
# URL: https://github.com/hwiorn/emacs-dir-navigator

_dir_navigator_enter_target() {
  local target="$1"
  [ -n "$target" ] || return 1
  case "$target" in
    ssh:*)
      ssh "${target#ssh:}"
      ;;
    /ssh:*|/sshx:*|/scp:*|/rsync:*)
      local rest="${target#*:}"
      local host="${rest%%:*}"
      local rdir="${rest#*:}"
      if [ -n "$rdir" ] && [ "$rdir" != "~" ] && [ "$rdir" != "$rest" ]; then
        local qdir="${rdir//\'/\'\\\'\'}"
        ssh -t "$host" "cd '$qdir' && exec \${SHELL:-/bin/sh} -l"
      else
        ssh "$host"
      fi
      ;;
    /docker:*:*)
      local rest="${target#/docker:}"
      local container="${rest%%:*}"
      local rdir="${rest#*:}"
      if [ -n "$rdir" ]; then
        local qdir="${rdir//\'/\'\\\'\'}"
        docker exec -it "$container" sh -c "cd '$qdir' && exec sh"
      else
        docker exec -it "$container" sh
      fi
      ;;
    *)
      cd -- "$target" && dir-navigator visit "$PWD"
      ;;
  esac
}

function @ {
  case "${1:-}" in
    +)
      shift
      dir-navigator add "$*" "$PWD"
      ;;
    +?*)
      local first="${1#+}"
      shift
      if [ $# -gt 0 ]; then
        dir-navigator add "$first $*" "$PWD"
      else
        dir-navigator add "$first" "$PWD"
      fi
      ;;
    -)
      shift
      dir-navigator rm "$*"
      ;;
    -?*)
      local first="${1#-}"
      shift
      if [ $# -gt 0 ]; then
        dir-navigator rm "$first $*"
      else
        dir-navigator rm "$first"
      fi
      ;;
    "")
      local target
      target="$(dir-navigator pick)" || return 1
      _dir_navigator_enter_target "$target"
      ;;
    *)
      local target
      target="$(dir-navigator resolve "$@" 2>/dev/null || dir-navigator pick "$*")" || return 1
      _dir_navigator_enter_target "$target"
      ;;
  esac
}

function dn {
  case "${1:-}" in
    --emacs|-e)
      shift
      local target
      target="$(dir-navigator tui "${1:-$PWD}")" || return 1
      _dir_navigator_enter_target "$target"
      ;;
    @)
      shift
      @ "$@"
      ;;
    *)
      @ "$@"
      ;;
  esac
}

function ecd {
  dn "$@"
}

# Explicit Alt+@ widget: inserts selected directory path at cursor without
# intercepting raw '@' typing (safe for `claude @file`, `ssh user@host`, etc.)
if [[ -o interactive ]]; then
  _dir_navigator_zsh_widget() {
    local picked
    picked="$(dir-navigator pick)" || { zle reset-prompt; return 0; }
    if [[ -n "$picked" ]]; then
      LBUFFER+="${(q)picked}"
    fi
    zle reset-prompt
  }
  zle -N _dir_navigator_zsh_widget
  bindkey '\e@' _dir_navigator_zsh_widget

  # Rewrite leading `@name`, `@+name`, `@-name` into `@ name` on Enter
  # (only at command position; never touches `claude @file` or `ssh user@host`)
  _dir_navigator_zsh_accept_line() {
    if [[ "$BUFFER" =~ '^[[:space:]]*@([^[:space:]].*)$' ]]; then
      BUFFER="@ ${match[1]}"
    fi
    zle .accept-line
  }
  zle -N accept-line _dir_navigator_zsh_accept_line

  if (( $+functions[compdef] )); then
    _dir_navigator_complete() {
      local -a names
      names=(${(f)"$(dir-navigator names 2>/dev/null)"})
      compadd -a names
    }
    compdef _dir_navigator_complete @ dn ecd
  fi
fi
