;;; scooter-api-keys.el --- Personal API keys  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; `scooter-api-keys' lists your keys from Settings -> API keys, makes
;; new ones and revokes old ones.  Scooter manages keys only for a
;; browser session (/contrib-api/apikeys/keys), so this works on cookie
;; and OIDC servers.  On an `api-key' server, `scooter-auth-login' mints
;; a key with a browser session it borrows for that one request.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'url-util)
(require 'tabulated-list)
(require 'transient)
(require 'scooter-server)
(require 'scooter-http)
(require 'scooter-auth)
(require 'scooter-version)

(defconst scooter-api-keys--path "/contrib-api/apikeys/keys"
  "Where Scooter lists, makes and revokes the signed-in user's keys.")

(defun scooter-api-keys--call (server method tail &optional body cookie)
  "Send METHOD to SERVER's keys path plus TAIL, with BODY.
COOKIE, when given, is a borrowed session cookie: the request goes to the
web UI with it instead of SERVER's own credentials."
  (let ((path (concat scooter-api-keys--path tail)))
    (if (not cookie)
        (scooter-request server method path body)
      (pcase-let ((`(,status ,ctype ,text)
                   (scooter-http-curl method (scooter-server-url server path)
                                      :headers `(("Cookie" . ,(concat (scooter-auth--cookie-name server)
                                                                      "=" cookie)))
                                      :body (and body (json-encode body)))))
        (cond
         ((scooter-http-auth-wall-p status ctype)
          (user-error "Scooter[%s]: the browser session was refused" server))
         ((/= (/ status 100) 2)
          (user-error "Scooter[%s]: %s" server
                      (or (scooter-http--detail text) (format "%s %s: %d" method path status))))
         (t (scooter-http-parse text)))))))

(defun scooter-api-keys-fetch (server &optional cookie)
  "Return SERVER's key listing: an alist with `keys', `limit' and `max_days'.
COOKIE is as in `scooter-api-keys--call'."
  (condition-case err
      (scooter-api-keys--call server "GET" "" nil cookie)
    (scooter-http-error
     (if (scooter-version-404-p err)
         (user-error "Scooter[%s]: %s" server (scooter-version-missing server "/contrib-api/apikeys/keys"))
       (signal (car err) (cdr err))))))

(defun scooter-api-keys-create (server name &optional read-only days cookie)
  "Make a key called NAME on SERVER; return it with its secret in `key'.
READ-ONLY limits it to the read scope.  DAYS is how long it lasts (the
server's default when nil).  COOKIE is as in `scooter-api-keys--call'."
  (scooter-api-keys--call server "POST" ""
                          `((name . ,name)
                            (scopes . ,(if read-only ["read"] ["read" "write"]))
                            ,@(and days `((expires_in_days . ,days))))
                          cookie))

(defun scooter-api-keys-revoke (server key-id)
  "Revoke SERVER's key KEY-ID."
  (scooter-api-keys--call server "DELETE" (concat "/" (url-hexify-string key-id))))

;;;; Saving a new key

(defun scooter-api-keys--key-servers (server)
  "Return the `api-key' servers on SERVER's host, which a key from it signs in."
  (let ((host (scooter-server-host server)))
    (seq-filter (lambda (s) (and (scooter-server-api-key-p s)
                                 (equal (scooter-server-host s) host)))
                (scooter-server-names))))

(defun scooter-api-keys-save (server key)
  "Save KEY to auth-source for SERVER's host, where `api-key' servers read it.
Every `api-key' server on that host starts using it."
  (scooter-auth--save-secret (scooter-server-host server) "scooter-api-key" key)
  (dolist (s (scooter-api-keys--key-servers server))
    (scooter-auth--put s :api-key key :api-key-refused nil)))

(defun scooter-api-keys--show-secret (server created)
  "Show CREATED's secret once, and offer to save it for SERVER's host."
  (let ((key (alist-get 'key created))
        (buf (get-buffer-create "*scooter-api-key*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "New API key %S on %s (%s, expires %s)\n\n"
                        (alist-get 'name created) server
                        (scooter-api-keys--access created)
                        (scooter-api-keys--day (alist-get 'expires_at created))))
        (insert "  " (propertize key 'face 'bold) "\n\n")
        (insert "Scooter shows it only now.  w copies it; q closes this buffer and forgets it.\n")
        (insert (format "Use it with: scooter login --server NAME --url %s --api-key\n"
                        (scooter-server-url server))))
      (special-mode)
      (use-local-map (make-composed-keymap
                      (define-keymap
                        "w" (lambda () (interactive) (kill-new key) (message "Copied the key"))
                        "q" (lambda () (interactive) (kill-buffer (current-buffer))))
                      special-mode-map)))
    (pop-to-buffer buf)
    (when (y-or-n-p (format "Save the key to auth-source for %s (used by `api-key' servers there)? "
                            (scooter-server-host server)))
      (scooter-api-keys-save server key)
      (message "Scooter: saved the key for %s" (scooter-server-host server)))))

;;;; The keys buffer

(defun scooter-api-keys--day (iso)
  "Return ISO's date, or \"never\"."
  (if (and (stringp iso) (>= (length iso) 10)) (substring iso 0 10) "never"))

(defun scooter-api-keys--when (iso)
  "Return ISO's date and minute, or \"never\"."
  (if (and (stringp iso) (>= (length iso) 16))
      (string-replace "T" " " (substring iso 0 16))
    "never"))

(defun scooter-api-keys--access (key)
  "Return KEY's scopes as the web UI words them."
  (if (member "write" (alist-get 'scopes key)) "read and write" "read-only"))

(defvar-local scooter-api-keys--server nil
  "The server this keys buffer shows.")

(defvar-local scooter-api-keys--listing nil
  "The last key listing, as `scooter-api-keys-fetch' returns it.")

(defun scooter-api-keys--entries (listing)
  "Return LISTING's keys as `tabulated-list-entries'."
  (mapcar (lambda (k)
            (let-alist k
              (list .key_id
                    (vector .name
                            (scooter-api-keys--access k)
                            (scooter-api-keys--day .created_at)
                            (scooter-api-keys--day .expires_at)
                            (concat (scooter-api-keys--when .last_used_at)
                                    (if .last_used_ip (format " from %s" .last_used_ip) ""))))))
          (alist-get 'keys listing)))

(defun scooter-api-keys--refresh ()
  "Refetch this buffer's keys."
  (setq scooter-api-keys--listing (scooter-api-keys-fetch scooter-api-keys--server))
  (setq tabulated-list-entries (scooter-api-keys--entries scooter-api-keys--listing))
  (setq header-line-format
        (format " %s: %d of %d keys; c new, D revoke, g refresh, ? menu"
                scooter-api-keys--server (length tabulated-list-entries)
                (or (alist-get 'limit scooter-api-keys--listing) 0))))

(defvar-keymap scooter-api-keys-mode-map
  :doc "Keys for `scooter-api-keys-mode'."
  "c" #'scooter-api-keys-new
  "D" #'scooter-api-keys-delete
  "?" #'scooter-api-keys-dispatch)

(define-derived-mode scooter-api-keys-mode tabulated-list-mode "Scooter Keys"
  "Your Scooter API keys on one server."
  (setq tabulated-list-format
        [("Name" 24 t) ("Access" 15 t) ("Created" 11 t) ("Expires" 11 t) ("Last used" 0 t)])
  (setq tabulated-list-sort-key nil)
  (add-hook 'tabulated-list-revert-hook #'scooter-api-keys--refresh nil t)
  (tabulated-list-init-header))

;;;###autoload
(defun scooter-api-keys (server)
  "List your API keys on SERVER, to make or revoke one."
  (interactive (list (scooter-current-server current-prefix-arg)))
  (when (scooter-server-api-key-p server)
    (user-error "Scooter[%s]: Managing API keys: needs cookie or OIDC sign-in, not an API key (`scooter-auth-login' mints a key with a browser session)"
                server))
  (let ((buf (get-buffer-create (format "*scooter-api-keys: %s*" server))))
    (with-current-buffer buf
      (scooter-api-keys-mode)
      (setq scooter-api-keys--server server)
      (scooter-api-keys--refresh)
      (tabulated-list-print))
    (pop-to-buffer-same-window buf)))

(defun scooter-api-keys--read-days (listing)
  "Read how many days a new key lasts, up to LISTING's maximum."
  (let ((max (or (alist-get 'max_days listing) 365))
        days)
    (while (not (and (integerp days) (<= 1 days max)))
      (setq days (read-number (format "Expires in days (1-%d): " max) (min 90 max))))
    days))

(defun scooter-api-keys-new (name read-only days)
  "Make a key called NAME, READ-ONLY or not, lasting DAYS; show it once."
  (interactive (list (read-string "Key name: " (format "emacs-%s" (system-name)))
                     (not (y-or-n-p "Let it write (send messages, start runs)? "))
                     (scooter-api-keys--read-days scooter-api-keys--listing))
               scooter-api-keys-mode)
  (let ((server scooter-api-keys--server))
    (let ((created (scooter-api-keys-create server name read-only days)))
      (revert-buffer)
      (scooter-api-keys--show-secret server created))))

(defun scooter-api-keys-delete ()
  "Revoke the key at point."
  (interactive nil scooter-api-keys-mode)
  (let* ((id (or (tabulated-list-get-id) (user-error "No key here")))
         (name (aref (tabulated-list-get-entry) 0)))
    (when (yes-or-no-p (format "Revoke %S? Agents using it stop working within 30 seconds. " name))
      (scooter-api-keys-revoke scooter-api-keys--server id)
      (revert-buffer)
      (message "Scooter: revoked %s" name))))

;;;###autoload (autoload 'scooter-api-keys-dispatch "scooter-api-keys" nil t)
(transient-define-prefix scooter-api-keys-dispatch ()
  "Scooter API key commands."
  ["API keys"
   ("c" "New key" scooter-api-keys-new)
   ("D" "Revoke key" scooter-api-keys-delete)
   ("g" "Refresh" revert-buffer)])

;;;; Minting a key for an api-key server

(defun scooter-api-keys--borrow-session (server)
  "Return a signed-in session cookie for SERVER's web UI, without keeping it.
From the browser its :auth names with :browser, else pasted."
  (let ((cookie
         (if (plist-get (cdr (scooter-auth--backend server)) :browser)
             (scooter-auth--browser-session server)
           (when (y-or-n-p (format "Scooter[%s]: open the sign-in page in a browser? " server))
             (browse-url (scooter-server-url server "/oauth2/sign_in")))
           (string-remove-prefix
            (concat (scooter-auth--cookie-name server) "=")
            (string-trim (read-passwd (format "Scooter[%s] %s cookie value (used once, not kept): "
                                              server (scooter-auth--cookie-name server))))))))
    (unless (scooter-auth--cookie-valid-p server cookie)
      (user-error "Scooter[%s]: that session isn't signed in" server))
    cookie))

;;;###autoload
(defun scooter-api-keys-mint (server)
  "Make an API key for the `api-key' SERVER with a borrowed browser session.
The key is saved to auth-source and used at once; the session is not kept."
  (let* ((cookie (scooter-api-keys--borrow-session server))
         (listing (scooter-api-keys-fetch server cookie))
         (name (read-string "Key name: " (format "emacs-%s" (system-name))))
         (read-only (not (y-or-n-p "Let it write (send messages, start runs)? ")))
         (days (scooter-api-keys--read-days listing))
         (key (alist-get 'key (scooter-api-keys-create server name read-only days cookie))))
    (scooter-api-keys-save server key)
    (message "Scooter[%s]: made and saved API key %S" server name)
    key))

(provide 'scooter-api-keys)
;;; scooter-api-keys.el ends here
