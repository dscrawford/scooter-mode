;;; scooter-admin.el --- Roles from the Admin Area  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; `scooter-admin' shows each server's roles, as the web UI's Admin Area
;; does: the members `scooter.roles' declares in Nix (locked) and the
;; ones admins added.  Admins add and remove the added ones here; the
;; rest of the Admin Area opens in the browser.  The server answers 403
;; to anyone not in its `admin' role.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'magit-section)
(require 'transient)
(require 'scooter-server)
(require 'scooter-http)
(require 'scooter-list)
(require 'scooter-version)

(autoload 'scooter-dispatch "scooter" nil t)
(declare-function evil-set-initial-state "evil-core" (mode state))

(defclass scooter-admin-server-section (magit-section) ())
(defclass scooter-admin-role-section (magit-section) ())
(defclass scooter-admin-member-section (magit-section) ())

(defvar-local scooter-admin--servers nil
  "The servers this buffer shows.")

(defvar-keymap scooter-admin-mode-map
  :doc "Keymap for `scooter-admin-mode'."
  :parent magit-section-mode-map
  "a" #'scooter-admin-add-member
  "k" #'scooter-admin-remove-member
  "b" #'scooter-admin-browse
  "g" #'scooter-admin-refresh
  "?" #'scooter-admin-dispatch)

(define-derived-mode scooter-admin-mode magit-section-mode "Scooter Admin"
  "Each server's roles and their members."
  (setq-local revert-buffer-function (lambda (&rest _) (scooter-admin-refresh))))

(with-eval-after-load 'evil
  (evil-set-initial-state 'scooter-admin-mode 'emacs))

(transient-define-prefix scooter-admin-dispatch ()
  "Commands for the roles buffer."
  [["Role at point"
    ("a" "Add member" scooter-admin-add-member)
    ("k" "Remove member" scooter-admin-remove-member)]
   ["Admin Area"
    ("b" "Open in browser" scooter-admin-browse)
    ("g" "Refresh" scooter-admin-refresh)
    ("S" "More Scooter commands" scooter-dispatch)]])

;;;###autoload
(defun scooter-admin (&optional server)
  "Show the roles on every server, or only SERVER with a prefix argument."
  (interactive (list (and current-prefix-arg (scooter-read-server))))
  (let ((buf (get-buffer-create (if server (format "*scooter-admin: %s*" server) "*scooter-admin*"))))
    (with-current-buffer buf
      (unless (derived-mode-p 'scooter-admin-mode) (scooter-admin-mode))
      (setq scooter-admin--servers (if server (list server)
                                     (seq-remove (lambda (s) (scooter-server-get s :self))
                                                 (scooter-server-names))))
      (scooter-admin-refresh))
    (pop-to-buffer-same-window buf)))

(defun scooter-admin--fetch (server)
  "Return SERVER's /roles reply, or a string saying why there is none."
  (condition-case err
      (prog1 (progn (scooter-server-require-session server "The Admin Area")
                    (scooter-request server "GET" "/roles"))
        (scooter-whoami server t))
    (scooter-http-error
     (let ((msg (error-message-string err)))
       (cond ((string-match-p ": 403 " msg) "Admins only: you are not in this server's admin role.")
             ((string-match-p ": 501 " msg) "Roles are not configured on this server.")
             ((string-match-p ": 404 " msg) (concat (scooter-version-missing server "/roles") "."))
             (t msg))))
    (error (error-message-string err))))

(defun scooter-admin-refresh ()
  "Refetch and redraw the roles."
  (interactive)
  (scooter-admin--render
   (mapcar (lambda (s) (cons s (scooter-admin--fetch s))) scooter-admin--servers)))

(defun scooter-admin--date (ms)
  "Return epoch MS as a date."
  (if (numberp ms) (format-time-string "%Y-%m-%d" (/ ms 1000.0)) ""))

(defun scooter-admin--insert-member (server role member &optional locked by at)
  "Insert MEMBER of ROLE on SERVER; LOCKED ones come from Nix.
BY and AT say who added it and when, in epoch ms."
  (magit-insert-section (scooter-admin-member-section (list server role member locked))
    (insert "    " (string-pad member 36) " "
            (propertize (if locked "locked, from config"
                          (string-join (delq nil (list (and by (concat "added by " by))
                                                       (and at (scooter-admin--date at))))
                                       " · "))
                        'font-lock-face 'scooter-list-dim)
            "\n")))

(defun scooter-admin--insert-role (server role)
  "Insert ROLE, a /roles entry, on SERVER."
  (let ((name (alist-get 'name role))
        (locked (alist-get 'locked role))
        (added (alist-get 'added role)))
    (magit-insert-section (scooter-admin-role-section (cons server name))
      (magit-insert-heading
        (propertize (concat "  " name) 'font-lock-face 'magit-section-heading)
        (propertize (format "  %d member%s" (+ (length locked) (length added))
                            (if (= (+ (length locked) (length added)) 1) "" "s"))
                    'font-lock-face 'scooter-list-dim))
      (let ((desc (alist-get 'description role)))
        (when (and (stringp desc) (not (string-empty-p desc)))
          (insert "    " (propertize desc 'font-lock-face 'scooter-list-dim) "\n")))
      (dolist (m locked) (scooter-admin--insert-member server name m t))
      (dolist (m added)
        (scooter-admin--insert-member server name (alist-get 'member m) nil
                                      (alist-get 'addedBy m) (alist-get 'addedAt m)))
      (unless (or locked added)
        (insert (propertize "    No members; a adds one.\n" 'font-lock-face 'scooter-list-dim))))))

(defun scooter-admin--insert-stale (server stale)
  "Insert SERVER's STALE rows, members of roles Nix no longer declares."
  (magit-insert-section (scooter-admin-role-section (cons server nil))
    (magit-insert-heading
      (propertize "  Stale" 'font-lock-face 'magit-section-heading)
      (propertize "  roles no longer in config; k removes" 'font-lock-face 'scooter-list-dim))
    (dolist (row stale)
      (magit-insert-section (scooter-admin-member-section
                             (list server (alist-get 'role row) (alist-get 'member row) nil))
        (insert "    " (string-pad (format "%s: %s" (alist-get 'role row) (alist-get 'member row)) 36)
                " " (propertize (format "added by %s" (alist-get 'addedBy row)) 'font-lock-face 'scooter-list-dim)
                "\n")))))

(defun scooter-admin--render (data)
  "Render DATA, a list of (SERVER . ROLES-REPLY-OR-ERROR)."
  (let ((inhibit-read-only t)
        (pos (point)))
    (erase-buffer)
    (magit-insert-section (root)
      (pcase-dolist (`(,server . ,reply) data)
        (magit-insert-section (scooter-admin-server-section server)
          (magit-insert-heading
            (propertize (format "%s" server) 'font-lock-face 'scooter-list-server)
            (propertize (format "  %s" (scooter-server-url server)) 'font-lock-face 'scooter-list-dim)
            (propertize (scooter-whoami-label server) 'font-lock-face 'scooter-list-dim))
          (if (stringp reply)
              (insert "  " (propertize reply 'font-lock-face 'scooter-list-dim) "\n")
            (unless (eq (alist-get 'configurable reply) t)
              (insert (propertize "  Read-only: this server keeps no added members.\n"
                                  'font-lock-face 'scooter-list-dim)))
            (dolist (role (alist-get 'roles reply)) (scooter-admin--insert-role server role))
            (when-let* ((stale (alist-get 'stale reply)))
              (scooter-admin--insert-stale server stale)))
          (insert "\n"))))
    (goto-char (min pos (point-max)))))

(defun scooter-admin--at-point ()
  "Return the section at point as (SERVER ROLE MEMBER LOCKED), each maybe nil."
  (let ((s (magit-current-section)))
    (while (and s (not (memq (eieio-object-class s)
                             '(scooter-admin-member-section scooter-admin-role-section
                               scooter-admin-server-section))))
      (setq s (oref s parent)))
    (pcase (and s (eieio-object-class s))
      ('scooter-admin-member-section (oref s value))
      ('scooter-admin-role-section (list (car (oref s value)) (cdr (oref s value))))
      ('scooter-admin-server-section (list (oref s value))))))

(defun scooter-admin--user-candidates (server)
  "Return SERVER's known users as member strings, or nil."
  (let ((reply (condition-case nil (scooter-request server "GET" "/users") (error nil))))
    (delq nil (mapcar (lambda (u)
                        (or (alist-get 'email u)
                            (and (alist-get 'id u) (concat "user:" (alist-get 'id u)))))
                      (alist-get 'users reply)))))

(defun scooter-admin--read-role (server)
  "Read one of SERVER's role names."
  (let ((reply (scooter-request server "GET" "/roles")))
    (completing-read "Role: " (mapcar (lambda (r) (alist-get 'name r)) (alist-get 'roles reply)) nil t)))

(defun scooter-admin-add-member (server role member)
  "Add MEMBER, an email or user:ID, to ROLE on SERVER."
  (interactive
   (pcase-let* ((`(,server ,role) (scooter-admin--at-point))
                (server (or server (scooter-current-server current-prefix-arg)))
                (role (or role (scooter-admin--read-role server))))
     (list server role
           (completing-read (format "Add to %s (email or user:ID): " role)
                            (scooter-admin--user-candidates server)))))
  (when (string-empty-p (string-trim member)) (user-error "No member given"))
  (scooter-request server "POST" (format "/roles/%s/members" (url-hexify-string role))
                   `((member . ,(string-trim member))))
  (message "Scooter: added %s to %s" member role)
  (when (derived-mode-p 'scooter-admin-mode) (scooter-admin-refresh)))

(defun scooter-admin-remove-member (server role member)
  "Remove MEMBER from ROLE on SERVER."
  (interactive
   (pcase-let ((`(,server ,role ,member ,locked) (scooter-admin--at-point)))
     (unless member (user-error "No member at point"))
     (when locked (user-error "%s is set in the server's config; change it there" member))
     (unless (yes-or-no-p (format "Remove %s from %s? " member role)) (user-error "Not removed"))
     (list server role member)))
  (scooter-request server "DELETE" (format "/roles/%s/members/%s"
                                           (url-hexify-string role) (url-hexify-string member)))
  (message "Scooter: removed %s from %s" member role)
  (when (derived-mode-p 'scooter-admin-mode) (scooter-admin-refresh)))

(defun scooter-admin-browse (server)
  "Open SERVER's Admin Area in the browser."
  (interactive (list (or (car (scooter-admin--at-point)) (scooter-current-server current-prefix-arg))))
  (browse-url (scooter-server-url server "/settings/admin")))

(provide 'scooter-admin)
;;; scooter-admin.el ends here
