#!/bin/sh
# Integration tests for bin/dir-navigator and zsh/bash/fish shell wrappers
# Author: Tim Lee <hwiorn@gmail.com>
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
CLI="$REPO_ROOT/bin/dir-navigator"

PASS=0
FAIL=0

assert_eq() {
  desc="$1"
  expected="$2"
  actual="$3"
  if [ "$expected" = "$actual" ]; then
    printf "PASS: %s\n" "$desc"
    PASS=$((PASS + 1))
  else
    printf "FAIL: %s\n  expected: [%s]\n  actual:   [%s]\n" "$desc" "$expected" "$actual" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  desc="$1"
  needle="$2"
  haystack="$3"
  case "$haystack" in
    *"$needle"*)
      printf "PASS: %s\n" "$desc"
      PASS=$((PASS + 1))
      ;;
    *)
      printf "FAIL: %s\n  missing: [%s]\n  in:      [%s]\n" "$desc" "$needle" "$haystack" >&2
      FAIL=$((FAIL + 1))
      ;;
  esac
}

assert_not_contains() {
  desc="$1"
  needle="$2"
  haystack="$3"
  case "$haystack" in
    *"$needle"*)
      printf "FAIL: %s\n  unexpected: [%s]\n  in:         [%s]\n" "$desc" "$needle" "$haystack" >&2
      FAIL=$((FAIL + 1))
      ;;
    *)
      printf "PASS: %s\n" "$desc"
      PASS=$((PASS + 1))
      ;;
  esac
}

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/dir-nav-cli-test.XXXXXX")"
SANDBOX="$(CDPATH= cd -- "$SANDBOX" && pwd)"
trap 'rm -rf "$SANDBOX"' EXIT

DIR_WORK="$SANDBOX/work"
DIR_DOCS="$SANDBOX/my docs"
DIR_OTHER="$SANDBOX/other"
mkdir -p "$DIR_WORK" "$DIR_DOCS" "$DIR_OTHER"

export XDG_DATA_HOME="$SANDBOX/xdg"
export XDG_CONFIG_HOME="$SANDBOX/xdg-config"
export DIR_NAVIGATOR_ZOXIDE_BIN="__disabled__"
export DIR_NAVIGATOR_FZF_BIN="__disabled__"
export DIR_NAVIGATOR_OS_FAVORITES="0"
export DIR_NAVIGATOR_SSH_CONFIG="0"
export PATH="$REPO_ROOT/bin:$PATH"

# 1. CLI add / list / resolve / rm (tombstone)
"$CLI" add work "$DIR_WORK" >/dev/null
"$CLI" add docs "$DIR_DOCS" >/dev/null

LIST_OUT="$("$CLI" list)"
assert_contains "CLI list includes @work" "@work	$DIR_WORK" "$LIST_OUT"
assert_contains "CLI list includes @docs with space" "@docs	$DIR_DOCS" "$LIST_OUT"

RESOLVED_WORK="$("$CLI" resolve work)"
assert_eq "CLI resolve exact bookmark" "$DIR_WORK" "$RESOLVED_WORK"

RESOLVED_AT="$("$CLI" resolve @docs)"
assert_eq "CLI resolve @-prefixed bookmark" "$DIR_DOCS" "$RESOLVED_AT"

"$CLI" rm work >/dev/null
LIST_AFTER_RM="$("$CLI" list)"
assert_not_contains "CLI rm hides deleted bookmark from list" "@work" "$LIST_AFTER_RM"
TSV_RAW="$(cat "$XDG_DATA_HOME/dir-navigator/bookmarks.tsv")"
assert_contains "CLI rm writes deleted tombstone to TSV" "	deleted" "$TSV_RAW"

# 2. Fallback picker (non-fzf) via stdin
PICKED="$(printf '1\n' | "$CLI" pick)"
assert_eq "CLI fallback picker selects entry 1" "$DIR_DOCS" "$PICKED"

# 3. ZSH integration test
if command -v zsh >/dev/null 2>&1; then
  ZSH_PWD="$(zsh -fc "
    export XDG_DATA_HOME='$XDG_DATA_HOME'
    export DIR_NAVIGATOR_ZOXIDE_BIN='__disabled__'
    export DIR_NAVIGATOR_FZF_BIN='__disabled__'
    export PATH='$REPO_ROOT/bin':\$PATH
    source '$REPO_ROOT/shell/init.zsh'
    cd '$DIR_WORK'
    @ + zwork >/dev/null
    cd '$DIR_OTHER'
    @ zwork
    pwd
  ")"
  assert_eq "zsh: @ + and @ <name> changes directory" "$(cd "$DIR_WORK" && pwd -P)" "$(cd "$ZSH_PWD" && pwd -P)"

  ZSH_SAFE="$(zsh -fc "
    alias ecd='echo existing-ecd-alias'
    source '$REPO_ROOT/shell/init.zsh'
    printf '%s' 'claude @README.md user@host'
  ")"
  assert_eq "zsh: init.zsh survives pre-existing ecd alias and ignores mid-command @" "claude @README.md user@host" "$ZSH_SAFE"
fi

# 4. BASH integration test
if command -v bash >/dev/null 2>&1; then
  BASH_PWD="$(bash -c "
    export XDG_DATA_HOME='$XDG_DATA_HOME'
    export DIR_NAVIGATOR_ZOXIDE_BIN='__disabled__'
    export DIR_NAVIGATOR_FZF_BIN='__disabled__'
    export PATH='$REPO_ROOT/bin':\$PATH
    source '$REPO_ROOT/shell/init.bash'
    cd '$DIR_OTHER'
    ecd @zwork
    pwd
  ")"
  assert_eq "bash: ecd @<name> changes directory" "$(cd "$DIR_WORK" && pwd -P)" "$(cd "$BASH_PWD" && pwd -P)"
fi

# 5. FISH integration test
if command -v fish >/dev/null 2>&1; then
  FISH_PWD="$(fish -c "
    set -gx XDG_DATA_HOME '$XDG_DATA_HOME'
    set -gx DIR_NAVIGATOR_ZOXIDE_BIN '__disabled__'
    set -gx DIR_NAVIGATOR_FZF_BIN '__disabled__'
    set -gx PATH '$REPO_ROOT/bin' \$PATH
    source '$REPO_ROOT/shell/init.fish'
    cd '$DIR_OTHER'
    @ zwork
    pwd
  ")"
  assert_eq "fish: @ <name> changes directory" "$(cd "$DIR_WORK" && pwd -P)" "$(cd "$FISH_PWD" && pwd -P)"
fi

# 6. Cross-tool Shell <-> Emacs bookmark.el sync test
if command -v emacs >/dev/null 2>&1; then
  EMACS_BM="$SANDBOX/emacs-bms"
  emacs -Q --batch -L "$REPO_ROOT" \
    --eval "(setq bookmark-default-file \"$EMACS_BM\" bookmark-alist nil bookmark-save-flag nil dir-navigator-bookmarks-file \"$XDG_DATA_HOME/dir-navigator/bookmarks.tsv\" dir-navigator-zoxide-executable nil)" \
    --eval "(require 'dir-navigator)" \
    --eval "(dir-navigator-sync-all)" \
    --eval "(unless (assoc \"@zwork\" bookmark-alist) (error \"Missing @zwork in Emacs\"))" \
    --eval "(dir-navigator-sync-add \"fromemacs\" \"$DIR_OTHER\" (+ (truncate (float-time)) 10))" \
    --eval "(dir-navigator-sync-remove \"zwork\" (+ (truncate (float-time)) 20))"
  assert_eq "Emacs batch synced @zwork, added @fromemacs, tombstoned @zwork" "0" "$?"

  CLI_FROM_EMACS="$("$CLI" resolve fromemacs)"
  assert_eq "CLI resolves bookmark added by Emacs" "$DIR_OTHER" "$CLI_FROM_EMACS"

  CLI_AFTER_EMACS_RM="$("$CLI" list)"
  assert_not_contains "CLI respects tombstone written by Emacs" "@zwork" "$CLI_AFTER_EMACS_RM"
fi

# 7. Real zoxide integration test (isolated _ZO_DATA_DIR)
if command -v zoxide >/dev/null 2>&1; then
  ZO_DIR="$SANDBOX/zoxide-db"
  mkdir -p "$ZO_DIR"
  ZO_TARGET="$SANDBOX/zoxide-project"
  mkdir -p "$ZO_TARGET"
  ZO_OUT="$(
    _ZO_DATA_DIR="$ZO_DIR" DIR_NAVIGATOR_ZOXIDE_BIN="" "$CLI" visit "$ZO_TARGET"
    _ZO_DATA_DIR="$ZO_DIR" DIR_NAVIGATOR_ZOXIDE_BIN="" "$CLI" list
  )"
  assert_contains "Real zoxide: visit & list surfaces directory" "$ZO_TARGET" "$ZO_OUT"
  ZO_RESOLVED="$(
    _ZO_DATA_DIR="$ZO_DIR" DIR_NAVIGATOR_ZOXIDE_BIN="" "$CLI" resolve zoxide-project
  )"
  assert_eq "Real zoxide: resolve finds visited directory" "$ZO_TARGET" "$ZO_RESOLVED"
fi

# 8. OS file manager favorites integration (KDE XBEL + GTK bookmarks)
mkdir -p "$XDG_DATA_HOME" "$XDG_CONFIG_HOME/gtk-3.0"
DIR_KDE="$SANDBOX/kde fav"
DIR_GTK="$SANDBOX/gtk fav"
mkdir -p "$DIR_KDE" "$DIR_GTK"
cat >"$XDG_DATA_HOME/user-places.xbel" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<xbel>
  <bookmark href="file://${SANDBOX}/kde%20fav">
    <title>KDE Fav</title>
  </bookmark>
  <bookmark href="file://${DIR_OTHER}">
    <title>Hidden Entry</title>
    <info><metadata><isHidden>true</isHidden></metadata></info>
  </bookmark>
</xbel>
EOF
printf 'file://%s/gtk%%20fav MyGTK\nsftp://example.com/skip\n' "$SANDBOX" >"$XDG_CONFIG_HOME/gtk-3.0/bookmarks"

OS_OUT="$(DIR_NAVIGATOR_OS_FAVORITES=1 "$CLI" os-favorites)"
assert_contains "CLI os-favorites reads KDE user-places.xbel" "@kde:KDE Fav	$DIR_KDE" "$OS_OUT"
assert_not_contains "CLI os-favorites skips hidden KDE entries" "Hidden Entry" "$OS_OUT"
assert_contains "CLI os-favorites reads GTK bookmarks" "@gtk:MyGTK	$DIR_GTK" "$OS_OUT"
assert_not_contains "CLI os-favorites skips non-file GTK URLs" "sftp://" "$OS_OUT"

LIST_WITH_OS="$(DIR_NAVIGATOR_OS_FAVORITES=1 "$CLI" list)"
assert_contains "CLI list auto-merges OS favorites" "@gtk:MyGTK	$DIR_GTK" "$LIST_WITH_OS"

LIST_WITHOUT_OS="$(DIR_NAVIGATOR_OS_FAVORITES=0 "$CLI" list)"
assert_not_contains "DIR_NAVIGATOR_OS_FAVORITES=0 disables OS favorites" "@gtk:MyGTK" "$LIST_WITHOUT_OS"

# 9. Source filter flags (--bookmarks, --os, --zoxide) & names helper
LIST_BM_ONLY="$(DIR_NAVIGATOR_OS_FAVORITES=1 "$CLI" list --bookmarks)"
assert_contains "CLI list --bookmarks includes active bookmark" "@docs	$DIR_DOCS" "$LIST_BM_ONLY"
assert_not_contains "CLI list --bookmarks excludes OS favorites" "@gtk:MyGTK" "$LIST_BM_ONLY"

LIST_OS_ONLY="$(DIR_NAVIGATOR_OS_FAVORITES=1 "$CLI" list --os)"
assert_contains "CLI list --os includes OS favorites" "@gtk:MyGTK	$DIR_GTK" "$LIST_OS_ONLY"
assert_not_contains "CLI list --os excludes @ bookmarks" "@docs	$DIR_DOCS" "$LIST_OS_ONLY"

NAMES_OUT="$("$CLI" names)"
assert_contains "CLI names outputs bookmark names for completion" "docs" "$NAMES_OUT"

# 10. Prune stale bookmarks pointing to deleted directories
DIR_STALE="$SANDBOX/will-be-deleted"
mkdir -p "$DIR_STALE"
"$CLI" add stale "$DIR_STALE" >/dev/null
rmdir "$DIR_STALE"
PRUNE_OUT="$("$CLI" prune)"
assert_contains "CLI prune reports pruned stale bookmark" "stale" "$PRUNE_OUT"
LIST_AFTER_PRUNE="$("$CLI" list --bookmarks)"
assert_not_contains "CLI prune removes stale bookmark from active list" "@stale" "$LIST_AFTER_PRUNE"

# 11. Sanitize TAB in bookmark name
"$CLI" add "tab	name" "$DIR_WORK" >/dev/null
TAB_CLEAN="$("$CLI" list --bookmarks)"
assert_contains "CLI sanitizes TAB in bookmark name" "@tab name	$DIR_WORK" "$TAB_CLEAN"

# 12. Multi-word zoxide query tokenization
if command -v zoxide >/dev/null 2>&1; then
  ZO_MULTI_DIR="$SANDBOX/alpha-zone/beta-service"
  mkdir -p "$ZO_MULTI_DIR"
  ZO_MULTI_RES="$(
    _ZO_DATA_DIR="$SANDBOX/zoxide-db" DIR_NAVIGATOR_ZOXIDE_BIN="" "$CLI" visit "$ZO_MULTI_DIR"
    _ZO_DATA_DIR="$SANDBOX/zoxide-db" DIR_NAVIGATOR_ZOXIDE_BIN="" "$CLI" resolve alpha-zone beta-service
  )"
  assert_eq "CLI resolve passes multi-word query tokens to zoxide" "$ZO_MULTI_DIR" "$ZO_MULTI_RES"
fi

# 13. Multi-word bookmark name with spaces in zsh/bash/fish (@ + / @ -)
if command -v zsh >/dev/null 2>&1; then
  ZSH_SPACE="$(zsh -fc "
    export XDG_DATA_HOME='$XDG_DATA_HOME'
    export DIR_NAVIGATOR_ZOXIDE_BIN='__disabled__'
    export DIR_NAVIGATOR_FZF_BIN='__disabled__'
    export DIR_NAVIGATOR_OS_FAVORITES='0'
    export PATH='$REPO_ROOT/bin':\$PATH
    source '$REPO_ROOT/shell/init.zsh'
    cd '$DIR_WORK'
    @ + my space proj >/dev/null
    dir-navigator list --bookmarks
    @ - my space proj >/dev/null
  ")"
  assert_contains "zsh: @ + preserves multi-word bookmark name" "@my space proj	$DIR_WORK" "$ZSH_SPACE"
  assert_not_contains "zsh: @ - removes multi-word bookmark name" "@my space proj" "$("$CLI" list --bookmarks)"

  ZSH_COMPACT="$(zsh -fc "
    export XDG_DATA_HOME='$XDG_DATA_HOME'
    export DIR_NAVIGATOR_ZOXIDE_BIN='__disabled__'
    export DIR_NAVIGATOR_FZF_BIN='__disabled__'
    export DIR_NAVIGATOR_OS_FAVORITES='0'
    export PATH='$REPO_ROOT/bin':\$PATH
    source '$REPO_ROOT/shell/init.zsh'
    cd '$DIR_WORK'
    @ +zcompact >/dev/null
    dir-navigator list --bookmarks
    @ -zcompact >/dev/null
  ")"
  assert_contains "zsh: @ +name compact add works" "@zcompact	$DIR_WORK" "$ZSH_COMPACT"
  assert_not_contains "zsh: @ -name compact remove works" "@zcompact" "$("$CLI" list --bookmarks)"
fi

if command -v bash >/dev/null 2>&1; then
  BASH_COMPACT="$(bash -c "
    export XDG_DATA_HOME='$XDG_DATA_HOME'
    export DIR_NAVIGATOR_ZOXIDE_BIN='__disabled__'
    export DIR_NAVIGATOR_FZF_BIN='__disabled__'
    export DIR_NAVIGATOR_OS_FAVORITES='0'
    export PATH='$REPO_ROOT/bin':\$PATH
    source '$REPO_ROOT/shell/init.bash'
    cd '$DIR_WORK'
    @ +bcompact >/dev/null
    dir-navigator list --bookmarks
    @ -bcompact >/dev/null
  ")"
  assert_contains "bash: @ +name compact add works" "@bcompact	$DIR_WORK" "$BASH_COMPACT"
  assert_not_contains "bash: @ -name compact remove works" "@bcompact" "$("$CLI" list --bookmarks)"
fi

if command -v fish >/dev/null 2>&1; then
  FISH_NO_SPACE="$(fish -c "
    set -gx XDG_DATA_HOME '$XDG_DATA_HOME'
    set -gx DIR_NAVIGATOR_ZOXIDE_BIN '__disabled__'
    set -gx DIR_NAVIGATOR_FZF_BIN '__disabled__'
    set -gx DIR_NAVIGATOR_OS_FAVORITES '0'
    set -gx PATH '$REPO_ROOT/bin' \$PATH
    source '$REPO_ROOT/shell/init.fish'
    cd '$DIR_WORK'
    @+fnospace >/dev/null 2>&1
    cd '$DIR_OTHER'
    @fnospace >/dev/null 2>&1
    set -l jumped (pwd)
    @-fnospace >/dev/null 2>&1
    printf '%s\n' \"\$jumped\"
  " 2>/dev/null | tail -n 1)"
  assert_eq "fish: @+name / @name / @-name without space changes directory" "$(cd "$DIR_WORK" && pwd -P)" "$(cd "$FISH_NO_SPACE" && pwd -P)"
  assert_not_contains "fish: @-name without space removes bookmark" "@fnospace" "$("$CLI" list --bookmarks)"
fi

# 14. SSH config & TRAMP remote bookmarks integration
SSH_DIR="$SANDBOX/ssh"
mkdir -p "$SSH_DIR/conf.d"
cat >"$SSH_DIR/conf.d/db.conf" <<'EOF'
Host staging-db
  HostName 10.0.0.22
EOF
cat >"$SSH_DIR/config" <<'EOF'
Include conf.d/*.conf
Host * *.internal !skipme
  ServerAliveInterval 60
Host prod-api
  HostName 10.0.0.10
  User ubuntu
EOF

SSH_OUT="$(DIR_NAVIGATOR_SSH_CONFIG=1 DIR_NAVIGATOR_SSH_CONFIG_FILE="$SSH_DIR/config" "$CLI" ssh-hosts)"
assert_contains "CLI ssh-hosts reads prod-api" "@ssh:prod-api	ssh:prod-api" "$SSH_OUT"
assert_contains "CLI ssh-hosts follows Include conf.d/*.conf" "@ssh:staging-db	ssh:staging-db" "$SSH_OUT"
assert_not_contains "CLI ssh-hosts excludes wildcards" "*.internal" "$SSH_OUT"

LIST_SSH_ONLY="$(DIR_NAVIGATOR_SSH_CONFIG=1 DIR_NAVIGATOR_SSH_CONFIG_FILE="$SSH_DIR/config" "$CLI" list --ssh)"
assert_contains "CLI list --ssh includes ssh hosts" "@ssh:prod-api	ssh:prod-api" "$LIST_SSH_ONLY"
assert_not_contains "CLI list --ssh excludes local bookmarks" "@docs	$DIR_DOCS" "$LIST_SSH_ONLY"

# TRAMP remote bookmark in bookmarks.tsv is preserved by prune
printf 'prod-logs\t/ssh:prod-api:/var/log\t9999999999\tactive\n' >>"$XDG_DATA_HOME/dir-navigator/bookmarks.tsv"
"$CLI" prune >/dev/null
assert_contains "CLI prune preserves TRAMP remote bookmarks" "@prod-logs	/ssh:prod-api:/var/log" "$("$CLI" list --bookmarks)"

# Mock ssh binary to test zsh/bash/fish remote jump execution
MOCKBIN="$SANDBOX/mockbin"
mkdir -p "$MOCKBIN"
cat >"$MOCKBIN/ssh" <<'EOF'
#!/bin/sh
printf 'MOCK_SSH:%s\n' "$*"
EOF
chmod +x "$MOCKBIN/ssh"

if command -v zsh >/dev/null 2>&1; then
  ZSH_SSH_HOST="$(zsh -fc "
    export XDG_DATA_HOME='$XDG_DATA_HOME'
    export DIR_NAVIGATOR_ZOXIDE_BIN='__disabled__'
    export DIR_NAVIGATOR_FZF_BIN='__disabled__'
    export DIR_NAVIGATOR_OS_FAVORITES='0'
    export DIR_NAVIGATOR_SSH_CONFIG='1'
    export DIR_NAVIGATOR_SSH_CONFIG_FILE='$SSH_DIR/config'
    export PATH='$MOCKBIN:$REPO_ROOT/bin':\$PATH
    source '$REPO_ROOT/shell/init.zsh'
    @ ssh:prod-api
  ")"
  assert_eq "zsh: @ ssh:prod-api runs ssh prod-api" "MOCK_SSH:prod-api" "$ZSH_SSH_HOST"

  ZSH_TRAMP="$(zsh -fc "
    export XDG_DATA_HOME='$XDG_DATA_HOME'
    export DIR_NAVIGATOR_ZOXIDE_BIN='__disabled__'
    export DIR_NAVIGATOR_FZF_BIN='__disabled__'
    export DIR_NAVIGATOR_OS_FAVORITES='0'
    export DIR_NAVIGATOR_SSH_CONFIG='1'
    export DIR_NAVIGATOR_SSH_CONFIG_FILE='$SSH_DIR/config'
    export PATH='$MOCKBIN:$REPO_ROOT/bin':\$PATH
    source '$REPO_ROOT/shell/init.zsh'
    @ prod-logs
  ")"
  assert_contains "zsh: @ <tramp-bookmark> runs ssh -t host cd dir" "MOCK_SSH:-t prod-api cd '/var/log'" "$ZSH_TRAMP"
fi

if command -v bash >/dev/null 2>&1; then
  BASH_SSH_HOST="$(bash -c "
    export XDG_DATA_HOME='$XDG_DATA_HOME'
    export DIR_NAVIGATOR_ZOXIDE_BIN='__disabled__'
    export DIR_NAVIGATOR_FZF_BIN='__disabled__'
    export DIR_NAVIGATOR_OS_FAVORITES='0'
    export DIR_NAVIGATOR_SSH_CONFIG='1'
    export DIR_NAVIGATOR_SSH_CONFIG_FILE='$SSH_DIR/config'
    export PATH='$MOCKBIN:$REPO_ROOT/bin':\$PATH
    source '$REPO_ROOT/shell/init.bash'
    @ ssh:prod-api
  ")"
  assert_eq "bash: @ ssh:prod-api runs ssh prod-api" "MOCK_SSH:prod-api" "$BASH_SSH_HOST"
fi

if command -v fish >/dev/null 2>&1; then
  FISH_SSH_HOST="$(fish -c "
    set -gx XDG_DATA_HOME '$XDG_DATA_HOME'
    set -gx DIR_NAVIGATOR_ZOXIDE_BIN '__disabled__'
    set -gx DIR_NAVIGATOR_FZF_BIN '__disabled__'
    set -gx DIR_NAVIGATOR_OS_FAVORITES '0'
    set -gx DIR_NAVIGATOR_SSH_CONFIG '1'
    set -gx DIR_NAVIGATOR_SSH_CONFIG_FILE '$SSH_DIR/config'
    set -gx PATH '$MOCKBIN' '$REPO_ROOT/bin' \$PATH
    source '$REPO_ROOT/shell/init.fish'
    @ ssh:prod-api
  ")"
  assert_eq "fish: @ ssh:prod-api runs ssh prod-api" "MOCK_SSH:prod-api" "$FISH_SSH_HOST"
fi

printf "\nSummary: %d passed, %d failed\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
