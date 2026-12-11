# dir-navigator shell integration for zsh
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
