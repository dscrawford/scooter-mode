;;; scooter.el --- Use Scooter from Emacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;; Author: Chad Crawford
;; URL: https://github.com/chadac-me/scooter-mode
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (magit-section "4.0") (transient "0.5") (agent-shell "0.1"))
;; Keywords: tools, ai

;;; Commentary:

;; Browse and start Scooter conversations on several servers, and chat with
;; them through agent-shell.  Bind `scooter-command-map' to a prefix, e.g.
;;
;;   (keymap-global-set "C-c s" scooter-command-map)

;;; Code:

(require 'cl-lib)
(require 'project)
(require 'transient)
(require 'scooter-server)
(require 'scooter-http)
(require 'scooter-auth)
(require 'scooter-list)
(require 'scooter-models)
(require 'scooter-agent-shell)
(require 'scooter-oneshot)
(autoload 'scooter-find-file "scooter-tramp" nil t)
(declare-function scooter-sandbox "scooter-conversation")
(declare-function scooter-web-services "scooter-conversation")
(declare-function scooter-links "scooter-conversation")
(autoload 'scooter-grants "scooter-grants" nil t)
(declare-function scooter-set-model "scooter-conversation")
(autoload 'scooter-kanban "scooter-kanban" nil t)
(autoload 'scooter-api-keys "scooter-api-keys" nil t)
(autoload 'scooter-connections "scooter-connections" nil t)
(autoload 'scooter-kanban-file "scooter-kanban" nil t)
(autoload 'scooter-admin "scooter-admin" nil t)
(autoload 'scooter-about "scooter-version" nil t)
(autoload 'scooter-mcp-servers "scooter-mcp" nil t)

(declare-function agent-shell-start "agent-shell")

(defun scooter--title-of (server id)
  "Return the slug of SERVER's conversation ID, or nil.
Notes whether it is a one-shot, which only this route says."
  (ignore-errors
    (let ((conv (scooter-request server "GET" (format "/conversations/%s" id))))
      (scooter-oneshot-note server conv)
      (scooter-slug (alist-get 'title conv) id))))

;;;###autoload
(defun scooter-open (server id)
  "Open SERVER's conversation ID in agent-shell."
  (interactive (let ((server (scooter-current-server current-prefix-arg)))
                 (list server (scooter-read-conversation server))))
  (agent-shell-start :config (scooter-agent-shell-config
                              server :title (or (scooter--title-of server id) id))
                     :session-id id))

(defun scooter-read-conversation (server)
  "Read one of SERVER's conversations, returning its id."
  (let* ((convs (scooter-request server "GET" "/conversations"))
         (table (mapcar (lambda (c) (cons (scooter-slug (alist-get 'title c) (alist-get 'id c))
                                          (alist-get 'id c)))
                        convs)))
    (cdr (assoc (completing-read (format "Conversation on %s: " server) table nil t) table))))

;;;###autoload
(defun scooter-new (server text &optional model oneshot)
  "Start a conversation on SERVER with TEXT, using MODEL, and open it.
With ONESHOT, it is deleted with its sandbox once its run ends.
Interactively, \\[universal-argument] asks for the server and model;
\\[universal-argument] \\[universal-argument] also makes it a one-shot."
  (interactive (let ((server (scooter-current-server current-prefix-arg)))
                 (list server (read-string (if (scooter-oneshot-prefix-p current-prefix-arg)
                                               "One-shot message: " "Message: "))
                       (and current-prefix-arg (scooter-read-model server))
                       (scooter-oneshot-prefix-p current-prefix-arg))))
  (let ((id (scooter-models-create server model oneshot)))
    (scooter-request server "POST" (format "/conversations/%s/messages" id) `((text . ,text)))
    (scooter-open server id)
    id))

;;;###autoload
(defun scooter-new-oneshot (server text &optional model)
  "Start a one-shot conversation on SERVER with TEXT, using MODEL, and open it.
It is deleted with its sandbox once its run ends, unless starred.
With \\[universal-argument], ask for the server and model."
  (interactive (let ((server (scooter-current-server current-prefix-arg)))
                 (list server (read-string "One-shot message: ")
                       (and current-prefix-arg (scooter-read-model server)))))
  (scooter-new server text model t))

(defun scooter-read-model (server)
  "Read a model from SERVER's catalog; nil means the server's default."
  (scooter-models-read (scooter-models-catalog server)))

(defun scooter--region-quote ()
  "Return the active region quoted with its file and lines."
  (unless (use-region-p) (user-error "No region"))
  (let ((beg (region-beginning)) (end (region-end)))
    (format "%s (lines %d-%d):\n```\n%s\n```"
            (or (and buffer-file-name (abbreviate-file-name buffer-file-name)) (buffer-name))
            (line-number-at-pos beg) (line-number-at-pos (max beg (1- end)))
            (buffer-substring-no-properties beg end))))

;;;###autoload
(defun scooter-new-from-region (server text &optional oneshot)
  "Start a conversation on SERVER about the region, asking TEXT about it.
With ONESHOT, or \\[universal-argument] \\[universal-argument], it is a one-shot."
  (interactive (list (scooter-current-server current-prefix-arg) (read-string "About the region: ")
                     (scooter-oneshot-prefix-p current-prefix-arg)))
  (scooter-new server (concat text "\n\n" (scooter--region-quote)) nil oneshot))

;;;###autoload
(defun scooter-send-region (server id text)
  "Send the region with TEXT to SERVER's conversation ID."
  (interactive (let ((server (scooter-current-server current-prefix-arg)))
                 (list server (scooter-read-conversation server) (read-string "About the region: "))))
  (scooter-request server "POST" (format "/conversations/%s/messages" id)
                   `((text . ,(concat text "\n\n" (scooter--region-quote)))))
  (message "Sent to %s" id))

(declare-function projectile-project-root "projectile")
(defvar projectile-mode)

(defun scooter-project-root ()
  "Return the current project's root, preferring Projectile."
  (or (and (bound-and-true-p projectile-mode) (projectile-project-root))
      (when-let* ((pr (project-current))) (project-root pr))
      (user-error "Not in a project")))

(defun scooter-project-context (root)
  "Describe ROOT's git remote and branch for the agent."
  (let* ((default-directory root)
         (remote (string-trim (shell-command-to-string "git remote get-url origin 2>/dev/null")))
         (branch (string-trim (shell-command-to-string "git rev-parse --abbrev-ref HEAD 2>/dev/null"))))
    (when (string-empty-p remote) (user-error "%s has no origin remote" root))
    (format "I'm working in %s on branch %s. Clone it into /workspace and check out that branch."
            remote branch)))

;;;###autoload
(defun scooter-new-from-project (server text &optional oneshot)
  "Start a conversation on SERVER about the current project, with TEXT.
With ONESHOT, or \\[universal-argument] \\[universal-argument], it is a one-shot."
  (interactive (list (scooter-current-server current-prefix-arg) (read-string "Task: ")
                     (scooter-oneshot-prefix-p current-prefix-arg)))
  (scooter-new server (concat (scooter-project-context (scooter-project-root)) "\n\n" text) nil oneshot))

(defun scooter-admin-available-p ()
  "Non-nil when you are an admin on some server, as far as is known.
With nothing cached, asks the current server once, never signing in."
  (or (seq-some #'scooter-admin-p (scooter-server-names))
      (when-let* ((server (or scooter--server scooter-default-server
                              (and (= (length scooter-servers) 1) (caar scooter-servers))))
                  ((not (scooter-server-get server :self))))
        (let ((scooter-auth-quiet t)
              (scooter-http-timeout 5))
          (scooter-admin-p server t)))))

;;;###autoload (autoload 'scooter-dispatch "scooter" nil t)
(transient-define-prefix scooter-dispatch ()
  "Scooter commands."
  [["Conversations"
    ("l" "List" scooter-list)
    ("K" "Kanban boards" scooter-kanban)
    ("m" "MCP servers" scooter-mcp-servers)
    ("o" "Open" scooter-open)
    ("c" "New" scooter-new)
    ("1" "New one-shot" scooter-new-oneshot)
    ("f" "Find file" scooter-find-file)]
   ["This conversation"
    ("i" "Session and approvals" scooter-session)
    ("b" "Sandbox" scooter-sandbox)
    ("a" "Answer open requests" scooter-agent-shell-answer-permissions)
    ("w" "Web services" scooter-web-services)
    ("k" "Links" scooter-links)
    ("G" "Grants and approvals" scooter-grants)
    ("=" "Model" scooter-set-model)
    ("M" "Put on a board" scooter-kanban-file)
    ("W" "Why it's waiting" scooter-run-status)]
   ["From here"
    ("r" "New from region" scooter-new-from-region)
    ("R" "Send region" scooter-send-region)
    ("p" "New from project" scooter-new-from-project)
    ("d" "Draw diagram at point" scooter-diagram-toggle)]
   ["Servers"
    ("S" "Default server" scooter-select-server)
    ("L" "Log in" scooter-auth-login)
    ("B" "Browser sign-in" scooter-auth-browser-login)
    ("C" "Set cookie" scooter-auth-set-cookie)
    ("y" "Set API key" scooter-auth-set-api-key)
    ("P" "Personal API keys" scooter-api-keys)
    ("n" "Linked accounts" scooter-connections)
    ("F" "Forget credentials" scooter-auth-forget)
    ("v" "Versions" scooter-about)
    ("I" "Install the scooter binary" scooter-install)]
   ["Admin"
    :if scooter-admin-available-p
    ("A" "Roles and members" scooter-admin)]])

;;;###autoload
(defvar-keymap scooter-command-map
  :doc "Scooter commands; bind it to a prefix."
  "s" #'scooter-dispatch
  "l" #'scooter-list
  "K" #'scooter-kanban
  "M" #'scooter-kanban-file
  "m" #'scooter-mcp-servers
  "o" #'scooter-open
  "c" #'scooter-new
  "1" #'scooter-new-oneshot
  "f" #'scooter-find-file
  "r" #'scooter-new-from-region
  "R" #'scooter-send-region
  "p" #'scooter-new-from-project
  "d" #'scooter-diagram-toggle
  "i" #'scooter-session
  "b" #'scooter-sandbox
  "a" #'scooter-agent-shell-answer-permissions
  "w" #'scooter-web-services
  "k" #'scooter-links
  "=" #'scooter-set-model
  "A" #'scooter-admin
  "P" #'scooter-api-keys
  "n" #'scooter-connections
  "v" #'scooter-about
  "G" #'scooter-grants
  "W" #'scooter-run-status)

(provide 'scooter)
;;; scooter.el ends here
