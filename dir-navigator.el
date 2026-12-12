;;; dir-navigator.el --- Directory navigator with @ bookmark sync & zoxide -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Tim Lee
;; Author: Tim Lee <hwiorn@gmail.com>
;; Version: 2.0.0
;; URL: https://github.com/hwiorn/emacs-dir-navigator
;; Package-Requires: ((emacs "29.1"))
;; Keywords: files, convenience, tools, dired

;;; Commentary:
;; `dir-navigator' provides fast directory navigation across Dired, Eshell,
;; terminal Emacs TUI, and external shells (zsh, bash, fish) with:
;; - Bidirectional `@' bookmark sync with Emacs `bookmark.el'
;; - `zoxide' frecency integration (with graceful local fallback)
;; - Fast `completing-read' `@' jump in Dired + dedicated `dir-navigator-mode' UI
;; - Both Evil normal-state and default Emacs keybindings

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'subr-x)
(require 'dir-navigator-sync)
(require 'dir-navigator-zoxide)
(require 'dir-navigator-os)
(require 'dir-navigator-remote)
(require 'dir-navigator-ui)

(declare-function eshell/cd "em-dirs" (&rest args))
(declare-function evil-define-key* "evil" (state keymap key def &rest bindings))
(declare-function evil-get-auxiliary-keymap "evil" (map state &optional create ignore-parent))

(defun dir-navigator--default-bookmark-name (path)
  "Return a non-empty default bookmark name for directory PATH."
  (let ((base (file-name-nondirectory (directory-file-name (dir-navigator-sync-normalize-path path)))))
    (if (string-empty-p base) "root" base)))

(defcustom dir-navigator-auto-record-dired t
  "When non-nil, record visited Dired directories into `zoxide'/history."
  :type 'boolean
  :group 'dir-navigator)

(defun dir-navigator-candidates ()
  "Return merged, deduplicated jump candidates from `@' bookmarks and `zoxide'."
  (let ((seen (make-hash-table :test #'equal))
        (result nil))
    (dolist (bm (dir-navigator-sync-active-bookmarks))
      (let* ((name (plist-get bm :name))
             (path (plist-get bm :path))
             (label (concat dir-navigator-bookmark-prefix name)))
        (puthash path t seen)
        (push (list :source 'bookmark :name name :label label :path path :score nil)
              result)))
    (when dir-navigator-auto-import-os-favorites
      (dolist (fav (dir-navigator-os-favorites))
        (let* ((provider (plist-get fav :provider))
               (name (plist-get fav :name))
               (path (plist-get fav :path))
               (label (format "%s%s:%s" dir-navigator-bookmark-prefix provider name)))
          (unless (gethash path seen)
            (puthash path t seen)
            (push (list :source 'os-favorite :name name :label label :path path :score nil)
                  result)))))
    (when dir-navigator-auto-import-ssh-config
      (dolist (h (dir-navigator-remote-cached-ssh-hosts))
        (let* ((alias (plist-get h :alias))
               (path (plist-get h :path))
               (label (format "%sssh:%s" dir-navigator-bookmark-prefix alias)))
          (unless (gethash path seen)
            (puthash path t seen)
            (push (list :source 'ssh :name alias :label label :path path :score nil)
                  result)))))
    (dolist (zx (dir-navigator-zoxide-list))
      (let ((path (plist-get zx :path)))
        (unless (gethash path seen)
          (puthash path t seen)
          (push (list :source (plist-get zx :source)
                      :name nil
                      :label path
                      :path path
                      :score (plist-get zx :score))
                result))))
    (nreverse result)))

(defun dir-navigator--resolve-query (query candidates)
  "Resolve QUERY against CANDIDATES; return matching path or nil."
  (let ((norm (dir-navigator-sync-normalize-name query)))
    (or (plist-get (cl-find-if
                    (lambda (c)
                      (and (eq (plist-get c :source) 'bookmark)
                           (string= (plist-get c :name) norm)))
                    candidates)
                   :path)
        (plist-get (cl-find-if
                    (lambda (c)
                      (string-match-p (regexp-quote norm) (plist-get c :label)))
                    candidates)
                   :path)
        (plist-get (cl-find-if
                    (lambda (c)
                      (string-match-p (regexp-quote norm) (plist-get c :path)))
                    candidates)
                   :path))))

(defun dir-navigator--prompt-candidate (&optional initial-input)
  "Prompt user with `completing-read' over merged candidates and return path."
  (let* ((candidates (dir-navigator-candidates))
         (table (mapcar (lambda (c)
                          (cons (plist-get c :label) (plist-get c :path)))
                        candidates)))
    (unless table
      (user-error "No @ bookmarks or zoxide directories available"))
    (let* ((completion-extra-properties
            (list :annotation-function
                  (lambda (cand)
                    (let ((path (cdr (assoc cand table))))
                      (if (and path (not (string= cand path)))
                          (format "  %s" path)
                        "")))))
           (choice (completing-read "Jump (@): " table nil nil initial-input)))
      (or (cdr (assoc choice table))
          (dir-navigator--resolve-query choice candidates)
          (and (file-directory-p choice) (dir-navigator-sync-normalize-path choice))))))

;;;###autoload
(defun dir-navigator (&optional dir)
  "Open the dedicated `dir-navigator-mode' buffer for DIR."
  (interactive)
  (pop-to-buffer-same-window (dir-navigator-ui-open (or dir default-directory))))

;;;###autoload
(defun dir-navigator-jump (&optional query)
  "Jump to a bookmarked or frecency-ranked directory in Dired.
If QUERY is provided and resolves uniquely, jump immediately."
  (interactive)
  (let* ((candidates (dir-navigator-candidates))
         (target (if (and (stringp query) (not (string-empty-p query)))
                     (or (dir-navigator--resolve-query query candidates)
                         (dir-navigator--prompt-candidate query))
                   (dir-navigator--prompt-candidate))))
    (unless (and target
                 (or (dir-navigator-sync-remote-path-p target)
                     (file-directory-p target)))
      (user-error "Directory not found: %s" (or target query "")))
    (unless (dir-navigator-sync-remote-path-p target)
      (dir-navigator-zoxide-add target))
    (dired target)))

;;;###autoload
(defun dir-navigator-add-bookmark (&optional dir name)
  "Add DIR (default `default-directory') as an `@' bookmark named NAME."
  (interactive)
  (let* ((target (dir-navigator-sync-normalize-path (or dir default-directory)))
         (default-name (dir-navigator--default-bookmark-name target))
         (bm-name (or name
                      (read-string (format "Bookmark name for %s: " target)
                                   default-name))))
    (let ((norm (dir-navigator-sync-normalize-name bm-name)))
      (when (string-empty-p norm)
        (user-error "Bookmark name cannot be empty"))
      (dir-navigator-sync-add norm target)
      (dir-navigator-zoxide-add target)
      (message "Bookmarked @%s -> %s" norm target))))

;;;###autoload
(defun dir-navigator-remove-bookmark (&optional name)
  "Remove `@' bookmark NAME (prompts if omitted)."
  (interactive)
  (let* ((active (dir-navigator-sync-active-bookmarks))
         (names (mapcar (lambda (e) (plist-get e :name)) active)))
    (unless (or name names)
      (user-error "No @ bookmarks to remove"))
    (let* ((target (or name (completing-read "Remove @ bookmark: " names nil t)))
           (norm (dir-navigator-sync-normalize-name target)))
      (when (string-empty-p norm)
        (user-error "Bookmark name cannot be empty"))
      (dir-navigator-sync-remove norm)
      (message "Removed bookmark @%s" norm))))

;;;###autoload
(defun dir-navigator-prune-bookmarks ()
  "Remove `@' bookmarks whose target directories no longer exist."
  (interactive)
  (let ((pruned (dir-navigator-sync-prune)))
    (if pruned
        (message "Pruned %d stale bookmark(s): %s"
                 (length pruned) (string-join pruned ", "))
      (message "No stale @ bookmarks found"))))

;;;###autoload
(defun dir-navigator-dired-at (arg)
  "In Dired, jump via `@' bookmarks + zoxide.
With prefix argument ARG (`C-u @'), bookmark the current Dired directory."
  (interactive "P")
  (if arg
      (dir-navigator-add-bookmark (dired-current-directory))
    (dir-navigator-jump)))

;;;###autoload
(defun dir-navigator-tui-select (output-file &optional start-dir)
  "Open `dir-navigator-mode' in TUI selection mode and write result to OUTPUT-FILE."
  (switch-to-buffer (dir-navigator-ui-open (or start-dir default-directory) output-file)))

;;; --- Eshell Integration ---

;;;###autoload
(defun eshell/@ (&rest args)
  "Eshell command `@' for directory bookmarks and zoxide jump.
Usage:
  @             interactive jump
  @ <query>     jump to bookmark or zoxide match
  @ + [name]    bookmark current directory
  @ - <name>    remove bookmark"
  (let* ((str-args (mapcar (lambda (a) (format "%s" a)) args))
         (cmd (car str-args))
         (rest (cdr str-args)))
    (cond
     ((equal cmd "+")
      (let* ((dir (dir-navigator-sync-normalize-path default-directory))
             (name (if rest
                       (string-join rest " ")
                     (dir-navigator--default-bookmark-name dir))))
        (dir-navigator-sync-add name dir)
        (dir-navigator-zoxide-add dir)
        (format "Bookmarked @%s -> %s" (dir-navigator-sync-normalize-name name) dir)))
     ((and (stringp cmd) (string-prefix-p "+" cmd) (> (length cmd) 1))
      (let* ((dir (dir-navigator-sync-normalize-path default-directory))
             (first (substring cmd 1))
             (name (if rest (string-join (cons first rest) " ") first)))
        (dir-navigator-sync-add name dir)
        (dir-navigator-zoxide-add dir)
        (format "Bookmarked @%s -> %s" (dir-navigator-sync-normalize-name name) dir)))
     ((equal cmd "-")
      (unless rest
        (user-error "Usage: @ - <bookmark-name>"))
      (let ((name (string-join rest " ")))
        (dir-navigator-sync-remove name)
        (format "Removed @%s" (dir-navigator-sync-normalize-name name))))
     ((and (stringp cmd) (string-prefix-p "-" cmd) (> (length cmd) 1))
      (let* ((first (substring cmd 1))
             (name (if rest (string-join (cons first rest) " ") first)))
        (dir-navigator-sync-remove name)
        (format "Removed @%s" (dir-navigator-sync-normalize-name name))))
     (t
      (let* ((query (when str-args (string-join str-args " ")))
             (candidates (dir-navigator-candidates))
             (target (if query
                         (or (dir-navigator--resolve-query query candidates)
                             (dir-navigator--prompt-candidate query))
                       (dir-navigator--prompt-candidate))))
        (unless (and target
                     (or (dir-navigator-sync-remote-path-p target)
                         (file-directory-p target)))
          (user-error "Directory not found: %s" (or target query "")))
        (unless (dir-navigator-sync-remote-path-p target)
          (dir-navigator-zoxide-add target))
        (eshell/cd target))))))

;;;###autoload
(defun eshell/dn (&rest args)
  "Eshell command `dn' delegating to `eshell/@' with ARGS."
  (apply #'eshell/@ args))

;;;###autoload
(defun eshell/ecd (&rest args)
  "Eshell alias `ecd' delegating to `eshell/@' with ARGS."
  (apply #'eshell/@ args))

;;; --- Dired & Global Minor Mode ---

(defun dir-navigator--on-dired-readin ()
  "Record visited Dired directory into `zoxide' / fallback history."
  (when (and dir-navigator-auto-record-dired (bound-and-true-p dired-directory))
    (let ((dir (dired-current-directory)))
      (when (and (stringp dir)
                 (not (dir-navigator-sync-remote-path-p dir))
                 (file-directory-p dir))
        (dir-navigator-zoxide-add dir)))))

(defvar dir-navigator--prev-dired-at-binding nil
  "Previous binding of `@' in `dired-mode-map' saved before overriding.")

(defvar dir-navigator--prev-evil-dired-at-binding nil
  "Previous Evil normal-state binding of `@' in `dired-mode-map'.")

(defun dir-navigator--setup-dired-key ()
  "Bind `@' in `dired-mode-map' (and Evil normal state if loaded)."
  (let ((cur (lookup-key dired-mode-map (kbd "@"))))
    (unless (eq cur #'dir-navigator-dired-at)
      (setq dir-navigator--prev-dired-at-binding cur)))
  (define-key dired-mode-map (kbd "@") #'dir-navigator-dired-at)
  (when (fboundp 'evil-define-key*)
    (when (fboundp 'evil-get-auxiliary-keymap)
      (let* ((aux (evil-get-auxiliary-keymap dired-mode-map 'normal nil t))
             (ecur (and (keymapp aux) (lookup-key aux (kbd "@")))))
        (unless (eq ecur #'dir-navigator-dired-at)
          (setq dir-navigator--prev-evil-dired-at-binding ecur))))
    (evil-define-key* 'normal dired-mode-map "@" #'dir-navigator-dired-at)))

(defun dir-navigator--teardown-dired-key ()
  "Restore previous `@' binding in `dired-mode-map' (and Evil normal state)."
  (define-key dired-mode-map (kbd "@") dir-navigator--prev-dired-at-binding)
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'normal dired-mode-map "@" dir-navigator--prev-evil-dired-at-binding)))

;;;###autoload
(define-minor-mode dir-navigator-global-mode
  "Global minor mode enabling Dired `@' jump and automatic zoxide/bookmark sync."
  :global t
  :group 'dir-navigator
  (if dir-navigator-global-mode
      (progn
        (dir-navigator--setup-dired-key)
        (with-eval-after-load 'evil
          (when dir-navigator-global-mode
            (dir-navigator--setup-dired-key)))
        (add-hook 'dired-after-readin-hook #'dir-navigator--on-dired-readin)
        (advice-add 'bookmark-delete :after #'dir-navigator-sync--on-bookmark-delete)
        (advice-add 'bookmark-set-internal :after #'dir-navigator-sync--on-bookmark-set)
        (advice-add 'bookmark-store :after #'dir-navigator-sync--on-bookmark-store)
        (dir-navigator-sync-all))
    (dir-navigator--teardown-dired-key)
    (remove-hook 'dired-after-readin-hook #'dir-navigator--on-dired-readin)
    (advice-remove 'bookmark-delete #'dir-navigator-sync--on-bookmark-delete)
    (advice-remove 'bookmark-set-internal #'dir-navigator-sync--on-bookmark-set)
    (advice-remove 'bookmark-store #'dir-navigator-sync--on-bookmark-store)))

(provide 'dir-navigator)
;;; dir-navigator.el ends here
