;;; dir-navigator-test.el --- ERT tests for dir-navigator -*- lexical-binding: t; -*-

;; Author: Tim Lee <hwiorn@gmail.com>
;; URL: https://github.com/hwiorn/emacs-dir-navigator

;;; Commentary:
;; Unit and integration tests covering TSV sync, LWW + tombstone conflict
;; resolution, Emacs bookmark.el integration, zoxide + fallback history,
;; Dired/Eshell commands, and Evil/Emacs UI keymaps.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'bookmark)
(require 'dired)
(require 'eshell)

(add-to-list 'load-path (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))

(require 'dir-navigator-sync)
(require 'dir-navigator-zoxide)
(require 'dir-navigator-os)
(require 'dir-navigator-remote)
(require 'dir-navigator-ui)
(require 'dir-navigator)

(defmacro dir-navigator-test--with-sandbox (&rest body)
  "Run BODY inside an isolated temporary sandbox for TSV, bookmarks, and history."
  (declare (indent 0))
  `(let* ((sandbox (make-temp-file "dir-nav-test-" t))
          (dir-a (expand-file-name "alpha" sandbox))
          (dir-b (expand-file-name "beta space" sandbox))
          (dir-c (expand-file-name "gamma" sandbox))
          (file-x (expand-file-name "notes.txt" sandbox))
          (dir-navigator-bookmarks-file (expand-file-name "bookmarks.tsv" sandbox))
          (dir-navigator-history-file (expand-file-name "history.tsv" sandbox))
          (bookmark-default-file (expand-file-name "emacs-bookmarks" sandbox))
          (bookmark-alist nil)
          (bookmark-save-flag nil)
          (dir-navigator-zoxide-executable nil)
          (dir-navigator-auto-import-os-favorites nil)
          (dir-navigator-auto-import-ssh-config nil))
     (make-directory dir-a t)
     (make-directory dir-b t)
     (make-directory dir-c t)
     (with-temp-file file-x (insert "hello\n"))
     (unwind-protect
         (progn ,@body)
       (delete-directory sandbox t))))

;;; --- Sync & TSV Tests ---

(ert-deftest dir-navigator-test-tsv-roundtrip-and-atomic-write ()
  (dir-navigator-test--with-sandbox
    (let ((entries (list (dir-navigator-sync-make-entry "work" (concat dir-a "/") 1000 'active)
                         (dir-navigator-sync-make-entry "spaced" dir-b 1005 'active)
                         (dir-navigator-sync-make-entry "old" dir-c 990 'deleted))))
      (dir-navigator-sync-write-tsv entries dir-navigator-bookmarks-file)
      ;; No leftover temporary files
      (should-not (directory-files sandbox nil "\\.tmp"))
      (let ((loaded (dir-navigator-sync-read-tsv dir-navigator-bookmarks-file)))
        (should (= (length loaded) 3))
        (let ((work (dir-navigator-sync-find-entry "work" loaded))
              (spaced (dir-navigator-sync-find-entry "spaced" loaded))
              (old (dir-navigator-sync-find-entry "old" loaded)))
          (should (equal (plist-get work :path) (directory-file-name dir-a)))
          (should (= (plist-get work :updated-at) 1000))
          (should (eq (plist-get work :status) 'active))
          (should (equal (plist-get spaced :path) (directory-file-name dir-b)))
          (should (eq (plist-get old :status) 'deleted)))))))

(ert-deftest dir-navigator-test-lww-and-tombstone-precedence ()
  (let* ((local (list (dir-navigator-sync-make-entry "api" "/tmp/old-api" 100 'active)
                      (dir-navigator-sync-make-entry "gone" "/tmp/gone" 200 'active)
                      (dir-navigator-sync-make-entry "tie" "/tmp/tie" 300 'active)))
         (remote (list (dir-navigator-sync-make-entry "api" "/tmp/new-api" 150 'active)
                       (dir-navigator-sync-make-entry "gone" "/tmp/gone" 250 'deleted)
                       (dir-navigator-sync-make-entry "tie" "/tmp/tie" 300 'deleted)
                       (dir-navigator-sync-make-entry "fresh" "/tmp/fresh" 120 'active)))
         (merged (dir-navigator-sync-merge-entries local remote)))
    (should (equal (plist-get (dir-navigator-sync-find-entry "api" merged) :path) "/tmp/new-api"))
    (should (eq (plist-get (dir-navigator-sync-find-entry "gone" merged) :status) 'deleted))
    (should (eq (plist-get (dir-navigator-sync-find-entry "tie" merged) :status) 'deleted))
    (should (equal (plist-get (dir-navigator-sync-find-entry "fresh" merged) :path) "/tmp/fresh"))))

(ert-deftest dir-navigator-test-bookmark-el-bidirectional-sync ()
  (dir-navigator-test--with-sandbox
    ;; Existing Emacs bookmarks: one directory bookmark (no @), one file bookmark
    (setq bookmark-alist
          (list (cons "legacy-dir" (list (cons 'filename (file-name-as-directory dir-a))))
                (cons "some-file" (list (cons 'filename file-x)))))
    ;; Add via dir-navigator -> writes @proj to bookmark-alist & TSV
    (dir-navigator-sync-add "proj" dir-b 1000)
    (should (assoc "@proj" bookmark-alist))
    ;; Sync imports legacy-dir (directory) and ignores some-file (file)
    (let* ((active (dir-navigator-sync-active-bookmarks))
           (names (mapcar (lambda (e) (plist-get e :name)) active)))
      (should (member "proj" names))
      (should (member "legacy-dir" names))
      (should-not (member "some-file" names)))
    ;; Remove @proj -> tombstone in TSV and removed from bookmark-alist
    (dir-navigator-sync-remove "proj" 2000)
    (should-not (assoc "@proj" bookmark-alist))
    ;; Re-syncing must NOT resurrect @proj
    (let* ((active2 (dir-navigator-sync-active-bookmarks))
           (names2 (mapcar (lambda (e) (plist-get e :name)) active2)))
      (should-not (member "proj" names2)))))

(ert-deftest dir-navigator-test-shell-tombstone-removes-emacs-bookmark ()
  (dir-navigator-test--with-sandbox
    (dir-navigator-sync-add "shared" dir-a 1000)
    (should (assoc "@shared" bookmark-alist))
    ;; Simulate shell CLI writing a newer tombstone to bookmarks.tsv
    (dir-navigator-sync-write-tsv
     (list (dir-navigator-sync-make-entry "shared" dir-a 2000 'deleted))
     dir-navigator-bookmarks-file)
    (dir-navigator-sync-all)
    (should-not (assoc "@shared" bookmark-alist))))

;;; --- Zoxide & Fallback History Tests ---

(ert-deftest dir-navigator-test-zoxide-output-parsing ()
  (let* ((sample "  42.5 /Users/tim/work\n   3.0 /Users/tim/my project\n")
         (parsed (dir-navigator-zoxide--parse-query-output sample)))
    (should (= (length parsed) 2))
    (should (= (plist-get (car parsed) :score) 42.5))
    (should (equal (plist-get (car parsed) :path) "/Users/tim/work"))
    (should (equal (plist-get (cadr parsed) :path) "/Users/tim/my project"))))

(ert-deftest dir-navigator-test-zoxide-fallback-history ()
  (dir-navigator-test--with-sandbox
    ;; dir-navigator-zoxide-executable is nil in sandbox -> fallback mode
    (dir-navigator-zoxide-add dir-a 1000)
    (dir-navigator-zoxide-add dir-b 1005)
    (dir-navigator-zoxide-add dir-b 1010)
    (let* ((entries (dir-navigator-zoxide-list))
           (paths (mapcar (lambda (e) (plist-get e :path)) entries)))
      ;; dir-b visited twice more recently -> ranked first
      (should (equal (car paths) (directory-file-name dir-b)))
      (should (member (directory-file-name dir-a) paths)))))

(ert-deftest dir-navigator-test-merged-candidates-dedup ()
  (dir-navigator-test--with-sandbox
    (dir-navigator-sync-add "alpha" dir-a 1000)
    (dir-navigator-zoxide-add dir-a 1010)
    (dir-navigator-zoxide-add dir-c 1020)
    (let* ((cands (dir-navigator-candidates))
           (paths (mapcar (lambda (c) (plist-get c :path)) cands)))
      ;; Bookmark appears first, duplicate path from zoxide is deduplicated
      (should (eq (plist-get (car cands) :source) 'bookmark))
      (should (equal (plist-get (car cands) :label) "@alpha"))
      (should (= (cl-count (directory-file-name dir-a) paths :test #'equal) 1))
      (should (member (directory-file-name dir-c) paths)))))

;;; --- UI, Keymap (Emacs & Evil), Dired, and Eshell Tests ---

(ert-deftest dir-navigator-test-ui-buffer-and-keymaps ()
  (dir-navigator-test--with-sandbox
    (dir-navigator-sync-add "alpha" dir-a 1000)
    (let ((buf (dir-navigator-ui-open dir-a)))
      (unwind-protect
          (with-current-buffer buf
            (should (eq major-mode 'dir-navigator-mode))
            (should (string-match-p "@alpha" (buffer-string)))
            ;; Default Emacs keybindings
            (should (eq (lookup-key dir-navigator-mode-map (kbd "n")) #'dir-navigator-ui-next))
            (should (eq (lookup-key dir-navigator-mode-map (kbd "p")) #'dir-navigator-ui-prev))
            (should (eq (lookup-key dir-navigator-mode-map (kbd "^")) #'dir-navigator-ui-up))
            (should (eq (lookup-key dir-navigator-mode-map (kbd "RET")) #'dir-navigator-ui-select))
            (should (eq (lookup-key dir-navigator-mode-map (kbd "c")) #'dir-navigator-ui-confirm))
            (should (eq (lookup-key dir-navigator-mode-map (kbd "a")) #'dir-navigator-ui-add-bookmark))
            (should (eq (lookup-key dir-navigator-mode-map (kbd "d")) #'dir-navigator-ui-delete-bookmark))
            (should (eq (lookup-key dir-navigator-mode-map (kbd "@")) #'dir-navigator-ui-jump))
            (should (eq (lookup-key dir-navigator-mode-map (kbd "q")) #'dir-navigator-ui-quit)))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest dir-navigator-test-evil-keymap-registration ()
  (let ((recorded-bindings nil)
        (initial-state-set nil))
    (cl-letf (((symbol-function 'evil-set-initial-state)
               (lambda (mode state) (setq initial-state-set (cons mode state))))
              ((symbol-function 'evil-define-key*)
               (lambda (state map &rest bindings)
                 (push (list state map bindings) recorded-bindings))))
      (dir-navigator-ui-setup-evil)
      (should (equal initial-state-set '(dir-navigator-mode . normal)))
      (should recorded-bindings)
      (let ((flat (nth 2 (car recorded-bindings))))
        (should (member "j" flat))
        (should (member "k" flat))
        (should (member "h" flat))
        (should (member "l" flat))
        (should (member "@" flat))
        (should (member "a" flat))
        (should (member "d" flat))
        (should (member "q" flat))))))

(ert-deftest dir-navigator-test-dired-at-and-prefix-add ()
  (dir-navigator-test--with-sandbox
    (let ((dired-buf (dired-noselect dir-a))
          (opened-dir nil))
      (unwind-protect
          (with-current-buffer dired-buf
            ;; C-u @ adds current directory as bookmark
            (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "my-alpha")))
              (dir-navigator-dired-at '(4)))
            (should (dir-navigator-sync-find-entry "my-alpha" (dir-navigator-sync-active-bookmarks)))
            ;; Plain @ jumps to chosen directory
            (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "@my-alpha"))
                      ((symbol-function 'dired) (lambda (d &rest _) (setq opened-dir d))))
              (dir-navigator-dired-at nil)
              (should (equal (directory-file-name opened-dir) (directory-file-name dir-a)))))
        (when (buffer-live-p dired-buf) (kill-buffer dired-buf))))))

(ert-deftest dir-navigator-test-eshell-at-command ()
  (dir-navigator-test--with-sandbox
    (let ((default-directory (file-name-as-directory dir-a))
          (cd-target nil))
      (cl-letf (((symbol-function 'eshell/cd) (lambda (d) (setq cd-target d))))
        (eshell/@ "+" "esh-a")
        (should (dir-navigator-sync-find-entry "esh-a" (dir-navigator-sync-active-bookmarks)))
        (eshell/@ "esh-a")
        (should (equal (directory-file-name cd-target) (directory-file-name dir-a)))
        (eshell/@ "-" "esh-a")
        (should-not (dir-navigator-sync-find-entry "esh-a" (dir-navigator-sync-active-bookmarks)))))))

;;; --- OS File Manager Favorites Tests (Finder, KDE, GTK, Explorer) ---

(ert-deftest dir-navigator-test-os-kde-xbel-parsing ()
  (dir-navigator-test--with-sandbox
    (let ((xbel (expand-file-name "user-places.xbel" sandbox)))
      (with-temp-file xbel
        (insert (format "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<xbel>
  <bookmark href=\"file://%s\">
    <title>Alpha Dir</title>
  </bookmark>
  <bookmark href=\"file://%s\">
    <title>Beta Space</title>
  </bookmark>
  <bookmark href=\"file://%s\">
    <title>Hidden Gamma</title>
    <info><metadata><isHidden>true</isHidden></metadata></info>
  </bookmark>
  <bookmark href=\"trash:/\">
    <title>Trash</title>
  </bookmark>
</xbel>\n"
                        dir-a
                        (replace-regexp-in-string " " "%20" dir-b)
                        dir-c)))
      (let* ((items (dir-navigator-os-kde-favorites xbel))
             (paths (mapcar (lambda (e) (plist-get e :path)) items))
             (names (mapcar (lambda (e) (plist-get e :name)) items)))
        (should (= (length items) 2))
        (should (member (directory-file-name dir-a) paths))
        (should (member (directory-file-name dir-b) paths))
        (should (member "Alpha Dir" names))
        (should (member "Beta Space" names))
        (should-not (member (directory-file-name dir-c) paths))))))

(ert-deftest dir-navigator-test-os-gtk-bookmarks-parsing ()
  (dir-navigator-test--with-sandbox
    (let ((gtk-file (expand-file-name "gtk-bookmarks" sandbox)))
      (with-temp-file gtk-file
        (insert (format "file://%s CustomAlpha\nfile://%s\nsftp://example.com/remote\n"
                        dir-a
                        (replace-regexp-in-string " " "%20" dir-b))))
      (let ((items (dir-navigator-os-gtk-favorites gtk-file)))
        (should (= (length items) 2))
        (should (equal (plist-get (nth 0 items) :name) "CustomAlpha"))
        (should (equal (plist-get (nth 0 items) :path) (directory-file-name dir-a)))
        (should (equal (plist-get (nth 1 items) :name) "beta space"))
        (should (equal (plist-get (nth 1 items) :path) (directory-file-name dir-b)))))))

(ert-deftest dir-navigator-test-os-explorer-output-parsing ()
  (let* ((sample "C:\\Users\\Tim\\Projects\r\nD:\\My Docs\r\n::{679f85cb-0220-4080-b29b-5540cc05aab6}\r\n")
         (wsl-items (dir-navigator-os--parse-explorer-output sample t))
         (win-items (dir-navigator-os--parse-explorer-output sample nil)))
    (should (= (length wsl-items) 2))
    (should (equal (plist-get (nth 0 wsl-items) :path) "/mnt/c/Users/Tim/Projects"))
    (should (equal (plist-get (nth 1 wsl-items) :path) "/mnt/d/My Docs"))
    (should (= (length win-items) 2))
    (should (equal (plist-get (nth 0 win-items) :name) "Projects"))))

(ert-deftest dir-navigator-test-os-finder-mysides-parsing ()
  (dir-navigator-test--with-sandbox
    (let* ((sample (format "Work -> file://%s/\nDocs -> file://%s/\nMissing -> file:///nonexistent-xyz-path/\n"
                           dir-a
                           (replace-regexp-in-string " " "%20" dir-b)))
           (items (dir-navigator-os--parse-mysides-output sample)))
      (should (= (length items) 2))
      (should (equal (plist-get (nth 0 items) :name) "Work"))
      (should (equal (plist-get (nth 0 items) :path) (directory-file-name dir-a)))
      (should (equal (plist-get (nth 1 items) :path) (directory-file-name dir-b))))))

(ert-deftest dir-navigator-test-candidates-merge-os-favorites ()
  (dir-navigator-test--with-sandbox
    (let ((dir-navigator-auto-import-os-favorites t))
      (dir-navigator-sync-add "alpha" dir-a 1000)
      (cl-letf (((symbol-function 'dir-navigator-os-favorites)
                 (lambda ()
                   (list (list :provider 'finder :name "AlphaDup" :path (directory-file-name dir-a))
                         (list :provider 'kde :name "GammaOS" :path (directory-file-name dir-c))))))
        (let* ((cands (dir-navigator-candidates))
               (paths (mapcar (lambda (c) (plist-get c :path)) cands))
               (os-cand (cl-find-if (lambda (c) (eq (plist-get c :source) 'os-favorite)) cands)))
          ;; Explicit @alpha wins over duplicate OS favorite for dir-a
          (should (= (cl-count (directory-file-name dir-a) paths :test #'equal) 1))
          (should (eq (plist-get (car cands) :source) 'bookmark))
          ;; Non-duplicate OS favorite appears with os-favorite source
          (should os-cand)
          (should (equal (plist-get os-cand :path) (directory-file-name dir-c)))
          (should (equal (plist-get os-cand :label) "@kde:GammaOS")))))))

;;; --- Regression & Hardening Tests (14-item audit) ---

(ert-deftest dir-navigator-test-sanitize-tab-and-newline-in-name ()
  (dir-navigator-test--with-sandbox
    (dir-navigator-sync-add "bad\tname\nline" dir-a 1000)
    (let ((loaded (dir-navigator-sync-read-tsv dir-navigator-bookmarks-file)))
      (should (= (length loaded) 1))
      (should (equal (plist-get (car loaded) :name) "bad name line")))))

(ert-deftest dir-navigator-test-bookmark-delete-writes-tombstone ()
  (dir-navigator-test--with-sandbox
    (dir-navigator-sync-add "emdel" dir-a 1000)
    (should (assoc "@emdel" bookmark-alist))
    (dir-navigator-sync--on-bookmark-delete "@emdel")
    (let ((entry (dir-navigator-sync-find-entry "emdel" (dir-navigator-sync-read-tsv))))
      (should entry)
      (should (eq (plist-get entry :status) 'deleted)))))

(ert-deftest dir-navigator-test-prune-missing-directories ()
  (dir-navigator-test--with-sandbox
    (let ((ephemeral (expand-file-name "temp-gone" sandbox)))
      (make-directory ephemeral t)
      (dir-navigator-sync-add "keep" dir-a 1000)
      (dir-navigator-sync-add "gone" ephemeral 1000)
      (delete-directory ephemeral t)
      (let ((pruned (dir-navigator-sync-prune 2000)))
        (should (equal pruned '("gone")))
        (should (dir-navigator-sync-find-entry "keep" (dir-navigator-sync-active-bookmarks)))
        (should-not (dir-navigator-sync-find-entry "gone" (dir-navigator-sync-active-bookmarks)))))))

(ert-deftest dir-navigator-test-os-favorites-cache-and-clear ()
  (let ((calls 0)
        (dir-navigator-os-cache-ttl 60))
    (dir-navigator-os-clear-cache)
    (cl-letf (((symbol-function 'dir-navigator-os--collect-favorites)
               (lambda ()
                 (setq calls (1+ calls))
                 (list (list :provider 'finder :name "Cached" :path "/tmp")))))
      (should (= (length (dir-navigator-os-favorites)) 1))
      (should (= (length (dir-navigator-os-favorites)) 1))
      (should (= calls 1))
      (dir-navigator-os-clear-cache)
      (should (= (length (dir-navigator-os-favorites)) 1))
      (should (= calls 2)))))

(ert-deftest dir-navigator-test-tui-browse-subdir-and-confirm ()
  (dir-navigator-test--with-sandbox
    (let* ((sub (expand-file-name "child" dir-a))
           (out-file (expand-file-name "tui-out.txt" sandbox))
           (killed nil))
      (make-directory sub t)
      (let ((buf (dir-navigator-ui-open dir-a out-file)))
        (unwind-protect
            (with-current-buffer buf
              (cl-letf (((symbol-function 'kill-emacs) (lambda (&rest _) (setq killed t))))
                ;; Selecting subdirectory navigates into it instead of exiting TUI
                (goto-char (point-min))
                (search-forward "child/")
                (beginning-of-line)
                (dir-navigator-ui-select)
                (should-not killed)
                (should (equal dir-navigator-ui--current-dir (directory-file-name sub)))
                ;; Confirming ('c') writes path and finishes TUI
                (dir-navigator-ui-confirm)
                (should killed)
                (should (equal (string-trim (with-temp-buffer
                                              (insert-file-contents out-file)
                                              (buffer-string)))
                               (directory-file-name sub)))))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest dir-navigator-test-eshell-dn-alias ()
  (dir-navigator-test--with-sandbox
    (let ((default-directory (file-name-as-directory dir-a))
          (cd-target nil))
      (cl-letf (((symbol-function 'eshell/cd) (lambda (d) (setq cd-target d))))
        (eshell/dn "+" "dn-a")
        (eshell/dn "dn-a")
        (should (equal (directory-file-name cd-target) (directory-file-name dir-a)))))))

;;; --- 2nd Audit Regression Tests ---

(ert-deftest dir-navigator-test-bookmark-set-advice-uses-second-arg ()
  (dir-navigator-test--with-sandbox
    (setq bookmark-alist
          (list (cons "saved-dir" (list (cons 'filename (file-name-as-directory dir-a))))))
    ;; Emacs bookmark-set-internal signature: (prompt name overwrite-or-push)
    (dir-navigator-sync--on-bookmark-set "Set bookmark: " "saved-dir" nil)
    (let ((entry (dir-navigator-sync-find-entry "saved-dir" (dir-navigator-sync-read-tsv))))
      (should entry)
      (should (equal (plist-get entry :path) (directory-file-name dir-a)))
      (should (> (plist-get entry :updated-at) 0)))))

(ert-deftest dir-navigator-test-delete-non-prefixed-dir-bookmark-tombstone ()
  (dir-navigator-test--with-sandbox
    (setq bookmark-alist
          (list (cons "legacy-dir" (list (cons 'filename (file-name-as-directory dir-a))))))
    (dir-navigator-sync-all)
    (should (dir-navigator-sync-find-entry "legacy-dir" (dir-navigator-sync-active-bookmarks)))
    ;; Delete the non-prefixed directory bookmark in Emacs
    (setq bookmark-alist (assoc-delete-all "legacy-dir" bookmark-alist))
    (dir-navigator-sync--on-bookmark-delete "legacy-dir")
    (let ((entry (dir-navigator-sync-find-entry "legacy-dir" (dir-navigator-sync-read-tsv))))
      (should entry)
      (should (eq (plist-get entry :status) 'deleted)))
    ;; Re-sync must not resurrect @legacy-dir
    (dir-navigator-sync-all)
    (should-not (assoc "@legacy-dir" bookmark-alist))))

(ert-deftest dir-navigator-test-tui-uses-unique-buffer-per-session ()
  (dir-navigator-test--with-sandbox
    (let* ((out1 (expand-file-name "out1.txt" sandbox))
           (out2 (expand-file-name "out2.txt" sandbox))
           (buf1 (dir-navigator-ui-open dir-a out1))
           (buf2 (dir-navigator-ui-open dir-b out2)))
      (unwind-protect
          (progn
            (should-not (eq buf1 buf2))
            (should (equal (buffer-local-value 'dir-navigator-ui--tui-output-file buf1) out1))
            (should (equal (buffer-local-value 'dir-navigator-ui--tui-output-file buf2) out2)))
        (when (buffer-live-p buf1) (kill-buffer buf1))
        (when (buffer-live-p buf2) (kill-buffer buf2))))))

(ert-deftest dir-navigator-test-root-default-bookmark-name ()
  (should (equal (dir-navigator--default-bookmark-name "/") "root"))
  (should (equal (dir-navigator--default-bookmark-name "/tmp/demo") "demo")))

(ert-deftest dir-navigator-test-windows-file-url-decode ()
  (should (equal (dir-navigator-os--decode-file-url "file:///C:/Users/Tim") "C:/Users/Tim"))
  (should (equal (dir-navigator-os--decode-file-url "file:///D:/My%20Docs") "D:/My Docs")))

(ert-deftest dir-navigator-test-eshell-at-multiword-bookmark-name ()
  (dir-navigator-test--with-sandbox
    (let ((default-directory (file-name-as-directory dir-a)))
      (eshell/@ "+" "my" "cool" "dir")
      (should (dir-navigator-sync-find-entry "my cool dir" (dir-navigator-sync-active-bookmarks)))
      (eshell/@ "-" "my" "cool" "dir")
      (should-not (dir-navigator-sync-find-entry "my cool dir" (dir-navigator-sync-active-bookmarks)))
      ;; Compact form: @ +compact / @ -compact
      (eshell/@ "+compact")
      (should (dir-navigator-sync-find-entry "compact" (dir-navigator-sync-active-bookmarks)))
      (eshell/@ "-compact")
      (should-not (dir-navigator-sync-find-entry "compact" (dir-navigator-sync-active-bookmarks))))))

;;; --- 3rd Audit Edge-Case Tests ---

(ert-deftest dir-navigator-test-multiple-aliases-same-directory ()
  (dir-navigator-test--with-sandbox
    (dir-navigator-sync-add "work" dir-a 1000)
    (dir-navigator-sync-add "api" dir-a 1001)
    (dir-navigator-zoxide-add dir-a 1002)
    (let* ((cands (dir-navigator-candidates))
           (labels (mapcar (lambda (c) (plist-get c :label)) cands)))
      (should (member "@work" labels))
      (should (member "@api" labels))
      ;; Zoxide duplicate for dir-a is still suppressed
      (should (= (length cands) 2)))))

(ert-deftest dir-navigator-test-reject-bare-at-and-empty-remove ()
  (dir-navigator-test--with-sandbox
    (should-error (dir-navigator-add-bookmark dir-a "@") :type 'user-error)
    (should-error (dir-navigator-remove-bookmark) :type 'user-error)
    (should (null (dir-navigator-sync-read-tsv)))))

;;; --- Remote / SSH Config & TRAMP Bookmark Tests ---

(ert-deftest dir-navigator-test-ssh-config-parsing-and-include ()
  (dir-navigator-test--with-sandbox
    (let* ((ssh-dir (expand-file-name ".ssh" sandbox))
           (conf-dir (expand-file-name "conf.d" ssh-dir))
           (main-cfg (expand-file-name "config" ssh-dir))
           (sub-cfg (expand-file-name "extra.conf" conf-dir)))
      (make-directory conf-dir t)
      (with-temp-file sub-cfg
        (insert "Host staging-db\n  HostName 10.0.0.22\n  User deploy\n"))
      (with-temp-file main-cfg
        (insert (concat
                 "# Comment line\n"
                 "Include conf.d/*.conf\n"
                 "Host * *.internal !bastion\n"
                 "  ServerAliveInterval 60\n"
                 "Host prod-api prod-web\n"
                 "  HostName 10.0.0.10\n"
                 "  User ubuntu\n")))
      (let* ((hosts (dir-navigator-remote-ssh-hosts main-cfg))
             (aliases (mapcar (lambda (h) (plist-get h :alias)) hosts))
             (prod (cl-find-if (lambda (h) (equal (plist-get h :alias) "prod-api")) hosts)))
        (should (member "staging-db" aliases))
        (should (member "prod-api" aliases))
        (should (member "prod-web" aliases))
        (should-not (member "*" aliases))
        (should-not (member "*.internal" aliases))
        (should-not (member "!bastion" aliases))
        (should (equal (plist-get prod :path) "/ssh:prod-api:"))
        (should (equal (plist-get prod :hostname) "10.0.0.10"))
        (should (equal (plist-get prod :user) "ubuntu"))))))

(ert-deftest dir-navigator-test-tramp-remote-bookmark-sync-and-no-prune ()
  (dir-navigator-test--with-sandbox
    (setq bookmark-alist
          (list (cons "prod-logs" (list (cons 'filename "/ssh:prod-api:/var/log/nginx/")))))
    ;; Ensure sync does not crash or require live network, and preserves TRAMP path
    (let* ((active (dir-navigator-sync-active-bookmarks))
           (entry (dir-navigator-sync-find-entry "prod-logs" active)))
      (should entry)
      (should (equal (plist-get entry :path) "/ssh:prod-api:/var/log/nginx"))
      ;; Local prune must NEVER delete remote TRAMP bookmarks
      (should (null (dir-navigator-sync-prune 2000)))
      (should (dir-navigator-sync-find-entry "prod-logs" (dir-navigator-sync-active-bookmarks))))))

(ert-deftest dir-navigator-test-candidates-and-jump-ssh-remote ()
  (dir-navigator-test--with-sandbox
    (let* ((ssh-dir (expand-file-name ".ssh" sandbox))
           (main-cfg (expand-file-name "config" ssh-dir))
           (dir-navigator-auto-import-ssh-config t)
           (dir-navigator-ssh-config-file main-cfg)
           (opened nil)
           (eshell-cd-target nil))
      (make-directory ssh-dir t)
      (with-temp-file main-cfg
        (insert "Host mybox\n  HostName 192.168.1.50\n"))
      (dir-navigator-remote-clear-cache)
      (let* ((cands (dir-navigator-candidates))
             (ssh-cand (cl-find-if (lambda (c) (eq (plist-get c :source) 'ssh)) cands)))
        (should ssh-cand)
        (should (equal (plist-get ssh-cand :label) "@ssh:mybox"))
        (should (equal (plist-get ssh-cand :path) "/ssh:mybox:"))
        (cl-letf (((symbol-function 'dired) (lambda (d &rest _) (setq opened d)))
                  ((symbol-function 'eshell/cd) (lambda (d) (setq eshell-cd-target d))))
          (dir-navigator-jump "ssh:mybox")
          (should (equal opened "/ssh:mybox:"))
          (eshell/@ "ssh:mybox")
          (should (equal eshell-cd-target "/ssh:mybox:")))))))

;;; --- Bookmark+ Compatibility Tests ---

(ert-deftest dir-navigator-test-bookmark-plus-metadata-preserved-and-no-file-ignored ()
  (dir-navigator-test--with-sandbox
    ;; Existing Bookmark+ record with tags, annotation, visits + a virtual no-file bookmark
    (setq bookmark-alist
          (list (cons "@bmkp-proj"
                      (list (cons 'filename (file-name-as-directory dir-a))
                            (cons 'tags '("work" "emacs"))
                            (cons 'annotation "important dir")
                            (cons 'visits 12)))
                (cons "bmkp-virtual"
                      (list (cons 'filename "   - no file -")
                            (cons 'tags '("virtual"))))))
    ;; Update @bmkp-proj path from shell/sync -> must preserve tags, annotation, visits!
    (dir-navigator-sync-add "bmkp-proj" dir-b 2000)
    (let* ((bm (assoc "@bmkp-proj" bookmark-alist))
           (rec (cdr bm)))
      (should bm)
      (should (equal (cdr (assq 'filename rec)) (file-name-as-directory dir-b)))
      (should (equal (cdr (assq 'tags rec)) '("work" "emacs")))
      (should (equal (cdr (assq 'annotation rec)) "important dir"))
      (should (equal (cdr (assq 'visits rec)) 12)))
    ;; Virtual Bookmark+ "   - no file -" entry must never be imported
    (let ((active (dir-navigator-sync-active-bookmarks)))
      (should-not (dir-navigator-sync-find-entry "bmkp-virtual" active)))))

(provide 'dir-navigator-test)
;;; dir-navigator-test.el ends here
