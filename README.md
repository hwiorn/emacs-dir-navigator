# emacs-dir-navigator

Interactive directory navigator for **Emacs (Dired, Eshell, Evil & default keymaps)** and **shell terminals (`zsh`, `bash`, `fish`)**, with bidirectional `@` bookmark synchronization to Emacs `bookmark.el` and `zoxide` frecency integration.

- **Repository**: <https://github.com/hwiorn/emacs-dir-navigator>
- **Author**: Tim Lee `<hwiorn@gmail.com>`
- **Requirements**: GNU Emacs 29.1+, POSIX shell (`zsh`, `bash`, or `fish`); optional `zoxide` and `fzf`

## Demo

### Shell (`@` picker & `zoxide`) ↔ Emacs (`dir-navigator-mode` & Dired `@`)

![emacs-dir-navigator interactive workflow demo](assets/demo.gif)

### Emacs `dir-navigator-mode` & Dired `@` Jump

![Emacs dir-navigator-mode with Evil NORMAL and Dired @ completing-read popup](assets/emacs-ui.png)

## Features

- **Bidirectional `@` Bookmark Sync (`bookmark.el` ↔ Shared TSV)**
  - Bookmarks created in either Emacs or your shell are stored in `${XDG_DATA_HOME:-~/.local/share}/dir-navigator/bookmarks.tsv` (4-column TSV: `name`, `path`, `updated_at`, `status`).
  - Syncs bidirectionally with Emacs `bookmark.el` (`@<name>` prefix), automatically imports existing directory bookmarks from `bookmark-alist` (excluding regular file bookmarks), and uses LWW timestamps + soft-delete tombstones with atomic file replacement so deletions never resurrect.
- **`zoxide` Frecency Integration (with Fallback)**
  - Queries `zoxide query -l -s` and records directory visits from Dired, Eshell, and shell jumps via `zoxide add`.
  - Gracefully falls back to a local `history.tsv` when `zoxide` is not installed.
- **OS File Manager Favorites Auto-Import (Read-Only)**
  - **macOS Finder**: reads `mysides` or `FavoriteItems.sfl4/.sfl3/.sfl2` (when Full Disk Access is granted), with graceful fallback to standard Finder sidebar folders (`Desktop`, `Documents`, `Downloads`, `iCloud Drive`, etc.).
  - **KDE Dolphin / Plasma**: parses `~/.local/share/user-places.xbel` (visible `file://` directories only).
  - **GNOME / GTK (Nautilus, Thunar, Nemo, Caja)**: parses `~/.config/gtk-3.0/bookmarks`.
  - **Windows Explorer (Native & WSL)**: queries Quick Access via PowerShell `Shell.Application` and converts Windows paths to `/mnt/<drive>/...` under WSL.
  - Appears automatically in `@` jump candidates (`@finder:...`, `@kde:...`, `@gtk:...`, `@explorer:...`) and in the `[OS Favorites]` section of `dir-navigator-mode`. Toggle with `dir-navigator-auto-import-os-favorites` (Emacs) or `DIR_NAVIGATOR_OS_FAVORITES=0` (CLI).
- **Remote SSH Config & Emacs TRAMP Bookmarks**
  - Parses `~/.ssh/config` (including recursive `Include` directives, skipping wildcards `*`/`?`/`!`) and surfaces concrete hosts as `@ssh:<host>` candidates.
  - Syncs Emacs TRAMP remote directory bookmarks (e.g., `/ssh:prod:/var/log/`, `/docker:web:/app/`) without triggering live network probes or being falsely pruned by `prune`.
  - In **Emacs**, selecting `@ssh:<host>` or a remote `@` bookmark opens it directly in TRAMP Dired/Eshell.
  - In **shells (`zsh`/`bash`/`fish`)**, selecting `@ssh:<host>` runs `ssh <host>`, and selecting a synced TRAMP bookmark (`/ssh:host:/dir`) runs `ssh -t <host> "cd '/dir' && exec $SHELL -l"`! Toggle with `dir-navigator-auto-import-ssh-config` (Emacs) or `DIR_NAVIGATOR_SSH_CONFIG=0` (CLI).
- **Non-Colliding `@` Interactive Shell UX (`zsh`, `bash`, `fish`)**
  - `@` (interactive picker via `fzf` or numbered fallback), `@ <query>` (instant jump), `@ + [name]` (bookmark `PWD`), `@ - <name>` (remove bookmark).
  - `ecd --emacs` / `ecd -e` launches the Emacs terminal UI (`emacs -nw`) to browse and `cd` your parent shell.
  - Optional `Alt+@` widget inserts a selected directory path at the cursor without intercepting raw `@` typing—completely safe for `claude @file`, `ssh user@host`, and TUI apps.
- **Emacs Dired, Eshell, & Dedicated Navigator Buffer (Emacs + Evil)**
  - In Dired: `@` opens a `completing-read` jump popup (Vertico/Ivy/Helm/default compatible); `C-u @` bookmarks the current directory.
  - `M-x dir-navigator`: dedicated `dir-navigator-mode` buffer showing current directory, parent, subdirectories (item count + size), and synced `@` bookmarks, supporting both **Evil normal state** (`j/k/h/l/RET/a/d/@/gr/q`) and **default Emacs** (`n/p/^/RET/a/d/@/g/q`).
  - In Eshell: native `@` and `ecd` commands call `eshell/cd` directly.

## Installation

### 1. Clone the repository

```sh
git clone https://github.com/hwiorn/emacs-dir-navigator.git ~/.local/share/emacs-dir-navigator
```

### 2. Emacs setup

```elisp
(add-to-list 'load-path "~/.local/share/emacs-dir-navigator")
(require 'dir-navigator)
(dir-navigator-global-mode 1)
```

With `use-package`:

```elisp
(use-package dir-navigator
  :load-path "~/.local/share/emacs-dir-navigator"
  :config
  (dir-navigator-global-mode 1))
```

### 3. Shell setup

Add `bin/` to `PATH` and source the init script for your shell:

**zsh (`~/.zshrc`)**
```zsh
export PATH="$HOME/.local/share/emacs-dir-navigator/bin:$PATH"
source "$HOME/.local/share/emacs-dir-navigator/shell/init.zsh"
```

**bash (`~/.bashrc`)**
```bash
export PATH="$HOME/.local/share/emacs-dir-navigator/bin:$PATH"
source "$HOME/.local/share/emacs-dir-navigator/shell/init.bash"
```

**fish (`~/.config/fish/config.fish`)**
```fish
fish_add_path "$HOME/.local/share/emacs-dir-navigator/bin"
source "$HOME/.local/share/emacs-dir-navigator/shell/init.fish"
```

## Usage

### Shell (`zsh` / `bash` / `fish`)

| Command | Action |
|---|---|
| `@` | Open interactive picker (`fzf` or numbered fallback) and `cd` |
| `@ <query>` / `@<query>` (`zsh`/`fish`) | Jump to exact/partial `@` bookmark, OS favorite, or `zoxide` match |
| `@ + [name]` / `@ +<name>` / `@+<name>` (`zsh`/`fish`) | Bookmark current directory (defaults to directory basename) |
| `@ - <name>` / `@ -<name>` / `@-<name>` (`zsh`/`fish`) | Remove bookmark (syncs tombstone to Emacs) |
| `dn` / `ecd` / `ecd @` | Same as `@` (`dn` avoids conflicts if you already alias `ecd`) |
| `dn --emacs` / `ecd --emacs` | Open Emacs TUI (`emacsclient -t` / `emacs -nw`) to browse and `cd` |
| `dir-navigator os-favorites` | Inspect auto-detected Finder/KDE/GTK/Explorer favorites |
| `dir-navigator ssh-hosts` | Inspect concrete `Host` aliases parsed from `~/.ssh/config` |
| `dir-navigator list [--bookmarks\|--os\|--ssh\|--zoxide]` | Filter candidates by source |
| `dir-navigator prune` | Remove stale `@` bookmarks pointing to deleted directories |
| `@ <Tab>` / `dn <Tab>` | Tab-complete active `@` bookmark names (`zsh`/`bash`/`fish`) |
| `Alt+@` | Insert selected directory path at cursor |

### Emacs

| Context | Key / Command | Action |
|---|---|---|
| Dired | `@` | Jump via `completing-read` (`@` bookmarks + `zoxide`) |
| Dired | `C-u @` | Add current Dired directory as `@` bookmark |
| Global | `M-x dir-navigator` | Open `dir-navigator-mode` buffer |
| `dir-navigator-mode` (Emacs) | `n` / `p` / `^` / `RET` / `c` / `o` / `a` / `d` / `@` / `g` / `q` | Navigate, enter, confirm TUI `cd`, open Dired, add/delete `@`, jump, refresh, quit |
| `dir-navigator-mode` (Evil) | `j` / `k` / `h` / `l` / `RET` / `c` / `o` / `a` / `d` / `@` / `gr` / `q` | Same in Evil `normal` state |
| Eshell | `@`, `@ <query>`, `@ + [name]`, `@ - <name>`, `dn`, `ecd` | Native Eshell jump & bookmark commands |
| Global | `M-x dir-navigator-prune-bookmarks` | Remove stale `@` bookmarks whose directories no longer exist |

## Architecture

- [dir-navigator.el](dir-navigator.el) — Entry point, Dired/Eshell commands, global minor mode
- [dir-navigator-sync.el](dir-navigator-sync.el) — 4-column TSV ↔ `bookmark.el` LWW + tombstone sync
- [dir-navigator-zoxide.el](dir-navigator-zoxide.el) — `zoxide` integration & fallback history
- [dir-navigator-os.el](dir-navigator-os.el) — Read-only OS file manager favorites (Finder, KDE, GTK, Windows Explorer)
- [dir-navigator-remote.el](dir-navigator-remote.el) — SSH config (`Include` recursive) & TRAMP remote access
- [dir-navigator-ui.el](dir-navigator-ui.el) — `dir-navigator-mode` buffer UI (Emacs & Evil keymaps)
- [bin/dir-navigator](bin/dir-navigator) — POSIX CLI (`list`, `pick`, `resolve`, `add`, `rm`, `visit`, `tui`)
- [shell/init.zsh](shell/init.zsh), [shell/init.bash](shell/init.bash), [shell/init.fish](shell/init.fish) — Shell wrappers & `Alt+@` widgets
- [docs/requirements/dir-navigator.allium](docs/requirements/dir-navigator.allium) — Behavioral contract

## Testing

```sh
make compile   # Byte-compile all Elisp modules with warnings as errors
make test      # Run Emacs ERT suite + CLI/zsh/bash/fish/zoxide integration tests
```

## License

MIT License — Copyright (c) 2026 Tim Lee `<hwiorn@gmail.com>`. See [LICENSE](LICENSE).
