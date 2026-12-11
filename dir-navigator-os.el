;;; dir-navigator-os.el --- OS file manager favorites integration -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Tim Lee
;; Author: Tim Lee <hwiorn@gmail.com>
;; URL: https://github.com/hwiorn/emacs-dir-navigator
;; Package-Requires: ((emacs "29.1"))
;; Keywords: files, convenience, tools

;;; Commentary:
;; Read-only automatic import of directory favorites from OS file managers:
;; - macOS Finder (FavoriteItems.sfl4/.sfl3/.sfl2, `mysides', or standard folders)
;; - KDE Dolphin / Plasma (`~/.local/share/user-places.xbel')
;; - GNOME / GTK (`~/.config/gtk-3.0/bookmarks')
;; - Windows Explorer Quick Access (native Windows & WSL via PowerShell)

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-util)
(require 'xml)
(require 'dir-navigator-sync)

(defcustom dir-navigator-auto-import-os-favorites t
  "When non-nil, automatically include OS file manager favorites in candidates."
  :type 'boolean
  :group 'dir-navigator)

(defcustom dir-navigator-os-cache-ttl 30
  "Seconds to cache detected OS file manager favorites before re-querying."
  :type 'integer
  :group 'dir-navigator)

(defvar dir-navigator-os--cache nil
  "Cached OS favorites cons cell (TIMESTAMP . ITEMS).")

(defun dir-navigator-os-clear-cache ()
  "Clear cached OS file manager favorites so the next call refreshes them."
  (interactive)
  (setq dir-navigator-os--cache nil))

(defun dir-navigator-os--decode-file-url (url)
  "Decode a `file://' URL into a normalized local directory path, or nil."
  (when (and (stringp url) (string-prefix-p "file://" url))
    (let* ((raw (substring url (length "file://")))
           (raw (if (string-prefix-p "localhost/" raw)
                    (substring raw (length "localhost"))
                  raw))
           (decoded (decode-coding-string (url-unhex-string raw) 'utf-8)))
      (when (not (string-empty-p decoded))
        (if (string-match "\\`/\\([A-Za-z]:/.*\\)\\'" decoded)
            (directory-file-name (match-string 1 decoded))
          (dir-navigator-sync-normalize-path decoded))))))

(defun dir-navigator-os--make-item (provider name path)
  "Create an OS favorite plist for PROVIDER, NAME, and PATH."
  (list :provider provider
        :name (if (and (stringp name) (not (string-empty-p (string-trim name))))
                  (string-trim name)
                (file-name-nondirectory (directory-file-name path)))
        :path (dir-navigator-sync-normalize-path path)))

;;; --- KDE Dolphin / Plasma (user-places.xbel) ---

(defun dir-navigator-os--xbel-hidden-p (node)
  "Return non-nil if XBEL bookmark NODE has `<isHidden>true</isHidden>'."
  (let ((found nil))
    (cl-labels ((walk (el)
                  (when (listp el)
                    (if (and (eq (car el) 'isHidden)
                             (equal (string-trim (or (car (xml-node-children el)) ""))
                                    "true"))
                        (setq found t)
                      (dolist (child (xml-node-children el))
                        (walk child))))))
      (walk node))
    found))

(defun dir-navigator-os-kde-favorites (&optional xbel-file)
  "Parse KDE `user-places.xbel' at XBEL-FILE and return visible directory items."
  (let ((file (or xbel-file
                  (expand-file-name
                   "user-places.xbel"
                   (or (getenv "XDG_DATA_HOME")
                       (expand-file-name "~/.local/share")))))
        (items nil))
    (when (file-readable-p file)
      (condition-case nil
          (let ((root (car (xml-parse-file file))))
            (dolist (bm (xml-get-children root 'bookmark))
              (unless (dir-navigator-os--xbel-hidden-p bm)
                (let* ((href (xml-get-attribute-or-nil bm 'href))
                       (path (dir-navigator-os--decode-file-url href))
                       (title-node (car (xml-get-children bm 'title)))
                       (title (when title-node
                                (car (xml-node-children title-node)))))
                  (when (and path (file-directory-p path))
                    (push (dir-navigator-os--make-item 'kde title path) items))))))
        (error nil)))
    (nreverse items)))

;;; --- GNOME / GTK (gtk-3.0/bookmarks) ---

(defun dir-navigator-os-gtk-favorites (&optional bookmarks-file)
  "Parse GTK `bookmarks' at BOOKMARKS-FILE and return directory items."
  (let* ((xdg-cfg (or (getenv "XDG_CONFIG_HOME")
                      (expand-file-name "~/.config")))
         (file (or bookmarks-file
                   (let ((gtk3 (expand-file-name "gtk-3.0/bookmarks" xdg-cfg))
                         (legacy (expand-file-name "~/.gtk-bookmarks")))
                     (if (file-readable-p gtk3) gtk3 legacy))))
         (items nil))
    (when (and file (file-readable-p file))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (while (not (eobp))
          (let ((line (string-trim
                       (buffer-substring-no-properties
                        (line-beginning-position) (line-end-position)))))
            (when (and (not (string-empty-p line))
                       (string-prefix-p "file://" line))
              (let* ((space-pos (string-match "[ \t]+" line))
                     (url (if space-pos (substring line 0 space-pos) line))
                     (alias (when space-pos
                              (string-trim (substring line (match-end 0)))))
                     (path (dir-navigator-os--decode-file-url url)))
                (when (and path (file-directory-p path))
                  (push (dir-navigator-os--make-item 'gtk alias path) items)))))
          (forward-line 1))))
    (nreverse items)))

;;; --- macOS Finder ---

(defun dir-navigator-os--parse-mysides-output (output)
  "Parse `mysides list' OUTPUT into Finder favorite items."
  (let ((items nil))
    (dolist (line (split-string (or output "") "\n" t))
      (when (string-match "\\`\\(.+?\\)[ \t]+->[ \t]+\\(file://.+\\)\\'" line)
        (let* ((name (string-trim (match-string 1 line)))
               (url (string-trim (match-string 2 line)))
               (path (dir-navigator-os--decode-file-url url)))
          (when (and path (file-directory-p path))
            (push (dir-navigator-os--make-item 'finder name path) items)))))
    (nreverse items)))

(defun dir-navigator-os--finder-sfl-paths ()
  "Extract directory paths from readable macOS Finder FavoriteItems `.sfl*' files."
  (let* ((base (expand-file-name
                "Library/Application Support/com.apple.sharedfilelist"
                "~"))
         (candidates (mapcar (lambda (ext)
                               (expand-file-name
                                (concat "com.apple.LSSharedFileList.FavoriteItems." ext)
                                base))
                             '("sfl4" "sfl3" "sfl2")))
         (sfl (cl-find-if #'file-readable-p candidates))
         (py (executable-find "python3"))
         (items nil))
    (when (and sfl py)
      (condition-case nil
          (with-temp-buffer
            (let* ((script
                    (concat
                     "import os, plistlib, re, sys\n"
                     "data = plistlib.load(open(sys.argv[1], 'rb'))\n"
                     "objs = data.get('$objects', [])\n"
                     "seen = set()\n"
                     "for o in objs:\n"
                     "  if isinstance(o, bytes):\n"
                     "    for m in re.findall(rb'(?:/[^\\x00-\\x1f/]+)+', o):\n"
                     "      try:\n"
                     "        p = m.decode('utf-8')\n"
                     "      except UnicodeDecodeError:\n"
                     "        continue\n"
                     "      if p.startswith(('/Users/', '/Volumes/', '/Applications')) and os.path.isdir(p) and p not in seen:\n"
                     "        seen.add(p)\n"
                     "        print(p)\n"))
                   (code (call-process py nil t nil "-c" script sfl)))
              (when (zerop code)
                (dolist (line (split-string (buffer-string) "\n" t))
                  (when (file-directory-p line)
                    (push (dir-navigator-os--make-item 'finder nil line) items))))))
        (error nil)))
    (nreverse items)))

(defun dir-navigator-os-finder-favorites ()
  "Return macOS Finder sidebar favorites (mysides, .sfl*, or standard folders)."
  (let ((items nil))
    (when-let* ((mysides (executable-find "mysides")))
      (condition-case nil
          (with-temp-buffer
            (when (zerop (call-process mysides nil t nil "list"))
              (setq items (dir-navigator-os--parse-mysides-output (buffer-string)))))
        (error nil)))
    (unless items
      (setq items (dir-navigator-os--finder-sfl-paths)))
    (unless items
      (dolist (rel '("Desktop" "Documents" "Downloads" "Applications"
                     "Movies" "Music" "Pictures"
                     "Library/Mobile Documents/com~apple~CloudDocs"))
        (let ((dir (expand-file-name rel "~")))
          (when (file-directory-p dir)
            (let ((label (if (string-suffix-p "CloudDocs" rel) "iCloud Drive" rel)))
              (push (dir-navigator-os--make-item 'finder label dir) items)))))
      (setq items (nreverse items)))
    items))

;;; --- Windows Explorer (Native & WSL) ---

(defun dir-navigator-os--wsl-p ()
  "Return non-nil when running inside Windows Subsystem for Linux."
  (and (eq system-type 'gnu/linux)
       (file-readable-p "/proc/version")
       (with-temp-buffer
         (insert-file-contents "/proc/version")
         (string-match-p "microsoft\\|wsl" (downcase (buffer-string))))))

(defun dir-navigator-os--win-to-wsl-path (win-path)
  "Convert Windows path WIN-PATH (e.g. `C:\\Users\\Tim') to `/mnt/c/Users/Tim'."
  (when (string-match "\\`\\([A-Za-z]\\):[\\\\/]\\(.*\\)\\'" win-path)
    (let ((drive (downcase (match-string 1 win-path)))
          (rest (replace-regexp-in-string "\\\\" "/" (match-string 2 win-path))))
      (dir-navigator-sync-normalize-path (format "/mnt/%s/%s" drive rest)))))

(defun dir-navigator-os--parse-explorer-output (output wsl-p)
  "Parse PowerShell Quick Access OUTPUT into Explorer favorite items.
When WSL-P is non-nil, convert drive paths to `/mnt/<drive>/...'."
  (let ((items nil))
    (dolist (raw (split-string (or output "") "[\r\n]+" t))
      (let ((line (string-trim raw)))
        (when (string-match-p "\\`[A-Za-z]:[\\\\/]" line)
          (let* ((norm (if wsl-p
                           (dir-navigator-os--win-to-wsl-path line)
                         (replace-regexp-in-string "\\\\" "/" line)))
                 (name (file-name-nondirectory (directory-file-name norm))))
            (push (list :provider 'explorer :name name :path norm) items)))))
    (nreverse items)))

(defun dir-navigator-os-explorer-favorites ()
  "Query Windows Explorer Quick Access favorites on Windows or WSL."
  (let* ((wsl-p (dir-navigator-os--wsl-p))
         (ps (or (executable-find "powershell.exe")
                 (and (eq system-type 'windows-nt) (executable-find "pwsh")))))
    (when (and ps (or (eq system-type 'windows-nt) wsl-p))
      (condition-case nil
          (with-temp-buffer
            (let* ((cmd "(New-Object -ComObject Shell.Application).Namespace('shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}').Items() | ForEach-Object { $_.Path }")
                   (code (call-process ps nil t nil "-NoProfile" "-NonInteractive" "-Command" cmd)))
              (when (zerop code)
                (cl-remove-if-not
                 (lambda (it) (file-directory-p (plist-get it :path)))
                 (dir-navigator-os--parse-explorer-output (buffer-string) wsl-p)))))
        (error nil)))))

;;; --- Unified Entry Point ---

(defun dir-navigator-os--collect-favorites ()
  "Collect deduplicated directory favorites from detected OS file managers."
  (let ((raw nil)
        (seen (make-hash-table :test #'equal))
        (result nil))
    (cond
     ((eq system-type 'darwin)
      (setq raw (append raw (dir-navigator-os-finder-favorites))))
     ((eq system-type 'windows-nt)
      (setq raw (append raw (dir-navigator-os-explorer-favorites))))
     (t
      (setq raw (append raw
                        (dir-navigator-os-kde-favorites)
                        (dir-navigator-os-gtk-favorites)))
      (when (dir-navigator-os--wsl-p)
        (setq raw (append raw (dir-navigator-os-explorer-favorites))))))
    (dolist (it raw)
      (let ((path (plist-get it :path)))
        (unless (gethash path seen)
          (puthash path t seen)
          (push it result))))
    (nreverse result)))

(defun dir-navigator-os-favorites ()
  "Return cached deduplicated directory favorites from OS file managers."
  (let ((now (float-time)))
    (if (and dir-navigator-os--cache
             (> dir-navigator-os-cache-ttl 0)
             (< (- now (car dir-navigator-os--cache)) dir-navigator-os-cache-ttl))
        (cdr dir-navigator-os--cache)
      (let ((items (dir-navigator-os--collect-favorites)))
        (setq dir-navigator-os--cache (cons now items))
        items))))

(provide 'dir-navigator-os)
;;; dir-navigator-os.el ends here
