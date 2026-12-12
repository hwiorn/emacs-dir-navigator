# dir-navigator shell integration for fish
# Author: Tim Lee <hwiorn@gmail.com>
# URL: https://github.com/hwiorn/emacs-dir-navigator

function _dir_navigator_enter_target
    set -l target "$argv[1]"
    test -n "$target"; or return 1
    if string match -qr '^ssh:' -- "$target"
        ssh (string sub -s 5 -- "$target")
    else if string match -qr '^/(ssh|sshx|scp|rsync):' -- "$target"
        set -l rest (string replace -r '^/[^:]+:' '' -- "$target")
        set -l host (string replace -r ':.*$' '' -- "$rest")
        set -l rdir (string replace -r '^[^:]*:' '' -- "$rest")
        if test -n "$rdir" -a "$rdir" != "~" -a "$rdir" != "$rest"
            set -l qdir (string replace -a "'" "'\\''" -- "$rdir")
            ssh -t "$host" "cd '$qdir' && exec \${SHELL:-/bin/sh} -l"
        else
            ssh "$host"
        end
    else if string match -qr '^/docker:' -- "$target"
        set -l rest (string replace -r '^/docker:' '' -- "$target")
        set -l container (string replace -r ':.*$' '' -- "$rest")
        set -l rdir (string replace -r '^[^:]*:' '' -- "$rest")
        if test -n "$rdir"
            set -l qdir (string replace -a "'" "'\\''" -- "$rdir")
            docker exec -it "$container" sh -c "cd '$qdir' && exec sh"
        else
            docker exec -it "$container" sh
        end
    else
        cd -- "$target"
        and dir-navigator visit "$PWD"
    end
end

function @ --description "Jump to synced @ bookmark, SSH host, or zoxide directory"
    set -l count (count $argv)
    if test $count -eq 0
        set -l target (dir-navigator pick)
        or return 1
        _dir_navigator_enter_target "$target"
        return $status
    end

    switch $argv[1]
        case '+'
            if test $count -ge 2
                dir-navigator add (string join " " -- $argv[2..-1]) "$PWD"
            else
                dir-navigator add "" "$PWD"
            end
        case '+*'
            set -l first (string sub -s 2 -- "$argv[1]")
            if test $count -ge 2
                dir-navigator add (string join " " -- "$first" $argv[2..-1]) "$PWD"
            else
                dir-navigator add "$first" "$PWD"
            end
        case '-'
            if test $count -ge 2
                dir-navigator rm (string join " " -- $argv[2..-1])
            else
                echo "Usage: @ - <name>" >&2
                return 1
            end
        case '-*'
            set -l first (string sub -s 2 -- "$argv[1]")
            if test $count -ge 2
                dir-navigator rm (string join " " -- "$first" $argv[2..-1])
            else
                dir-navigator rm "$first"
            end
        case '*'
            set -l query (string join " " -- $argv)
            set -l target (dir-navigator resolve $argv 2>/dev/null)
            if test $status -ne 0 -o -z "$target"
                set target (dir-navigator pick "$query")
                or return 1
            end
            _dir_navigator_enter_target "$target"
    end
end

function dn --description "Emacs directory navigator (CLI or --emacs TUI)"
    set -l count (count $argv)
    if test $count -ge 1
        switch $argv[1]
            case '--emacs' '-e'
                set -l start_dir "$PWD"
                if test $count -ge 2
                    set start_dir "$argv[2]"
                end
                set -l target (dir-navigator tui "$start_dir")
                or return 1
                _dir_navigator_enter_target "$target"
                return $status
            case '@'
                @ $argv[2..-1]
                return $status
        end
    end
    @ $argv
end

function ecd --description "Alias for dn (Emacs directory navigator)"
    dn $argv
end

# Explicit Alt+@ widget (only in interactive fish)
if status is-interactive
    function _dir_navigator_fish_widget
        set -l picked (dir-navigator pick)
        if test -n "$picked"
            commandline -i -- (string escape -- "$picked")
        end
        commandline -f repaint
    end
    bind \e@ _dir_navigator_fish_widget

    # Rewrite leading `@name`, `@+`, `@+name`, `@-name` to `@ <rest>` on Enter
    # cleanly without fish's unknown-command diagnostic (never touches mid-line @)
    function _dir_navigator_fish_accept_line
        set -l buf (commandline)
        if string match -qr '^[[:space:]]*@[^[:space:]]' -- "$buf"
            set -l rewritten (string replace -r '^([[:space:]]*)@([^[:space:]].*)$' '$1@ $2' -- "$buf")
            commandline -r -- "$rewritten"
        end
        commandline -f execute
    end
    bind \r _dir_navigator_fish_accept_line
    bind \n _dir_navigator_fish_accept_line

    complete -c @ -f -a '(dir-navigator names 2>/dev/null)'
    complete -c dn -f -a '(dir-navigator names 2>/dev/null)'
    complete -c ecd -f -a '(dir-navigator names 2>/dev/null)'
end

# Support `@name`, `@+name`, `@-name` without space after `@` in fish
function fish_command_not_found
    if string match -qr '^@.+$' -- "$argv[1]"
        set -l rest (string sub -s 2 -- "$argv[1]")
        @ "$rest" $argv[2..-1]
        return $status
    end
    __fish_default_command_not_found_handler $argv
end
