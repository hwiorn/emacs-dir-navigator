# dir-navigator shell integration for bash
# Author: Tim Lee <hwiorn@gmail.com>
# URL: https://github.com/hwiorn/emacs-dir-navigator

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
      [ -n "$target" ] && cd -- "$target" && dir-navigator visit "$PWD"
      ;;
    *)
      local target
      target="$(dir-navigator resolve "$@" 2>/dev/null || dir-navigator pick "$*")" || return 1
      [ -n "$target" ] && cd -- "$target" && dir-navigator visit "$PWD"
      ;;
  esac
}

function dn {
  case "${1:-}" in
    --emacs|-e)
      shift
      local target
      target="$(dir-navigator tui "${1:-$PWD}")" || return 1
      [ -n "$target" ] && cd -- "$target" && dir-navigator visit "$PWD"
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

# Explicit Alt+@ Readline binding (only in interactive bash)
case "$-" in
  *i*)
    _dir_navigator_bash_widget() {
      local picked
      picked="$(dir-navigator pick)" || return 0
      if [ -n "$picked" ]; then
        local q
        printf -v q '%q' "$picked"
        READLINE_LINE="${READLINE_LINE:0:$READLINE_POINT}${q}${READLINE_LINE:$READLINE_POINT}"
        READLINE_POINT=$((READLINE_POINT + ${#q}))
      fi
    }
    bind -x '"\e@": _dir_navigator_bash_widget' 2>/dev/null || true

    _dir_navigator_bash_complete() {
      local cur="${COMP_WORDS[COMP_CWORD]}"
      local IFS=$'\n'
      local names
      names="$(dir-navigator names 2>/dev/null)"
      COMPREPLY=( $(compgen -W "$names" -- "$cur") )
    }
    complete -F _dir_navigator_bash_complete @ dn ecd 2>/dev/null || true
    ;;
esac
