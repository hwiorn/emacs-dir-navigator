;;; dir-navigator-zoxide.el --- Zoxide and fallback history -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Tim Lee
;; Author: Tim Lee <hwiorn@gmail.com>
;; URL: https://github.com/hwiorn/emacs-dir-navigator
;; Package-Requires: ((emacs "29.1"))
;; Keywords: files, convenience, tools

;;; Commentary:
;; Integrates `zoxide' frecency queries and asynchronous directory recording,
;; with a graceful local TSV history fallback when `zoxide' is unavailable.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'dir-navigator-sync)

(defcustom dir-navigator-zoxide-executable (executable-find "zoxide")
  "Path to the `zoxide' binary, or nil to use the built-in fallback history."
  :type '(choice (const :tag "Disabled (use fallback)" nil)
                 (file :tag "zoxide binary"))
  :group 'dir-navigator)

(defcustom dir-navigator-history-file
  (expand-file-name "history.tsv" (dir-navigator-sync--default-data-dir))
  "Fallback directory history TSV used when `zoxide' is not installed."
  :type 'file
  :group 'dir-navigator)

(defun dir-navigator-zoxide-available-p ()
  "Return non-nil if `dir-navigator-zoxide-executable' is executable."
  (and (stringp dir-navigator-zoxide-executable)
       (file-executable-p dir-navigator-zoxide-executable)))

(defun dir-navigator-zoxide--parse-query-output (output)
  "Parse `zoxide query -l -s' OUTPUT into a list of plists (:score :path)."
  (let ((entries nil))
    (dolist (line (split-string (or output "") "\n" t))
      (when (string-match "\\`[ \t]*\\([0-9]+\\(?:\\.[0-9]+\\)?\\)[ \t]+\\(.+\\)\\'" line)
        (let ((score (string-to-number (match-string 1 line)))
              (path (dir-navigator-sync-normalize-path (match-string 2 line))))
          (push (list :score score :path path :source 'zoxide) entries))))
    (nreverse entries)))

(defun dir-navigator-zoxide--read-fallback ()
  "Read fallback history TSV returning list of (:path :count :last-seen :score)."
  (let ((entries nil))
    (when (file-readable-p dir-navigator-history-file)
      (with-temp-buffer
        (insert-file-contents dir-navigator-history-file)
        (goto-char (point-min))
        (while (not (eobp))
          (let ((line (buffer-substring-no-properties
                       (line-beginning-position) (line-end-position))))
            (unless (string-empty-p (string-trim line))
              (let ((cols (split-string line "\t")))
                (when (>= (length cols) 3)
                  (let ((path (dir-navigator-sync-normalize-path (nth 0 cols)))
                        (count (string-to-number (nth 1 cols)))
                        (seen (string-to-number (nth 2 cols))))
                    (push (list :path path
                                :count count
                                :last-seen seen
                                :score (float count)
                                :source 'fallback)
                          entries))))))
          (forward-line 1))))
    (sort entries
          (lambda (a b)
            (if (/= (plist-get a :count) (plist-get b :count))
                (> (plist-get a :count) (plist-get b :count))
              (> (plist-get a :last-seen) (plist-get b :last-seen)))))))

(defun dir-navigator-zoxide--write-fallback (entries)
  "Atomically persist fallback history ENTRIES to `dir-navigator-history-file'."
  (let* ((target dir-navigator-history-file)
         (dir (file-name-directory target)))
    (make-directory dir t)
    (let ((tmp (make-temp-file (expand-file-name ".history." dir) nil ".tmp")))
      (condition-case err
          (progn
            (with-temp-file tmp
              (dolist (e entries)
                (insert (format "%s\t%d\t%d\n"
                                (plist-get e :path)
                                (plist-get e :count)
                                (plist-get e :last-seen)))))
            (rename-file tmp target t))
        (error
         (when (file-exists-p tmp) (delete-file tmp))
         (signal (car err) (cdr err)))))))

(defun dir-navigator-zoxide-add (dir &optional timestamp)
  "Record a visit to DIR in `zoxide' (async) or fallback history at TIMESTAMP."
  (when (and (stringp dir) (file-directory-p dir))
    (let ((norm (dir-navigator-sync-normalize-path dir))
          (ts (or timestamp (truncate (float-time)))))
      (if (dir-navigator-zoxide-available-p)
          (ignore-errors
            (start-process "dir-navigator-zoxide-add" nil
                           dir-navigator-zoxide-executable "add" norm))
        (let* ((entries (dir-navigator-zoxide--read-fallback))
               (existing (cl-find-if (lambda (e) (string= (plist-get e :path) norm))
                                     entries)))
          (if existing
              (progn
                (plist-put existing :count (1+ (plist-get existing :count)))
                (plist-put existing :last-seen ts)
                (plist-put existing :score (float (plist-get existing :count))))
            (push (list :path norm :count 1 :last-seen ts :score 1.0 :source 'fallback)
                  entries))
          (dir-navigator-zoxide--write-fallback entries))))))

(defun dir-navigator-zoxide-list ()
  "Return frecency-ranked directory entries from `zoxide' or fallback history."
  (if (dir-navigator-zoxide-available-p)
      (condition-case nil
          (with-temp-buffer
            (let ((code (call-process dir-navigator-zoxide-executable
                                      nil t nil "query" "-l" "-s")))
              (if (zerop code)
                  (dir-navigator-zoxide--parse-query-output (buffer-string))
                (dir-navigator-zoxide--read-fallback))))
        (error (dir-navigator-zoxide--read-fallback)))
    (dir-navigator-zoxide--read-fallback)))

(provide 'dir-navigator-zoxide)
;;; dir-navigator-zoxide.el ends here
