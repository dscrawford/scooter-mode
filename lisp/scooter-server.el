;;; scooter-server.el --- Scooter server registry  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; `scooter-servers' names each Scooter deployment.  Every Scooter buffer is
;; bound to one server through `scooter--server'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'url-parse)

(defgroup scooter nil
  "Use Scooter from Emacs."
  :group 'tools
  :prefix "scooter-")

(defcustom scooter-servers nil
  "Scooter servers, as a list of (NAME . PLIST).

NAME is a symbol.  PLIST keys:
  :url    the server's base URL (required)
  :auth   nil, `cookie', (cookie [:browser BROWSER] [:cookie-name NAME])
          to take the cookie from a browser (`firefox', `chromium',
          `brave', ... as in `scooter-auth-browsers', or t for any)
          and/or from an oauth2-proxy run with --cookie-name=NAME
          (default `_oauth2_proxy'), or
          (oidc :issuer URL :client-id ID [:scopes LIST]), or `api-key'
          (or (api-key [:browser BROWSER] [:cookie-name NAME]), the
          browser session `scooter-auth-login' borrows to mint a key)
  :webhooks-url  with `api-key', the base URL of the host serving
          /webhooks, when it isn't :url
  :model  default model for new conversations
  :self   non-nil inside a Scooter sandbox: chat with its own
          conversation via the router's self-access (no :url)

Example:

  (setq scooter-servers
        \\='((home :url \"https://scooter.example.org\" :auth cookie)
          (work :url \"https://scooter.corp.example\"
                :auth (oidc :issuer \"https://oauth.id.jumpcloud.com/\"
                            :client-id \"scooter-emacs\"))))"
  :type '(alist :key-type symbol :value-type plist))

(defvar scooter-default-server nil
  "The server commands use when none is bound to the buffer.")

(defvar-local scooter--server nil
  "The server this buffer belongs to.")

(defun scooter-server-names ()
  "Return the configured server names."
  (mapcar #'car scooter-servers))

(defun scooter-server--name (server)
  "Return SERVER (a symbol or string) as a symbol."
  (if (stringp server) (intern server) server))

(defun scooter-server-plist (server)
  "Return SERVER's settings, or signal an error."
  (or (alist-get (scooter-server--name server) scooter-servers)
      (user-error "Unknown Scooter server: %s" server)))

(defun scooter-server-get (server key)
  "Return SERVER's KEY setting."
  (plist-get (scooter-server-plist server) key))

(defun scooter-server-url (server &optional path)
  "Return SERVER's base URL, with PATH appended."
  (concat (string-trim-right (scooter-server-get server :url) "/") path))

(defconst scooter-server-api-key-path "/webhooks/agent-api/v1"
  "Where Scooter serves callers that sign in with an API key.")

(defun scooter-server-api-key-p (server)
  "Return non-nil if SERVER signs in with an API key."
  (eq (let ((auth (scooter-server-get server :auth)))
        (if (consp auth) (car auth) auth))
      'api-key))

(defun scooter-server-api-url (server &optional path)
  "Return the URL of SERVER's API, with PATH appended."
  (if (scooter-server-api-key-p server)
      (concat (string-trim-right (or (scooter-server-get server :webhooks-url)
                                     (scooter-server-get server :url))
                                 "/")
              scooter-server-api-key-path path)
    (scooter-server-url server path)))

;;;; What an API key may call

(defconst scooter-server-api-key-routes
  (let ((conv "/conversations/[^/?]+"))
    `(("GET" . ,(concat "\\`\\(?:/whoami\\|/models\\|/folders\\|/conversations"
                        "\\|" conv "\\(?:/history\\|/events\\.integrity\\)?\\)\\(?:\\?\\|\\'\\)"))
      ("POST" . ,(concat "\\`\\(?:/conversations\\|/agui"
                         "\\|" conv "/\\(?:messages\\|cancel\\|suspend\\)\\)\\'"))
      ("PATCH" . ,(concat "\\`" conv "/\\(?:starred\\|title\\)\\'"))
      ("PUT" . ,(concat "\\`" conv "/folder\\'"))))
  "Per method, the paths Scooter's API-key endpoint serves.")

(defconst scooter-server-session-features
  '(("\\`/contrib-api/kanban/\\|\\`/conversations/[^/]+/contrib-api/kanban/" . "The kanban board")
    ("\\`/contrib-api/apikeys/" . "Managing API keys")
    ("\\`/contrib-api/\\(?:github\\|gitlab\\)/" . "Linked accounts")
    ("\\`/contrib-api/mcpservers/\\|\\`/conversations/[^/]+/contrib-api/mcpservers/" . "Managing MCP servers")
    ("\\`/user-skills" . "Personal skills")
    ("\\`/user-hooks" . "Hooks")
    ("\\`/conversations/events" . "Live updates")
    ("/web-services" . "Web services")
    ("\\`/conversations/[^/]+/links" . "Links")
    ("\\`/conversations/[^/]+/visibility" . "Changing visibility")
    ("\\`/conversations/[^/]+/model\\'" . "Switching models")
    ("\\`/remote-agent/" . "BYO Claude")
    ("\\`/conversations/[^/]+/resume" . "Resuming a sandbox")
    ("\\`/sandbox-sizes\\|\\`/conversations/[^/]+/\\(?:resources\\|ready\\|size\\|restart\\|compact\\)"
     . "Sandbox controls"))
  "Paths an API key can't call, to the feature named when one is refused.")

(defun scooter-server-api-key-allows-p (method path)
  "Non-nil when Scooter's API-key endpoint serves METHOD PATH."
  (when-let* ((re (alist-get method scooter-server-api-key-routes nil nil #'equal)))
    ;; The change stream would pass for a conversation named "events".
    (and (not (string-prefix-p "/conversations/events" path))
         (string-match-p re path))))

(defun scooter-server-require-session (server &optional feature)
  "Signal a `user-error' if SERVER signs in with an API key.
FEATURE names what needs a browser session."
  (when (scooter-server-api-key-p server)
    (user-error "Scooter[%s]: %s: needs cookie or OIDC sign-in, not an API key"
                server (or feature "This"))))

(defun scooter-server-check-route (server method path)
  "Refuse METHOD PATH on SERVER before sending it, if its API key can't call it."
  (when (and (scooter-server-api-key-p server)
             (not (scooter-server-api-key-allows-p method path)))
    (scooter-server-require-session
     server (or (cdr (seq-find (lambda (f) (string-match-p (car f) path))
                               scooter-server-session-features))
                (format "%s %s" method (car (split-string path "?")))))))

(defun scooter-server-host (server)
  "Return the host name of SERVER's URL."
  (url-host (url-generic-parse-url (scooter-server-url server))))

(defun scooter-read-server (&optional prompt)
  "Read a server name with PROMPT."
  (let ((names (scooter-server-names)))
    (unless names
      (user-error "No Scooter servers configured; set `scooter-servers'"))
    (intern (completing-read (or prompt "Scooter server: ") names nil t nil nil
                             (and scooter-default-server
                                  (symbol-name scooter-default-server))))))

(defun scooter-current-server (&optional ask)
  "Return the server for this buffer, reading one if ASK or ambiguous."
  (cond
   (ask (scooter-read-server))
   (scooter--server)
   (scooter-default-server)
   ((= (length scooter-servers) 1) (caar scooter-servers))
   (t (scooter-read-server))))

(defun scooter-select-server (server)
  "Make SERVER the default."
  (interactive (list (scooter-read-server "Default Scooter server: ")))
  (setq scooter-default-server server)
  (message "Scooter: default server is %s" server))

(provide 'scooter-server)
;;; scooter-server.el ends here
