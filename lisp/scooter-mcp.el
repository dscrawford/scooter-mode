;;; scooter-mcp.el --- MCP servers started in each sandbox  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; `scooter-mcp-servers' is the settings page's MCP servers tab for one
;; server: the MCP servers you added (an npm or PyPI package, or a nixpkgs
;; attribute, started in every sandbox of yours), the deployment's curated
;; catalog, and a search of the official MCP registry.  Add a row, turn
;; one on or off, or remove it; running sandboxes pick the change up
;; within a couple of minutes.
;;
;; It talks to the mcpservers contrib through /contrib-api/mcpservers,
;; which needs a browser or OIDC sign-in; a 404 means the contrib is off.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'magit-section)
(require 'transient)
(require 'scooter-server)
(require 'scooter-http)
(require 'scooter-version)

(autoload 'scooter-dispatch "scooter" nil t)
(declare-function evil-set-initial-state "evil-core" (mode state))

(defconst scooter-mcp-kinds
  '(("npm" "npm" "npx -y" "an npm package, optionally @version, e.g. @modelcontextprotocol/server-everything")
    ("pypi" "PyPI" "uv tool run" "a PyPI package, optionally ==version, e.g. mcp-server-fetch")
    ("nixpkgs" "nixpkgs" "nix run" "a nixpkgs attribute, e.g. mcp-server-time"))
  "Each kind the server takes: (KIND LABEL RUNS-WITH HINT).")

(defconst scooter-mcp-registry-max 20
  "Rows the server returns for one registry search.")

(defun scooter-mcp-off-message (server)
  "Say that SERVER doesn't enable the mcpservers contrib."
  (scooter-version-missing server "/contrib-api/mcpservers/"))

;;;; Requests

(defun scooter-mcp--error-text (server err)
  "Return what to tell the user about ERR, a `scooter-http-error' from SERVER."
  ;; The data, not `error-message-string', which quotes the reply's JSON.
  (let ((msg (if (stringp (cadr err)) (cadr err) (error-message-string err))))
    (cond
     ((string-match-p ": 404 " msg) (scooter-mcp-off-message server))
     ((string-match ": 502 " msg) "The MCP registry is unreachable right now")
     ((string-match ": [0-9][0-9][0-9] \\({.*\\)\\'" msg)
      (let ((reply (ignore-errors (scooter-http-parse (match-string 1 msg)))))
        (or (and (stringp (alist-get 'detail reply)) (alist-get 'detail reply))
            (and (stringp (alist-get 'error reply)) (alist-get 'error reply))
            msg)))
     (t msg))))

(defun scooter-mcp-request (server method path &optional body)
  "Send METHOD to mcpservers' route PATH on SERVER with BODY.
Signals a `user-error' saying what went wrong."
  (condition-case err
      (scooter-request server method (concat "/contrib-api/mcpservers/" path) body)
    (scooter-http-error (user-error "%s" (scooter-mcp--error-text server err)))))

(defun scooter-mcp--get (server path)
  "GET PATH on SERVER: the reply's servers, or an error string."
  (condition-case err
      (alist-get 'servers (scooter-mcp-request server "GET" path))
    (user-error (error-message-string err))))

;;;; Model

;; A server you added is an alist as the server sends it:
;;   id name kind spec args enabled
;; A catalog or registry entry is too:
;;   name (catalog only) registry_name (registry only) kind spec args
;;   description needs_api_key

(defun scooter-mcp-kind-label (kind)
  "Return KIND as the web page labels it."
  (or (nth 1 (assoc kind scooter-mcp-kinds)) kind))

(defun scooter-mcp-name-from-spec (spec)
  "Return a default name for SPEC: its package's last segment, unversioned."
  (let* ((spec (string-trim spec))
         (scope (and (string-match "\\`@\\([^/]+\\)/" spec) (match-string 1 spec)))
         (bare (car (split-string (replace-regexp-in-string "\\`@[^/]*/" "" spec) "[@=[]")))
         (last (replace-regexp-in-string
                "\\`\\(mcp-server-\\|server-\\)" ""
                (or (car (last (split-string (or bare "") "[./]"))) ""))))
    ;; A bare "mcp" says nothing; the scope names it (@playwright/mcp).
    (when (and scope (string-match-p "\\`\\(mcp\\|server\\)\\'" last))
      (setq last scope))
    (let ((name (replace-regexp-in-string "[^A-Za-z0-9_-]" "" last)))
      (substring name 0 (min 32 (length name))))))

(defun scooter-mcp--spec-key (kind spec)
  "Return KIND and SPEC without its version, to match an entry to a server."
  (concat kind " " (replace-regexp-in-string "\\(.\\)\\(?:@\\|==\\)[^@=/]+\\'" "\\1" spec)))

(defun scooter-mcp--key (item)
  "Return ITEM's kind and unversioned spec."
  (scooter-mcp--spec-key (alist-get 'kind item) (alist-get 'spec item)))

(defun scooter-mcp-needs-key-p (entry)
  "Non-nil when ENTRY needs an API key, which a sandbox can't be given."
  (eq (alist-get 'needs_api_key entry) t))

(defun scooter-mcp-enabled-p (srv)
  "Non-nil when SRV, a server you added, is enabled."
  (eq (alist-get 'enabled srv) t))

(defun scooter-mcp--command (item)
  "Return ITEM's spec and arguments as one line."
  (combine-and-quote-strings (cons (alist-get 'spec item) (alist-get 'args item))))

;;;; Buffer state

(defvar-local scooter-mcp--server nil
  "The Scooter server this buffer shows.")

(defvar-local scooter-mcp--servers nil
  "The MCP servers you added, or an error string.")

(defun scooter-mcp--off-p ()
  "Non-nil when this buffer's server doesn't enable the mcpservers contrib."
  (equal scooter-mcp--servers (scooter-mcp-off-message scooter-mcp--server)))

(defvar-local scooter-mcp--catalog nil
  "The deployment's catalog, or an error string.")

(defvar-local scooter-mcp--query nil
  "The last registry search, or nil before one.")

(defvar-local scooter-mcp--registry nil
  "The last registry search's rows, or an error string.")

(defun scooter-mcp--added-keys ()
  "Return the kind and spec keys of the servers you added."
  (and (listp scooter-mcp--servers) (mapcar #'scooter-mcp--key scooter-mcp--servers)))

(defun scooter-mcp-registry-rows ()
  "Return the registry rows to show: those not already in the catalog."
  (let ((catalog (and (listp scooter-mcp--catalog) (mapcar #'scooter-mcp--key scooter-mcp--catalog))))
    (and (listp scooter-mcp--registry)
         (seq-remove (lambda (e) (member (scooter-mcp--key e) catalog)) scooter-mcp--registry))))

;;;; Rendering

(defclass scooter-mcp-servers-section (magit-section) ())
(defclass scooter-mcp-catalog-section (magit-section) ())
(defclass scooter-mcp-registry-section (magit-section) ())
;; A server you added; its value is the row as the server sent it.
(defclass scooter-mcp-server-section (magit-section) ())
;; A catalog or registry row; its value is the entry.
(defclass scooter-mcp-entry-section (magit-section) ())

(cl-defmethod magit-section-ident-value ((section scooter-mcp-server-section))
  "Identify SECTION by its server's id."
  (alist-get 'id (oref section value)))

(cl-defmethod magit-section-ident-value ((section scooter-mcp-entry-section))
  "Identify SECTION by its entry's kind and spec."
  (scooter-mcp--key (oref section value)))

(defun scooter-mcp--chip (text face)
  "Return TEXT in FACE, for a row's labels."
  (propertize text 'font-lock-face face))

(defun scooter-mcp--insert-error (text)
  "Insert TEXT as an error line."
  (insert "  " (scooter-mcp--chip text 'error) "\n"))

(defun scooter-mcp--insert-server (srv)
  "Insert SRV, a server you added."
  (magit-insert-section (scooter-mcp-server-section srv)
    (magit-insert-heading
      "  " (propertize (alist-get 'name srv) 'font-lock-face 'bold)
      "  " (scooter-mcp--chip (scooter-mcp-kind-label (alist-get 'kind srv)) 'shadow)
      "  " (if (scooter-mcp-enabled-p srv)
               (scooter-mcp--chip "enabled" 'success)
             (scooter-mcp--chip "disabled" 'shadow))
      "\n")
    (insert "    " (scooter-mcp--chip (scooter-mcp--command srv) 'shadow) "\n")))

(defun scooter-mcp--insert-entry (entry added)
  "Insert ENTRY, a catalog or registry row; ADDED is the added servers' keys."
  (magit-insert-section (scooter-mcp-entry-section entry)
    (magit-insert-heading
      "  " (propertize (or (alist-get 'registry_name entry) (alist-get 'name entry))
                       'font-lock-face 'bold)
      "  " (scooter-mcp--chip (scooter-mcp-kind-label (alist-get 'kind entry)) 'shadow)
      (cond ((scooter-mcp-needs-key-p entry) (concat "  " (scooter-mcp--chip "needs an API key" 'warning)))
            ((member (scooter-mcp--key entry) added) (concat "  " (scooter-mcp--chip "added" 'success)))
            (t ""))
      "\n")
    (let ((desc (alist-get 'description entry)))
      (when (and desc (not (string-empty-p desc)))
        (insert "    " desc "\n")))
    (insert "    " (scooter-mcp--chip (scooter-mcp--command entry) 'shadow) "\n")))

(defun scooter-mcp--render ()
  "Redraw the buffer from its state, keeping point on the same row."
  (let ((inhibit-read-only t)
        (here (when-let* ((s (magit-current-section))) (magit-section-ident s)))
        (pos (point))
        (added (scooter-mcp--added-keys)))
    (erase-buffer)
    (magit-insert-section (magit-section)
      (insert (propertize (format "MCP servers on %s" scooter-mcp--server) 'font-lock-face 'magit-section-heading)
              "  " (scooter-mcp--chip (scooter-server-url scooter-mcp--server) 'shadow) "\n"
              (scooter-mcp--chip "Started in each of your sandboxes; a change reaches running ones within a couple of minutes." 'shadow)
              "\n\n")
      (if (scooter-mcp--off-p)
          (scooter-mcp--insert-error scooter-mcp--servers)
        (magit-insert-section (scooter-mcp-servers-section)
          (magit-insert-heading
            (format "Servers (%d)" (if (listp scooter-mcp--servers) (length scooter-mcp--servers) 0)))
          (cond ((stringp scooter-mcp--servers) (scooter-mcp--insert-error scooter-mcp--servers))
                ((null scooter-mcp--servers)
                 (insert "  " (scooter-mcp--chip "None yet: `a' adds the catalog row at point, `c' any package." 'shadow) "\n"))
                (t (mapc #'scooter-mcp--insert-server scooter-mcp--servers)))
          (insert "\n"))
        (magit-insert-section (scooter-mcp-catalog-section)
          (magit-insert-heading
            (format "Catalog (%d)" (if (listp scooter-mcp--catalog) (length scooter-mcp--catalog) 0)))
          (if (stringp scooter-mcp--catalog)
              (scooter-mcp--insert-error scooter-mcp--catalog)
            (dolist (e scooter-mcp--catalog) (scooter-mcp--insert-entry e added)))
          (insert "\n"))
        (magit-insert-section (scooter-mcp-registry-section)
          (let ((rows (scooter-mcp-registry-rows)))
            (magit-insert-heading
              (if scooter-mcp--query
                  (format "Registry: %s (%d)" scooter-mcp--query (length rows))
                "Registry"))
            (cond ((null scooter-mcp--query)
                   (insert "  " (scooter-mcp--chip "`s' searches the MCP registry." 'shadow) "\n"))
                  ((stringp scooter-mcp--registry) (scooter-mcp--insert-error scooter-mcp--registry))
                  ((null rows)
                   (insert "  " (scooter-mcp--chip "No runnable registry match." 'shadow) "\n"))
                  (t (dolist (e rows) (scooter-mcp--insert-entry e added))
                     (when (>= (length scooter-mcp--registry) scooter-mcp-registry-max)
                       (insert "  " (scooter-mcp--chip (format "The first %d matches; narrow the search for others."
                                                               scooter-mcp-registry-max)
                                                       'shadow)
                               "\n"))))))))
    (unless (and here (when-let* ((s (magit-get-section here))) (goto-char (oref s start))))
      (goto-char (min pos (point-max))))))

;;;; Buffer

(defvar-keymap scooter-mcp-mode-map
  :doc "Keymap for `scooter-mcp-mode'."
  :parent magit-section-mode-map
  "RET" #'scooter-mcp-describe
  "a" #'scooter-mcp-add
  "c" #'scooter-mcp-add-custom
  "!" #'scooter-mcp-toggle
  "D" #'scooter-mcp-remove
  "s" #'scooter-mcp-search
  "g" #'scooter-mcp-refresh
  "S" #'scooter-dispatch
  "?" #'scooter-mcp-dispatch)

(define-derived-mode scooter-mcp-mode magit-section-mode "Scooter MCP"
  "MCP servers started in your Scooter sandboxes."
  (setq-local revert-buffer-function (lambda (&rest _) (scooter-mcp-refresh))))

(with-eval-after-load 'evil
  (evil-set-initial-state 'scooter-mcp-mode 'emacs))

(transient-define-prefix scooter-mcp-dispatch ()
  "Commands for MCP servers."
  [["Row at point"
    ("RET" "Details" scooter-mcp-describe)
    ("a" "Add catalog or registry row" scooter-mcp-add)
    ("!" "Enable/disable" scooter-mcp-toggle)
    ("D" "Remove" scooter-mcp-remove)]
   ["Find"
    ("s" "Search the MCP registry" scooter-mcp-search)
    ("c" "Add any package" scooter-mcp-add-custom)
    ("g" "Refresh" scooter-mcp-refresh)
    ("S" "More Scooter commands" scooter-dispatch)]])

;;;###autoload
(defun scooter-mcp-servers (server)
  "Show the MCP servers on SERVER: yours, the catalog, and registry searches.
With a prefix argument, ask which server."
  (interactive (list (scooter-current-server current-prefix-arg)))
  (scooter-server-require-session server "Managing MCP servers")
  (let ((buf (get-buffer-create (format "*scooter-mcp: %s*" server))))
    (with-current-buffer buf
      (unless (derived-mode-p 'scooter-mcp-mode)
        (scooter-mcp-mode)
        (setq scooter-mcp--server server
              scooter--server server)
        (scooter-mcp-refresh)))
    (pop-to-buffer-same-window buf)))

(defun scooter-mcp-refresh (&optional servers-only)
  "Refetch and redraw; SERVERS-ONLY keeps the catalog and registry."
  (interactive)
  (setq scooter-mcp--servers (scooter-mcp--get scooter-mcp--server "servers"))
  (unless (or servers-only (scooter-mcp--off-p))
    (setq scooter-mcp--catalog (scooter-mcp--get scooter-mcp--server "catalog"))
    (when scooter-mcp--query
      (setq scooter-mcp--registry (scooter-mcp--search scooter-mcp--query))))
  (scooter-mcp--render))

(defun scooter-mcp--search (query)
  "Return the registry's rows for QUERY, or an error string."
  (scooter-mcp--get scooter-mcp--server (concat "registry?q=" (url-hexify-string query))))

(defun scooter-mcp-search (query)
  "Search the MCP registry for QUERY, by name or description."
  (interactive (list (read-string "Search the MCP registry: " nil nil scooter-mcp--query)))
  (let ((q (downcase (string-trim query))))
    (unless (<= 2 (length q) 100)
      (user-error "Search for 2 to 100 characters"))
    (setq scooter-mcp--query q
          scooter-mcp--registry (scooter-mcp--search q))
    (scooter-mcp--render)
    (when-let* ((s (magit-get-section `((scooter-mcp-registry-section) (magit-section)))))
      (goto-char (oref s start)))))

;;;; Commands on a row

(defun scooter-mcp--at-point (class)
  "Return the value of the CLASS section at point, or nil."
  (when-let* ((s (magit-current-section)))
    (while (and s (not (cl-typep s class)))
      (setq s (oref s parent)))
    (and s (oref s value))))

(defun scooter-mcp--server-at-point ()
  "Return the added server at point, or signal a `user-error'."
  (or (scooter-mcp--at-point 'scooter-mcp-server-section)
      (user-error "No MCP server of yours at point")))

(defun scooter-mcp--read-args (default)
  "Read a server's arguments, starting from DEFAULT, a list."
  (split-string-and-unquote
   (read-string "Arguments (shell quoting; no API keys, the agent reads them): "
                (combine-and-quote-strings default))))

(defun scooter-mcp--create (kind spec name args)
  "Add the MCP server NAME running KIND's SPEC with ARGS, and redraw."
  (scooter-mcp-request scooter-mcp--server "POST" "servers"
                       `((name . ,name) (kind . ,kind) (spec . ,spec) (args . ,(vconcat args))))
  (scooter-mcp-refresh t)
  (message "Added %s; running sandboxes start it within a couple of minutes" name))

(defun scooter-mcp-add (entry)
  "Add ENTRY, the catalog or registry row at point, asking its name and arguments."
  (interactive (list (or (scooter-mcp--at-point 'scooter-mcp-entry-section)
                         (user-error "No catalog or registry row at point; `c' adds any package"))))
  (when (scooter-mcp-needs-key-p entry)
    (user-error "%s needs an API key, and a sandbox's MCP servers can't be given one"
                (or (alist-get 'registry_name entry) (alist-get 'name entry))))
  (when (member (scooter-mcp--key entry) (scooter-mcp--added-keys))
    (user-error "Already added"))
  (let* ((spec (alist-get 'spec entry))
         (default (let ((n (alist-get 'name entry)))
                    (if (and n (not (string-empty-p n))) n (scooter-mcp-name-from-spec spec))))
         (name (string-trim (read-string "Name: " default)))
         (args (scooter-mcp--read-args (alist-get 'args entry))))
    (scooter-mcp--create (alist-get 'kind entry) spec name args)))

(defun scooter-mcp-add-custom (kind spec name args)
  "Add the MCP server NAME running KIND's package SPEC with ARGS."
  (interactive
   (let* ((kind (completing-read "From: " (mapcar #'car scooter-mcp-kinds) nil t))
          (meta (assoc kind scooter-mcp-kinds))
          (spec (string-trim (read-string (format "Package (%s; runs with %s): " (nth 3 meta) (nth 2 meta))))))
     (when (string-empty-p spec) (user-error "No package"))
     (list kind spec
           (string-trim (read-string "Name: " (scooter-mcp-name-from-spec spec)))
           (scooter-mcp--read-args nil))))
  (scooter-mcp--create kind spec name args))

(defun scooter-mcp-toggle (srv)
  "Enable or disable SRV, the server at point."
  (interactive (list (scooter-mcp--server-at-point)))
  (let ((on (not (scooter-mcp-enabled-p srv))))
    (scooter-mcp-request scooter-mcp--server "PATCH"
                         (concat "servers/" (url-hexify-string (alist-get 'id srv)))
                         `((enabled . ,(if on t :json-false))))
    (scooter-mcp-refresh t)
    (message "%s %s" (if on "Enabled" "Disabled") (alist-get 'name srv))))

(defun scooter-mcp-remove (srv)
  "Remove SRV, the server at point."
  (interactive (list (scooter-mcp--server-at-point)))
  (when (yes-or-no-p (format "Remove the MCP server %s? " (alist-get 'name srv)))
    (scooter-mcp-request scooter-mcp--server "DELETE"
                         (concat "servers/" (url-hexify-string (alist-get 'id srv))))
    (scooter-mcp-refresh t)
    (message "Removed %s" (alist-get 'name srv))))

(defun scooter-mcp-describe (item)
  "Describe ITEM, the server or catalog or registry row at point."
  (interactive (list (or (scooter-mcp--at-point 'scooter-mcp-server-section)
                         (scooter-mcp--at-point 'scooter-mcp-entry-section)
                         (user-error "No MCP server at point"))))
  (let* ((kind (alist-get 'kind item))
         (meta (assoc kind scooter-mcp-kinds))
         (name (let ((n (alist-get 'name item)))
                 (if (and n (not (string-empty-p n))) n (scooter-mcp-name-from-spec (alist-get 'spec item))))))
    (with-help-window (help-buffer)
      (princ (format "%s\n\n" (or (alist-get 'registry_name item) name)))
      (when-let* ((d (alist-get 'description item))) (princ (format "%s\n\n" d)))
      (princ (format "From:       %s, run with %s\n" (or (nth 1 meta) kind) (or (nth 2 meta) "?")))
      (princ (format "Package:    %s\n" (alist-get 'spec item)))
      (princ (format "Arguments:  %s\n" (or (combine-and-quote-strings (alist-get 'args item)) "")))
      (princ (format "Tools:      mcp__sandbox-%s__…\n" name))
      (cond ((assq 'enabled item)
             (princ (format "State:      %s\n" (if (scooter-mcp-enabled-p item) "enabled" "disabled"))))
            ((scooter-mcp-needs-key-p item)
             (princ "Needs:      an API key, which a sandbox's MCP servers can't be given\n"))
            (t (princ "Needs:      no credentials\n"))))))

(provide 'scooter-mcp)
;;; scooter-mcp.el ends here
