;;; dir-navigator-ui.el --- Interactive buffer UI with Evil and Emacs keymaps -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Tim Lee
;; Author: Tim Lee <hwiorn@gmail.com>
;; URL: https://github.com/hwiorn/emacs-dir-navigator
;; Package-Requires: ((emacs "29.1"))
;; Keywords: files, convenience, tools

;;; Commentary:
;; Dedicated `dir-navigator-mode' buffer displaying the current directory,
;; parent, subdirectories (with file count and size), and synced `@' bookmarks.
;; Supports both default Emacs navigation and Evil normal-state bindings.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'dir-navigator-sync)
(require 'dir-navigator-zoxide)
(require 'dir-navigator-os)
(require 'dir-navigator-remote)

(declare-function dir-navigator-jump "dir-navigator" (&optional query))
(declare-function dir-navigator--prompt-candidate "dir-navigator" (&optional initial-input))
(declare-function dir-navigator--default-bookmark-name "dir-navigator" (path))
(declare-function evil-set-initial-state "evil" (mode state))

(defcustom dir-navigator-ui-max-stat-dirs 50
  "Maximum subdirectories to compute file counts/sizes for before skipping stats."
  :type 'integer
  :group 'dir-navigator)
(declare-function evil-define-key* "evil" (state keymap key def &rest bindings))

(defvar-local dir-navigator-ui--current-dir nil
  "Current directory displayed in the `dir-navigator-mode' buffer.")

(defvar-local dir-navigator-ui--tui-output-file nil
  "When non-nil, selecting a directory writes the path here and exits Emacs.")

(defvar dir-navigator-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "n") #'dir-navigator-ui-next)
    (define-key map (kbd "p") #'dir-navigator-ui-prev)
    (define-key map (kbd "^") #'dir-navigator-ui-up)
    (define-key map (kbd "RET") #'dir-navigator-ui-select)
    (define-key map (kbd "c") #'dir-navigator-ui-confirm)
    (define-key map (kbd "o") #'dir-navigator-ui-open-dired)
    (define-key map (kbd "a") #'dir-navigator-ui-add-bookmark)
    (define-key map (kbd "d") #'dir-navigator-ui-delete-bookmark)
    (define-key map (kbd "@") #'dir-navigator-ui-jump)
    (define-key map (kbd "g") #'dir-navigator-ui-refresh)
    (define-key map (kbd "q") #'dir-navigator-ui-quit)
    map)
  "Keymap for `dir-navigator-mode' (default Emacs bindings).")

(defun dir-navigator-ui-setup-evil ()
  "Register Evil normal-state keybindings for `dir-navigator-mode'."
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'dir-navigator-mode 'normal))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'normal dir-navigator-mode-map
      "j" #'dir-navigator-ui-next
      "k" #'dir-navigator-ui-prev
      "h" #'dir-navigator-ui-up
      "l" #'dir-navigator-ui-select
      (kbd "RET") #'dir-navigator-ui-select
      "c" #'dir-navigator-ui-confirm
      "o" #'dir-navigator-ui-open-dired
      "a" #'dir-navigator-ui-add-bookmark
      "d" #'dir-navigator-ui-delete-bookmark
      "@" #'dir-navigator-ui-jump
      "gr" #'dir-navigator-ui-refresh
      "q" #'dir-navigator-ui-quit)))

(with-eval-after-load 'evil
  (dir-navigator-ui-setup-evil))

(define-derived-mode dir-navigator-mode special-mode "DirNav"
  "Major mode for interactive directory navigation with `@' bookmarks."
  :group 'dir-navigator
  (setq truncate-lines t))

(defun dir-navigator-ui--dir-stats (dir)
  "Return a cons cell (FILE-COUNT . TOTAL-BYTES) for direct children of DIR."
  (condition-case nil
      (let ((files (directory-files-and-attributes dir t "\\`[^.]" t))
            (count 0)
            (bytes 0))
        (dolist (entry files)
          (setq count (1+ count))
          (let ((sz (file-attribute-size (cdr entry))))
            (when (numberp sz)
              (setq bytes (+ bytes sz)))))
        (cons count bytes))
    (error (cons 0 0))))

(defun dir-navigator-ui--format-size (bytes)
  "Format BYTES into a compact human-readable string."
  (cond
   ((>= bytes (* 1024 1024)) (format "%.1fM" (/ (float bytes) (* 1024 1024))))
   ((>= bytes 1024) (format "%.1fK" (/ (float bytes) 1024.0)))
   (t (format "%dB" bytes))))

(defun dir-navigator-ui--insert-entry (label path &optional bookmark-name meta)
  "Insert a selectable line with LABEL, PATH, optional BOOKMARK-NAME, and META."
  (let ((start (point)))
    (insert (format "  %-24s %s%s\n"
                    label
                    path
                    (if meta (format "  [%s]" meta) "")))
    (add-text-properties
     start (point)
     (list 'dir-navigator-path path
           'dir-navigator-bookmark bookmark-name))))

(defun dir-navigator-ui-refresh (&optional clear-cache)
  "Render the current directory, subdirectories, and synced `@' bookmarks.
When called interactively or with CLEAR-CACHE, clears OS favorites cache."
  (interactive (list t))
  (when clear-cache
    (dir-navigator-os-clear-cache)
    (dir-navigator-remote-clear-cache))
  (let* ((dir (dir-navigator-sync-normalize-path
               (or dir-navigator-ui--current-dir default-directory)))
         (parent (dir-navigator-sync-normalize-path
                  (file-name-directory (directory-file-name dir))))
         (bookmarks (dir-navigator-sync-active-bookmarks))
         (subdirs (condition-case nil
                      (cl-remove-if-not
                       #'file-directory-p
                       (directory-files dir t "\\`[^.]"))
                    (error nil)))
         (inhibit-read-only t))
    (setq dir-navigator-ui--current-dir dir
          default-directory (file-name-as-directory dir))
    (erase-buffer)
    (insert (format "Directory Navigator — %s\n" dir))
    (insert (make-string 72 ?-) "\n")
    (insert "Keys: RET/l enter | c confirm | ^/h parent | a add @ | d del @ | @ jump | q quit\n\n")
    (insert "[Navigation]\n")
    (dir-navigator-ui--insert-entry "." dir nil "current")
    (unless (string= dir parent)
      (dir-navigator-ui--insert-entry ".." parent nil "parent"))
    (let ((compute-stats (<= (length subdirs) dir-navigator-ui-max-stat-dirs)))
      (dolist (sub (sort subdirs #'string<))
        (let* ((meta (when compute-stats
                       (let ((stats (dir-navigator-ui--dir-stats sub)))
                         (format "%d items, %s"
                                 (car stats)
                                 (dir-navigator-ui--format-size (cdr stats)))))))
          (dir-navigator-ui--insert-entry
           (concat (file-name-nondirectory sub) "/")
           (dir-navigator-sync-normalize-path sub)
           nil
           meta))))
    (insert "\n[@ Bookmarks]\n")
    (if bookmarks
        (dolist (bm bookmarks)
          (let ((name (plist-get bm :name))
                (path (plist-get bm :path)))
            (dir-navigator-ui--insert-entry
             (concat dir-navigator-bookmark-prefix name)
             path
             name
             nil)))
      (insert "  (no bookmarks yet — press 'a' to add current directory)\n"))
    (when dir-navigator-auto-import-os-favorites
      (let ((os-favs (dir-navigator-os-favorites)))
        (when os-favs
          (insert "\n[OS Favorites]\n")
          (dolist (fav os-favs)
            (dir-navigator-ui--insert-entry
             (format "%s%s:%s"
                     dir-navigator-bookmark-prefix
                     (plist-get fav :provider)
                     (plist-get fav :name))
             (plist-get fav :path)
             nil
             (symbol-name (plist-get fav :provider)))))))
    (when dir-navigator-auto-import-ssh-config
      (let ((hosts (dir-navigator-remote-cached-ssh-hosts)))
        (when hosts
          (insert "\n[Remote / SSH]\n")
          (dolist (h hosts)
            (let* ((alias (plist-get h :alias))
                   (host (plist-get h :hostname))
                   (user (plist-get h :user))
                   (meta (cond
                          ((and user host) (format "%s@%s" user host))
                          (host host)
                          (t "ssh"))))
              (dir-navigator-ui--insert-entry
               (format "%sssh:%s" dir-navigator-bookmark-prefix alias)
               (plist-get h :path)
               nil
               meta))))))
    (goto-char (point-min))
    (dir-navigator-ui-next)))

(defun dir-navigator-ui--line-path ()
  "Return the directory path property on the current line, or nil."
  (get-text-property (line-beginning-position) 'dir-navigator-path))

(defun dir-navigator-ui--line-bookmark ()
  "Return the bookmark name property on the current line, or nil."
  (get-text-property (line-beginning-position) 'dir-navigator-bookmark))

(defun dir-navigator-ui-next ()
  "Move point to the next selectable entry line."
  (interactive)
  (let ((start (point)))
    (forward-line 1)
    (while (and (not (eobp)) (not (dir-navigator-ui--line-path)))
      (forward-line 1))
    (unless (dir-navigator-ui--line-path)
      (goto-char start))))

(defun dir-navigator-ui-prev ()
  "Move point to the previous selectable entry line."
  (interactive)
  (let ((start (point)))
    (forward-line -1)
    (while (and (not (bobp)) (not (dir-navigator-ui--line-path)))
      (forward-line -1))
    (unless (dir-navigator-ui--line-path)
      (goto-char start))))

(defun dir-navigator-ui-up ()
  "Navigate to the parent directory."
  (interactive)
  (let* ((cur (or dir-navigator-ui--current-dir default-directory))
         (parent (dir-navigator-sync-normalize-path
                  (file-name-directory (directory-file-name cur)))))
    (setq dir-navigator-ui--current-dir parent)
    (dir-navigator-ui-refresh)))

(defun dir-navigator-ui--tui-finish (path)
  "Write PATH to TUI output file and close daemon frame or exit Emacs."
  (let ((out dir-navigator-ui--tui-output-file)
        (buf (current-buffer)))
    (with-temp-file out
      (insert path "\n"))
    (if (daemonp)
        (progn
          (kill-buffer buf)
          (delete-frame))
      (kill-emacs 0))))

(defun dir-navigator-ui-select ()
  "Enter the selected directory; on `.' confirm in TUI mode or open Dired."
  (interactive)
  (let ((path (dir-navigator-ui--line-path)))
    (unless path
      (user-error "No directory on current line"))
    (if (dir-navigator-sync-remote-path-p path)
        (if dir-navigator-ui--tui-output-file
            (dir-navigator-ui--tui-finish path)
          (dired path))
      (dir-navigator-zoxide-add path)
      (if (string= path dir-navigator-ui--current-dir)
          (if dir-navigator-ui--tui-output-file
              (dir-navigator-ui--tui-finish path)
            (dired path))
        (setq dir-navigator-ui--current-dir path)
        (dir-navigator-ui-refresh)))))

(defun dir-navigator-ui-confirm ()
  "Confirm the selected (or current) directory for TUI cd or Dired."
  (interactive)
  (let ((path (or (dir-navigator-ui--line-path) dir-navigator-ui--current-dir)))
    (unless path
      (user-error "No directory selected"))
    (dir-navigator-zoxide-add path)
    (if dir-navigator-ui--tui-output-file
        (dir-navigator-ui--tui-finish path)
      (dired path))))

(defun dir-navigator-ui-jump ()
  "Jump via `@' candidates, staying inside TUI mode when active."
  (interactive)
  (if dir-navigator-ui--tui-output-file
      (let ((target (dir-navigator--prompt-candidate)))
        (when (and target (file-directory-p target))
          (dir-navigator-zoxide-add target)
          (setq dir-navigator-ui--current-dir target)
          (dir-navigator-ui-refresh)))
    (dir-navigator-jump)))

(defun dir-navigator-ui-open-dired ()
  "Open the selected directory directly in Dired."
  (interactive)
  (let ((path (or (dir-navigator-ui--line-path) dir-navigator-ui--current-dir)))
    (dir-navigator-zoxide-add path)
    (dired path)))

(defun dir-navigator-ui-add-bookmark ()
  "Bookmark the selected (or current) directory as an `@' bookmark."
  (interactive)
  (let* ((path (or (dir-navigator-ui--line-path) dir-navigator-ui--current-dir))
         (default-name (dir-navigator--default-bookmark-name path))
         (name (read-string (format "Bookmark name for %s: " path) default-name))
         (norm (dir-navigator-sync-normalize-name name)))
    (when (string-empty-p norm)
      (user-error "Bookmark name cannot be empty"))
    (dir-navigator-sync-add norm path)
    (dir-navigator-zoxide-add path)
    (dir-navigator-ui-refresh)
    (message "Bookmarked @%s -> %s" norm path)))

(defun dir-navigator-ui-delete-bookmark ()
  "Delete the `@' bookmark on the current line."
  (interactive)
  (let ((name (dir-navigator-ui--line-bookmark)))
    (unless name
      (user-error "Move point to an @ bookmark line to delete"))
    (dir-navigator-sync-remove name)
    (dir-navigator-ui-refresh)
    (message "Removed bookmark @%s" name)))

(defun dir-navigator-ui-quit ()
  "Quit the `dir-navigator-mode' buffer (or close frame/exit in TUI mode)."
  (interactive)
  (if dir-navigator-ui--tui-output-file
      (if (daemonp)
          (progn
            (kill-buffer (current-buffer))
            (delete-frame))
        (kill-emacs 0))
    (quit-window t)))

(defun dir-navigator-ui-open (&optional dir tui-output-file)
  "Open `dir-navigator-mode' buffer for DIR (and optional TUI-OUTPUT-FILE)."
  (let ((buf (if tui-output-file
                 (generate-new-buffer "*dir-navigator-tui*")
               (get-buffer-create "*dir-navigator*")))
        (target (dir-navigator-sync-normalize-path (or dir default-directory))))
    (with-current-buffer buf
      (dir-navigator-mode)
      (setq dir-navigator-ui--current-dir target
            dir-navigator-ui--tui-output-file tui-output-file)
      (dir-navigator-ui-refresh))
    buf))

(provide 'dir-navigator-ui)
;;; dir-navigator-ui.el ends here
