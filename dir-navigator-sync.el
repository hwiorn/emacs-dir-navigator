;;; dir-navigator-sync.el --- TSV and Emacs bookmark.el sync -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Tim Lee
;; Author: Tim Lee <hwiorn@gmail.com>
;; URL: https://github.com/hwiorn/emacs-dir-navigator
;; Package-Requires: ((emacs "29.1"))
;; Keywords: files, convenience, tools

;;; Commentary:
;; Bidirectional bookmark synchronization between Emacs `bookmark.el' and
;; the shared 4-column TSV file used by the shell CLI (`bin/dir-navigator').
;; Uses Last-Write-Wins (LWW) timestamps with soft-delete tombstones and
;; atomic file replacement to prevent resurrection or partial reads.

;;; Code:

(require 'bookmark)
(require 'cl-lib)
(require 'subr-x)

(defgroup dir-navigator nil
  "Interactive directory navigator with @ bookmark sync and zoxide integration."
  :group 'dired
  :prefix "dir-navigator-")

(defun dir-navigator-sync--default-data-dir ()
  "Return the XDG data directory for dir-navigator."
  (expand-file-name
   "dir-navigator"
   (or (getenv "XDG_DATA_HOME")
       (expand-file-name "~/.local/share"))))

(defcustom dir-navigator-bookmarks-file
  (expand-file-name "bookmarks.tsv" (dir-navigator-sync--default-data-dir))
  "Path to the shared 4-column TSV bookmark store."
  :type 'file
  :group 'dir-navigator)

(defcustom dir-navigator-bookmark-prefix "@"
  "Prefix used when saving dir-navigator bookmarks into `bookmark.el'."
  :type 'string
  :group 'dir-navigator)

(defun dir-navigator-sync-remote-path-p (path)
  "Return non-nil if PATH is a TRAMP remote path (syntactic, no network I/O)."
  (and (stringp path)
       (or (string-match-p "\\`/[a-zA-Z0-9_-]+:[^:]*:" path)
           (string-prefix-p "ssh:" path))))

(defun dir-navigator-sync-normalize-path (path)
  "Normalize directory PATH, preserving TRAMP remote paths without local I/O."
  (if (dir-navigator-sync-remote-path-p path)
      (if (and (string-suffix-p "/" path)
               (not (string-suffix-p ":/" path)))
          (substring path 0 -1)
        path)
    (let ((expanded (expand-file-name path)))
      (if (string= expanded "/")
          "/"
        (directory-file-name expanded)))))

(defun dir-navigator-sync-normalize-name (name)
  "Sanitize control chars and strip leading `@' prefix from bookmark NAME."
  (let* ((cleaned (replace-regexp-in-string "[\t\r\n]+" " " (format "%s" name)))
         (trimmed (string-trim cleaned)))
    (if (and (not (string-empty-p dir-navigator-bookmark-prefix))
             (string-prefix-p dir-navigator-bookmark-prefix trimmed))
        (substring trimmed (length dir-navigator-bookmark-prefix))
      trimmed)))

(defun dir-navigator-sync-make-entry (name path updated-at status)
  "Construct a bookmark entry plist from NAME, PATH, UPDATED-AT, and STATUS."
  (list :name (dir-navigator-sync-normalize-name name)
        :path (dir-navigator-sync-normalize-path path)
        :updated-at (if (integerp updated-at) updated-at (truncate (float-time)))
        :status (if (memq status '(active deleted)) status 'active)))

(defun dir-navigator-sync-find-entry (name entries)
  "Find entry matching normalized NAME in ENTRIES."
  (let ((target (dir-navigator-sync-normalize-name name)))
    (cl-find-if (lambda (e) (string= (plist-get e :name) target)) entries)))

(defun dir-navigator-sync-read-tsv (&optional file)
  "Read bookmark entries from TSV FILE (default `dir-navigator-bookmarks-file')."
  (let ((path (or file dir-navigator-bookmarks-file))
        (entries nil))
    (when (file-readable-p path)
      (with-temp-buffer
        (insert-file-contents path)
        (goto-char (point-min))
        (while (not (eobp))
          (let ((line (buffer-substring-no-properties
                       (line-beginning-position) (line-end-position))))
            (unless (or (string-empty-p (string-trim line))
                        (string-prefix-p "#" line))
              (let ((cols (split-string line "\t")))
                (when (>= (length cols) 2)
                  (let* ((name (nth 0 cols))
                         (dir (nth 1 cols))
                         (ts (if (nth 2 cols) (string-to-number (nth 2 cols)) 0))
                         (st-str (or (nth 3 cols) "active"))
                         (st (if (string= st-str "deleted") 'deleted 'active)))
                    (unless (or (string-empty-p name) (string-empty-p dir))
                      (push (dir-navigator-sync-make-entry name dir (truncate ts) st)
                            entries)))))))
          (forward-line 1))))
    (nreverse entries)))

(defun dir-navigator-sync-write-tsv (entries &optional file)
  "Atomically write ENTRIES to TSV FILE using a same-directory temporary file."
  (let* ((target (or file dir-navigator-bookmarks-file))
         (dir (file-name-directory target))
         (sorted (sort (copy-sequence entries)
                       (lambda (a b)
                         (string< (plist-get a :name) (plist-get b :name))))))
    (make-directory dir t)
    (let ((tmp (make-temp-file (expand-file-name ".bookmarks." dir) nil ".tmp")))
      (condition-case err
          (progn
            (with-temp-file tmp
              (dolist (e sorted)
                (insert (format "%s\t%s\t%d\t%s\n"
                                (plist-get e :name)
                                (plist-get e :path)
                                (plist-get e :updated-at)
                                (symbol-name (plist-get e :status))))))
            (rename-file tmp target t))
        (error
         (when (file-exists-p tmp)
           (delete-file tmp))
         (signal (car err) (cdr err)))))))

(defun dir-navigator-sync-merge-entries (local remote)
  "Merge LOCAL and REMOTE entry lists via LWW timestamp; ties favor `deleted'."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (entry (append local remote))
      (let* ((name (plist-get entry :name))
             (existing (gethash name table)))
        (cond
         ((null existing)
          (puthash name entry table))
         ((> (plist-get entry :updated-at) (plist-get existing :updated-at))
          (puthash name entry table))
         ((and (= (plist-get entry :updated-at) (plist-get existing :updated-at))
               (eq (plist-get entry :status) 'deleted))
          (puthash name entry table)))))
    (let (result)
      (maphash (lambda (_k v) (push v result)) table)
      (sort result (lambda (a b) (string< (plist-get a :name) (plist-get b :name)))))))

(defun dir-navigator-sync--no-file-p (filename)
  "Return non-nil if FILENAME is a Bookmark+ virtual no-file placeholder."
  (and (stringp filename)
       (string-match-p "\\`[ \t]*-[ \t]*no file[ \t]*-\\'" filename)))

(defun dir-navigator-sync--emacs-dir-bookmarks ()
  "Extract directory bookmarks from `bookmark-alist' as entry plists.
Non-directory (regular file) and Bookmark+ virtual no-file entries are excluded."
  (bookmark-maybe-load-default-file)
  (let ((entries nil))
    (dolist (bm bookmark-alist)
      (let* ((raw-name (car bm))
             (filename (bookmark-get-filename bm)))
        (when (and (stringp raw-name)
                   (stringp filename)
                   (not (string-empty-p filename))
                   (not (dir-navigator-sync--no-file-p filename)))
          (if (dir-navigator-sync-remote-path-p filename)
              (when (or (string-suffix-p "/" filename)
                        (string-suffix-p ":" filename))
                (push (dir-navigator-sync-make-entry raw-name filename 0 'active)
                      entries))
            (let ((expanded (expand-file-name filename)))
              (when (or (file-directory-p expanded)
                        (string-suffix-p "/" filename))
                (push (dir-navigator-sync-make-entry raw-name expanded 0 'active)
                      entries)))))))
    (nreverse entries)))

(defun dir-navigator-sync--apply-to-bookmark-alist (entries)
  "Apply merged ENTRIES to `bookmark-alist' for prefixed `@' bookmarks."
  (bookmark-maybe-load-default-file)
  (let ((changed nil))
    (dolist (entry entries)
      (let* ((name (plist-get entry :name))
             (prefixed (concat dir-navigator-bookmark-prefix name))
             (path (file-name-as-directory (plist-get entry :path)))
             (status (plist-get entry :status))
             (existing-prefixed (assoc prefixed bookmark-alist))
             (existing-plain (assoc name bookmark-alist)))
        (cond
         ((eq status 'deleted)
          (when existing-prefixed
            (setq bookmark-alist (assoc-delete-all prefixed bookmark-alist))
            (setq changed t)))
         ((eq status 'active)
          (unless (and existing-plain
                       (not existing-prefixed)
                       (equal (dir-navigator-sync-normalize-path
                               (or (bookmark-get-filename existing-plain) ""))
                              (plist-get entry :path)))
            (unless (and existing-prefixed
                         (equal (bookmark-get-filename existing-prefixed) path))
              (let ((record
                     (if (and existing-prefixed (listp (cdr existing-prefixed)))
                         (cons (cons 'filename path)
                               (assq-delete-all
                                'filename (copy-alist (cdr existing-prefixed))))
                       (list (cons 'filename path)
                             (cons 'front-context-string "")
                             (cons 'rear-context-string "")
                             (cons 'position 1)))))
                (setq bookmark-alist
                      (cons (cons prefixed record)
                            (assoc-delete-all prefixed bookmark-alist)))
                (setq changed t))))))))
    (when (and changed bookmark-save-flag)
      (bookmark-save))
    changed))

(defun dir-navigator-sync-all ()
  "Perform bidirectional sync between `bookmarks.tsv' and Emacs `bookmark.el'.
Returns the merged list of all entries (including tombstones)."
  (let* ((tsv-entries (dir-navigator-sync-read-tsv))
         (emacs-entries (dir-navigator-sync--emacs-dir-bookmarks))
         (merged (dir-navigator-sync-merge-entries emacs-entries tsv-entries)))
    (dir-navigator-sync--apply-to-bookmark-alist merged)
    (dir-navigator-sync-write-tsv merged)
    merged))

(defun dir-navigator-sync-active-bookmarks ()
  "Sync and return only active bookmark entries."
  (cl-remove-if-not (lambda (e) (eq (plist-get e :status) 'active))
                    (dir-navigator-sync-all)))

(defun dir-navigator-sync-add (name path &optional timestamp)
  "Add or update bookmark NAME pointing to directory PATH at TIMESTAMP."
  (let* ((ts (or timestamp (truncate (float-time))))
         (entry (dir-navigator-sync-make-entry name path ts 'active))
         (current (dir-navigator-sync-read-tsv))
         (merged (dir-navigator-sync-merge-entries current (list entry))))
    (dir-navigator-sync-write-tsv merged)
    (dir-navigator-sync--apply-to-bookmark-alist merged)
    entry))

(defun dir-navigator-sync-remove (name &optional timestamp)
  "Tombstone-delete bookmark NAME at TIMESTAMP and remove it from `bookmark-alist'."
  (let* ((ts (or timestamp (truncate (float-time))))
         (norm (dir-navigator-sync-normalize-name name))
         (current (dir-navigator-sync-read-tsv))
         (existing (dir-navigator-sync-find-entry norm current))
         (old-path (if existing (plist-get existing :path) "/"))
         (tombstone (dir-navigator-sync-make-entry norm old-path ts 'deleted))
         (merged (dir-navigator-sync-merge-entries current (list tombstone))))
    (dir-navigator-sync-write-tsv merged)
    (dir-navigator-sync--apply-to-bookmark-alist merged)
    tombstone))

(defun dir-navigator-sync-prune (&optional timestamp)
  "Tombstone active bookmarks whose directories no longer exist.
Returns a list of pruned bookmark names."
  (let* ((ts (or timestamp (truncate (float-time))))
         (active (dir-navigator-sync-active-bookmarks))
         (pruned nil))
    (dolist (entry active)
      (let ((name (plist-get entry :name))
            (path (plist-get entry :path)))
        (unless (or (dir-navigator-sync-remote-path-p path)
                    (file-directory-p path))
          (dir-navigator-sync-remove name ts)
          (push name pruned))))
    (nreverse pruned)))

(defvar dir-navigator-sync--in-sync nil
  "Re-entrancy guard preventing advice recursion during sync.")

(defun dir-navigator-sync--on-bookmark-delete (bookmark-name &rest _)
  "Advice for `bookmark-delete': tombstone `@' or synced directory bookmarks."
  (when (and (not dir-navigator-sync--in-sync)
             (stringp bookmark-name))
    (let* ((prefixed-p (and (not (string-empty-p dir-navigator-bookmark-prefix))
                            (string-prefix-p dir-navigator-bookmark-prefix bookmark-name)))
           (norm (dir-navigator-sync-normalize-name bookmark-name))
           (in-tsv (and (not prefixed-p)
                        (let ((e (dir-navigator-sync-find-entry
                                  norm (dir-navigator-sync-read-tsv))))
                          (and e (eq (plist-get e :status) 'active))))))
      (when (or prefixed-p in-tsv)
        (let ((dir-navigator-sync--in-sync t))
          (dir-navigator-sync-remove norm))))))

(defun dir-navigator-sync--sync-named-bookmark (name)
  "Sync directory bookmark NAME from `bookmark-alist' into TSV."
  (when (and (not dir-navigator-sync--in-sync)
             (stringp name))
    (let* ((bm (assoc name bookmark-alist))
           (filename (and bm (bookmark-get-filename bm))))
      (when (and (stringp filename)
                 (not (string-empty-p filename))
                 (not (dir-navigator-sync--no-file-p filename))
                 (if (dir-navigator-sync-remote-path-p filename)
                     (or (string-suffix-p "/" filename)
                         (string-suffix-p ":" filename))
                   (or (file-directory-p (expand-file-name filename))
                       (string-suffix-p "/" filename))))
        (let ((dir-navigator-sync--in-sync t))
          (dir-navigator-sync-add
           name
           (if (dir-navigator-sync-remote-path-p filename)
               filename
             (expand-file-name filename))))))))

(defun dir-navigator-sync--on-bookmark-set (_prompt name &rest _)
  "Advice for `bookmark-set-internal': sync newly saved directory bookmarks."
  (dir-navigator-sync--sync-named-bookmark name))

(defun dir-navigator-sync--on-bookmark-store (name &rest _)
  "Advice for `bookmark-store' (standard & Bookmark+): sync directory bookmarks."
  (dir-navigator-sync--sync-named-bookmark name))

(provide 'dir-navigator-sync)
;;; dir-navigator-sync.el ends here
