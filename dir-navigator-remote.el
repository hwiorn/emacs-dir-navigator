;;; dir-navigator-remote.el --- SSH config & TRAMP remote access -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Tim Lee
;; Author: Tim Lee <hwiorn@gmail.com>
;; URL: https://github.com/hwiorn/emacs-dir-navigator
;; Package-Requires: ((emacs "29.1"))
;; Keywords: files, convenience, tools, comm

;;; Commentary:
;; Parses `~/.ssh/config' (including recursive `Include' directives) and
;; exposes concrete SSH host aliases as `@ssh:<host>' candidates targeting
;; TRAMP `/ssh:<host>:' paths for seamless remote Dired and Eshell access.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'dir-navigator-sync)

(defcustom dir-navigator-auto-import-ssh-config t
  "When non-nil, automatically include hosts from `~/.ssh/config' in candidates."
  :type 'boolean
  :group 'dir-navigator)

(defcustom dir-navigator-ssh-config-file (expand-file-name "~/.ssh/config")
  "Path to the primary SSH client config file."
  :type 'file
  :group 'dir-navigator)

(defcustom dir-navigator-remote-cache-ttl 30
  "Seconds to cache parsed SSH config hosts before re-reading."
  :type 'integer
  :group 'dir-navigator)

(defvar dir-navigator-remote--cache nil
  "Cached SSH hosts cons cell (TIMESTAMP . HOSTS).")

(defun dir-navigator-remote-clear-cache ()
  "Clear cached SSH config hosts so the next call re-reads `~/.ssh/config'."
  (interactive)
  (setq dir-navigator-remote--cache nil))

(defun dir-navigator-remote--concrete-host-p (token)
  "Return non-nil if SSH Host TOKEN is a concrete alias (no wildcards/negation)."
  (and (stringp token)
       (not (string-empty-p token))
       (not (string-prefix-p "!" token))
       (not (string-match-p "[*?]" token))))

(defun dir-navigator-remote--resolve-include (pattern base-dir)
  "Expand SSH Include PATTERN relative to BASE-DIR into readable file paths."
  (let* ((expanded (cond
                    ((string-prefix-p "~" pattern) (expand-file-name pattern))
                    ((file-name-absolute-p pattern) pattern)
                    (t (expand-file-name pattern base-dir))))
         (matches (ignore-errors (file-expand-wildcards expanded t))))
    (cl-remove-if-not #'file-readable-p (or matches nil))))

(defun dir-navigator-remote--parse-file (file visited table order-cell)
  "Parse SSH config FILE into TABLE, following `Include' with VISITED guard.
ORDER-CELL is a cons cell whose car holds the reversed insertion order list."
  (let ((real (ignore-errors (file-truename file))))
    (when (and real (file-readable-p real) (not (gethash real visited)))
      (puthash real t visited)
      (let ((base-dir (file-name-directory real))
            (active-hosts nil))
        (with-temp-buffer
          (insert-file-contents real)
          (goto-char (point-min))
          (while (not (eobp))
            (let* ((raw (buffer-substring-no-properties
                         (line-beginning-position) (line-end-position)))
                   (no-comment (replace-regexp-in-string "#.*\\'" "" raw))
                   (line (string-trim no-comment)))
              (when (not (string-empty-p line))
                (let* ((parts (split-string line "[ \t=]+" t))
                       (key (downcase (or (car parts) "")))
                       (vals (cdr parts)))
                  (cond
                   ((string= key "include")
                    (dolist (pat vals)
                      (dolist (inc (dir-navigator-remote--resolve-include pat base-dir))
                        (dir-navigator-remote--parse-file inc visited table order-cell))))
                   ((string= key "host")
                    (setq active-hosts nil)
                    (dolist (tok vals)
                      (when (dir-navigator-remote--concrete-host-p tok)
                        (push tok active-hosts)
                        (unless (gethash tok table)
                          (puthash tok
                                   (list :alias tok
                                         :hostname nil
                                         :user nil
                                         :path (format "/ssh:%s:" tok))
                                   table)
                          (push tok (car order-cell))))))
                   ((string= key "hostname")
                    (when (car vals)
                      (dolist (h active-hosts)
                        (when-let* ((entry (gethash h table)))
                          (unless (plist-get entry :hostname)
                            (plist-put entry :hostname (car vals)))))))
                   ((string= key "user")
                    (when (car vals)
                      (dolist (h active-hosts)
                        (when-let* ((entry (gethash h table)))
                          (unless (plist-get entry :user)
                            (plist-put entry :user (car vals)))))))))))
            (forward-line 1)))))))

(defun dir-navigator-remote-ssh-hosts (&optional config-file)
  "Parse CONFIG-FILE (default `dir-navigator-ssh-config-file') for SSH hosts."
  (let ((file (or config-file dir-navigator-ssh-config-file))
        (visited (make-hash-table :test #'equal))
        (table (make-hash-table :test #'equal))
        (order-cell (list nil)))
    (when (and file (file-readable-p file))
      (dir-navigator-remote--parse-file file visited table order-cell))
    (mapcar (lambda (h) (gethash h table)) (nreverse (car order-cell)))))

(defun dir-navigator-remote-cached-ssh-hosts ()
  "Return TTL-cached SSH hosts from `dir-navigator-ssh-config-file'."
  (let ((now (float-time)))
    (if (and dir-navigator-remote--cache
             (> dir-navigator-remote-cache-ttl 0)
             (< (- now (car dir-navigator-remote--cache)) dir-navigator-remote-cache-ttl))
        (cdr dir-navigator-remote--cache)
      (let ((hosts (dir-navigator-remote-ssh-hosts)))
        (setq dir-navigator-remote--cache (cons now hosts))
        hosts))))

(provide 'dir-navigator-remote)
;;; dir-navigator-remote.el ends here
