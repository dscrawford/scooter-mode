;;; scooter-version.el --- Server, bridge and package versions  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Each server's release, from its /version.json, and `scooter-about'.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'scooter-server)
(require 'scooter-http)

(autoload 'scooter-auth-headers "scooter-auth")
(autoload 'scooter-install-path "scooter-install")
(defvar scooter-auth-quiet)
(defvar scooter-acp-command)

(defconst scooter-version-package "0.1.0"
  "This package's version, as in scooter.el's Version header.")

(defconst scooter-version-synced "1.6.0"
  "The Scooter release scooter-mode was last synced against.")

(defconst scooter-version-synced-commit "2469e131067c93e9ae2c5cd5498d451f9d9d202c"
  "The chadac-me/scooter main commit scooter-mode was last synced against.
It is past `scooter-version-synced': one-shot conversations (#1600) and
/version.json (#1601) landed after that release.")

(defconst scooter-version-repo "https://github.com/chadac-me/scooter"
  "Scooter's source repository.")

(defconst scooter-version-changelog (concat scooter-version-repo "/blob/main/CHANGELOG.md")
  "What changed in each Scooter release.")

(defconst scooter-version-features
  '(("\\`\\(?:/conversations/[^/]+\\)?/contrib-api/kanban/" "The kanban board" contrib "kanban")
    ("\\`/contrib-api/apikeys/" "Managing API keys" contrib "apikeys")
    ("\\`/contrib-api/github/" "Linking GitHub accounts" contrib "github")
    ("\\`/contrib-api/gitlab/" "Linking GitLab accounts" contrib "gitlab")
    ("\\`\\(?:/conversations/[^/]+\\)?/contrib-api/mcpservers/" "Managing MCP servers" contrib "mcpservers")
    ("\\`/\\(?:roles\\|users\\)\\(?:[/?]\\|\\'\\)" "The Admin Area" release "1.6.0"))
  "Routes that may be missing, as (REGEXP FEATURE KIND PROVIDER).
KIND `contrib' names the contrib PROVIDER that serves the route;
`release' names the Scooter release PROVIDER that added it.")

(defvar scooter-version--cache (make-hash-table :test #'eq)
  "Each server's release, or `unknown', by server symbol.")

(defvar scooter-version--warned nil
  "Servers already warned about this session.")

(defun scooter-version--fetch (server)
  "Read SERVER's release from /version.json without prompting, or nil."
  (unless (or (scooter-server-get server :self) (scooter-server-api-key-p server))
    (condition-case nil
        (pcase-let ((`(,status ,ctype ,text)
                     (let ((scooter-auth-quiet t))
                       (scooter-http-curl "GET" (scooter-server-url server "/version.json")
                                          :headers (scooter-auth-headers server)))))
          (and (= status 200)
               (string-prefix-p "application/json" ctype)
               (let ((v (alist-get 'version (scooter-http-parse text))))
                 (and (stringp v) (ignore-errors (version-to-list v)) v))))
      (error nil))))

(defun scooter-server-version (server &optional refresh)
  "Return SERVER's Scooter release, or nil when it doesn't say.
Reads it once a session (again with REFRESH) and warns when it is far
ahead of `scooter-version-synced'."
  (let* ((name (scooter-server--name server))
         (cached (gethash name scooter-version--cache)))
    (if (and cached (not refresh))
        (and (stringp cached) cached)
      (let ((v (scooter-version--fetch name)))
        (puthash name (or v 'unknown) scooter-version--cache)
        (when v (scooter-version-check name v))
        v))))

(defun scooter-server-version-cached (server)
  "Return SERVER's last known release without a request, or nil."
  (let ((v (gethash (scooter-server--name server) scooter-version--cache)))
    (and (stringp v) v)))

(defun scooter-version-label (server)
  "Return \"  vX.Y.Z\" for SERVER's cached release, or \"\"."
  (if-let* ((v (scooter-server-version-cached server))) (concat "  v" v) ""))

(defun scooter-version-ahead-p (version &optional synced)
  "Non-nil when VERSION is two or more minor releases, or a major, past SYNCED.
SYNCED defaults to `scooter-version-synced'.  Patch releases never count."
  (let ((v (ignore-errors (version-to-list version)))
        (s (version-to-list (or synced scooter-version-synced))))
    (and v
         (or (> (car v) (car s))
             (and (= (car v) (car s))
                  (>= (- (or (nth 1 v) 0) (or (nth 1 s) 0)) 2))))))

(defun scooter-version-check (server version)
  "Warn, once a session per SERVER, when its VERSION is far ahead."
  (when (and (scooter-version-ahead-p version)
             (not (memq server scooter-version--warned)))
    (push server scooter-version--warned)
    (display-warning
     'scooter
     (format "Server %s runs Scooter %s, but scooter-mode was synced against %s, so newer features may be missing here.  What changed: %s"
             server version scooter-version-synced scooter-version-changelog))))

(defun scooter-version-tag-url (version)
  "Return the source tree of Scooter release VERSION."
  (format "%s/tree/v%s" scooter-version-repo version))

;;;; Missing routes

(defun scooter-version-missing (server path)
  "Return why SERVER lacks PATH, naming what provides it, or nil."
  (when-let* ((row (seq-find (lambda (r) (string-match-p (car r) path)) scooter-version-features)))
    (pcase-let ((`(,_ ,feature ,kind ,provider) row))
      (if (eq kind 'contrib)
          (format "%s needs the `%s' contrib, which %s doesn't enable" feature provider server)
        (let ((have (scooter-server-version-cached server)))
          (format "%s needs Scooter %s or newer; %s runs %s" feature provider server
                  (if have (concat "v" have) "an older release")))))))

(defun scooter-version-404-p (err)
  "Non-nil when ERR, a `scooter-http-error', is a 404."
  (string-match-p ": 404 " (error-message-string err)))

;;;; About

(defun scooter-version-bridge ()
  "Return what `scooter version' prints, or nil when the bridge isn't found."
  (let ((program (if (boundp 'scooter-acp-command) (car scooter-acp-command) "scooter")))
    (when-let* ((path (or (executable-find program)
                          (let ((p (scooter-install-path)))
                            (and (file-executable-p p) p)))))
      (ignore-errors
        (with-temp-buffer
          (and (eql (call-process path nil t nil "version") 0)
               (string-trim (buffer-string))))))))

(defun scooter-about--insert-link (url)
  "Insert URL as a button that browses it."
  (insert-text-button url 'action (lambda (_) (browse-url url)) 'follow-link t 'help-echo "Open in a browser"))

(defun scooter-about--insert (servers bridge)
  "Insert the about report for SERVERS, with BRIDGE the bridge's version."
  (insert (propertize "Scooter versions" 'face 'bold) "\n\n")
  (insert (format "  scooter-mode  %s (synced against Scooter %s, main "
                  scooter-version-package scooter-version-synced))
  (let ((url (concat scooter-version-repo "/commit/" scooter-version-synced-commit)))
    (insert-text-button (substring scooter-version-synced-commit 0 7)
                        'action (lambda (_) (browse-url url))
                        'follow-link t 'help-echo url))
  (insert ")\n")
  (insert (format "  bridge        %s\n" (or bridge "not installed")))
  (insert "  changelog     ")
  (scooter-about--insert-link scooter-version-changelog)
  (insert "\n\n" (propertize "Servers" 'face 'bold) "\n\n")
  (if (null servers)
      (insert "  None configured; see `scooter-servers'.\n")
    (let ((width (apply #'max (mapcar (lambda (s) (length (symbol-name s))) servers))))
      (dolist (server servers)
        (let ((v (scooter-server-version-cached server)))
          (insert "  " (string-pad (symbol-name server) width) "  ")
          (cond
           (v (insert "v" v (if (scooter-version-ahead-p v) "  (newer than scooter-mode knows)" "") "  ")
              (scooter-about--insert-link (scooter-version-tag-url v)))
           ((scooter-server-get server :self) (insert "this sandbox's server"))
           ((scooter-server-api-key-p server) (insert "unknown (an API key can't read /version.json)"))
           (t (insert "unknown (unreachable, or older than /version.json's version)")))
          (insert "\n"))))))

(defvar-keymap scooter-about-mode-map
  :doc "Keys in `scooter-about-mode'."
  :parent special-mode-map
  "g" #'scooter-about-refresh)

(define-derived-mode scooter-about-mode special-mode "Scooter-About"
  "The Emacs package, bridge and server versions.")

(defun scooter-about-refresh ()
  "Read every server's version again and redraw."
  (interactive)
  (let ((servers (scooter-server-names))
        (inhibit-read-only t))
    (dolist (s servers) (scooter-server-version s t))
    (erase-buffer)
    (scooter-about--insert servers (scooter-version-bridge))
    (goto-char (point-min))))

;;;###autoload
(defun scooter-about ()
  "Show scooter-mode's, the bridge's and each server's version."
  (interactive)
  (let ((buf (get-buffer-create "*scooter-about*")))
    (with-current-buffer buf
      (scooter-about-mode)
      (scooter-about-refresh))
    (pop-to-buffer buf)))

(provide 'scooter-version)
;;; scooter-version.el ends here
