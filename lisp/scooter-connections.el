;;; scooter-connections.el --- Your linked forge accounts  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; `scooter-connections' lists, for one server, every account you can
;; link in Settings: one row per GitHub profile with `userAuth' (the
;; github contrib's /user/connections) and GitLab's.  Scooter acts as the
;; linked account in your private conversations.  RET links one through
;; the forge's sign-in page in a browser and waits until it is done, t
;; links a personal access token, and D unlinks.
;;
;; Scooter keeps per-user links only for GitHub and GitLab; Atlassian,
;; Databricks, AWS and Slack use the deployment's own credentials, so
;; there is nothing of yours to list for them.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'transient)
(require 'scooter-server)
(require 'scooter-http)
(require 'scooter-version)

(defvar scooter-auth-quiet)

(defgroup scooter-connections nil
  "Linked forge accounts."
  :group 'scooter)

(defface scooter-connections-linked '((t :inherit success))
  "A working link.")

(defface scooter-connections-expired '((t :inherit error))
  "A link the forge no longer accepts.")

(defface scooter-connections-unlinked '((t :inherit shadow))
  "No link.")

(defvar scooter-connections-poll-interval 3
  "Seconds between checks while a browser sign-in is under way.")

(defvar scooter-connections-poll-timeout 600
  "Seconds to wait for a browser sign-in before giving up.")

;;;; The server's links

(defun scooter-connections--path (row tail)
  "Return the contrib-api path to ROW's TAIL, e.g. \"account\"."
  (let-alist row
    (concat "/contrib-api/" .contrib "/"
            (if (string-empty-p .connection) "" (concat .connection "/"))
            tail)))

(defun scooter-connections--get (server path)
  "GET PATH from SERVER, or nil when it answers 404."
  (condition-case err
      (scooter-request server "GET" path)
    (scooter-http-error
     (unless (scooter-version-404-p err) (signal (car err) (cdr err))))))

(defun scooter-connections--row (server contrib connection label)
  "Return the row for CONTRIB's CONNECTION, called LABEL, on SERVER."
  (let ((row `((contrib . ,contrib) (connection . ,connection) (label . ,label))))
    (cons `(account . ,(scooter-request server "GET" (scooter-connections--path row "account")))
          row)))

(defun scooter-connections-fetch (server)
  "Return SERVER's linkable accounts, each an alist.
Its keys are `contrib', `connection' (\"\" for the default), `label' and
`account', the server's /account reply.  A forge whose contrib doesn't
offer links is left out."
  (append
   (mapcar (lambda (c)
             (let-alist c
               (scooter-connections--row server "github" (or .name "") (or .label "GitHub"))))
           (scooter-connections--get server "/contrib-api/github/connections"))
   (when (scooter-connections--get server "/contrib-api/gitlab/account")
     (list (scooter-connections--row server "gitlab" "" "GitLab")))))

(defun scooter-connections-status (account)
  "Return ACCOUNT's state: `linked', `expired' or `unlinked'."
  (cond ((not (eq (alist-get 'connected account) t)) 'unlinked)
        ((eq (alist-get 'broken account) t) 'expired)
        (t 'linked)))

(defun scooter-connections--oauth-p (row)
  "Non-nil when ROW's forge offers a browser sign-in."
  (eq (alist-get 'oauth (alist-get 'account row)) t))

(defun scooter-connections--id (row)
  "Return ROW's id, (CONTRIB . CONNECTION)."
  (cons (alist-get 'contrib row) (alist-get 'connection row)))

;;;; The buffer

(defvar-local scooter-connections--server nil
  "The server this buffer lists.")

(defvar-local scooter-connections--rows nil
  "This buffer's rows, as `scooter-connections-fetch' returns them.")

(defun scooter-connections--status-label (status)
  "Return STATUS as the buffer shows it."
  (pcase status
    ('linked (propertize "linked" 'face 'scooter-connections-linked))
    ('expired (propertize "expired" 'face 'scooter-connections-expired))
    (_ (propertize "not linked" 'face 'scooter-connections-unlinked))))

(defun scooter-connections--linked-as (account)
  "Return who ACCOUNT is linked as, or \"\"."
  (if (eq (scooter-connections-status account) 'unlinked) ""
    (let-alist account
      (concat (or .login "")
              (if (and (stringp .name) (not (string-empty-p .name)) (not (equal .name .login)))
                  (format " (%s)" .name) "")))))

(defun scooter-connections--entries (rows)
  "Return `tabulated-list-entries' for ROWS."
  (mapcar (lambda (row)
            (let ((account (alist-get 'account row)))
              (list (scooter-connections--id row)
                    (vector (alist-get 'label row)
                            (scooter-connections--status-label (scooter-connections-status account))
                            (scooter-connections--linked-as account)
                            (pcase (alist-get 'kind account) ("oauth" "sign-in") ("pat" "token") (_ ""))))))
          rows))

(defun scooter-connections--header (server rows)
  "Return the header line for SERVER's ROWS."
  (if rows
      (format " %s: %d linkable account%s; RET link, t token, D unlink, g refresh, ? menu"
              server (length rows) (if (cdr rows) "s" ""))
    (format " %s offers no accounts to link (it needs the github or gitlab contrib with userAuth)"
            server)))

(defun scooter-connections--refresh ()
  "Refetch this buffer's accounts."
  (setq scooter-connections--rows (scooter-connections-fetch scooter-connections--server))
  (scooter-connections--remember scooter-connections--server scooter-connections--rows)
  (setq tabulated-list-entries (scooter-connections--entries scooter-connections--rows))
  (setq header-line-format (scooter-connections--header scooter-connections--server
                                                        scooter-connections--rows)))

(defvar-keymap scooter-connections-mode-map
  :doc "Keys for `scooter-connections-mode'."
  "RET" #'scooter-connections-link
  "t" #'scooter-connections-link-token
  "D" #'scooter-connections-unlink
  "?" #'scooter-connections-dispatch)

(define-derived-mode scooter-connections-mode tabulated-list-mode "Scooter Accounts"
  "Your linked forge accounts on one Scooter server."
  (setq tabulated-list-format [("Account" 32 t) ("Status" 11 t) ("Linked as" 28 t) ("Via" 0 t)])
  (setq tabulated-list-sort-key nil)
  (add-hook 'tabulated-list-revert-hook #'scooter-connections--refresh nil t)
  (tabulated-list-init-header))

(defun scooter-connections--buffer-name (server)
  "Return the name of SERVER's accounts buffer."
  (format "*scooter-connections: %s*" server))

;;;###autoload
(defun scooter-connections (server &optional focus)
  "List the accounts you can link on SERVER, to link or unlink one.
FOCUS, a row id (CONTRIB . CONNECTION), puts point on that row."
  (interactive (list (scooter-current-server current-prefix-arg)))
  (let ((buf (get-buffer-create (scooter-connections--buffer-name server))))
    (with-current-buffer buf
      (unless (derived-mode-p 'scooter-connections-mode) (scooter-connections-mode))
      (setq scooter-connections--server server)
      (scooter-connections--refresh)
      (tabulated-list-print)
      (goto-char (point-min))
      (when focus
        (while (and (not (eobp)) (not (equal (tabulated-list-get-id) focus)))
          (forward-line 1))
        (when (eobp) (goto-char (point-min)))))
    (pop-to-buffer-same-window buf)))

(defun scooter-connections--at-point ()
  "Return the row at point."
  (let ((id (or (tabulated-list-get-id) (user-error "No account here"))))
    (seq-find (lambda (r) (equal (scooter-connections--id r) id)) scooter-connections--rows)))

(defun scooter-connections--redraw (server)
  "Refetch SERVER's accounts buffer, if it is open."
  (when-let* ((buf (get-buffer (scooter-connections--buffer-name server))))
    (with-current-buffer buf
      (let ((id (tabulated-list-get-id)))
        (revert-buffer)
        (when id
          (goto-char (point-min))
          (while (and (not (eobp)) (not (equal (tabulated-list-get-id) id)))
            (forward-line 1)))))))

;;;; Linking

(defvar scooter-connections--polls nil
  "Browser sign-ins under way, as ((SERVER . ID) . TIMER).")

(defun scooter-connections--done-p (account)
  "Non-nil once ACCOUNT is linked through the forge's sign-in."
  (and (eq (scooter-connections-status account) 'linked)
       (equal (alist-get 'kind account) "oauth")))

(defun scooter-connections--stop (key)
  "Stop waiting for the sign-in KEY, (SERVER . ID)."
  (when-let* ((timer (alist-get key scooter-connections--polls nil nil #'equal)))
    (cancel-timer timer))
  (setq scooter-connections--polls (cl-remove key scooter-connections--polls :key #'car :test #'equal)))

(defun scooter-connections--poll (server row deadline)
  "Check once whether SERVER's ROW finished its sign-in before DEADLINE."
  (let* ((key (cons server (scooter-connections--id row)))
         (label (alist-get 'label row))
         (account (let ((scooter-auth-quiet t))
                    (ignore-errors
                      (scooter-request server "GET" (scooter-connections--path row "account"))))))
    (cond
     ((scooter-connections--done-p account)
      (scooter-connections--stop key)
      (scooter-connections--forget server)
      (scooter-connections--redraw server)
      (message "Scooter[%s]: linked %s as %s" server label (alist-get 'login account)))
     ((> (float-time) deadline)
      (scooter-connections--stop key)
      (message "Scooter[%s]: stopped waiting for %s's sign-in; g refreshes once it's done"
               server label)))))

(defun scooter-connections-browser-link (server row)
  "Link SERVER's ROW through its forge's sign-in page, then wait for it."
  (let* ((reply (scooter-request server "POST" (scooter-connections--path row "connect")))
         (url (or (alist-get 'url reply) (user-error "Scooter[%s]: no sign-in page came back" server)))
         (key (cons server (scooter-connections--id row)))
         (deadline (+ (float-time) scooter-connections-poll-timeout)))
    (scooter-connections--stop key)
    (browse-url url)
    (push (cons key (run-with-timer scooter-connections-poll-interval scooter-connections-poll-interval
                                    #'scooter-connections--poll server row deadline))
          scooter-connections--polls)
    (message "Scooter[%s]: finish linking %s in the browser; this buffer updates when it's done"
             server (alist-get 'label row))))

(defun scooter-connections-token-link (server row token)
  "Link SERVER's ROW with the personal access TOKEN; return the account."
  (let ((account
         (condition-case err
             (scooter-request server "POST" (scooter-connections--path row "pat")
                              `((token . ,token)))
           (scooter-http-error
            (user-error "Scooter[%s]: %s" server
                        (or (and (string-match "\\`[^:]+: [0-9]+ \\(.*\\)\\'" (cadr err))
                                 (scooter-http--detail (match-string 1 (cadr err))))
                            (cadr err)))))))
    (scooter-connections--forget server)
    account))

(defun scooter-connections--read-token (row)
  "Read a personal access token for ROW, without echoing it."
  (let ((token (string-trim (read-passwd (format "%s personal access token: " (alist-get 'label row))))))
    (when (string-empty-p token) (user-error "No token given"))
    token))

(defun scooter-connections-link-token ()
  "Link the account at point with a personal access token."
  (interactive nil scooter-connections-mode)
  (let* ((server scooter-connections--server)
         (row (scooter-connections--at-point))
         (account (scooter-connections-token-link server row (scooter-connections--read-token row))))
    (revert-buffer)
    (message "Scooter[%s]: linked %s as %s with a token" server (alist-get 'label row)
             (alist-get 'login account))))

(defun scooter-connections-link ()
  "Link or re-link the account at point.
Through the forge's sign-in page in a browser when it has one, else
with a personal access token."
  (interactive nil scooter-connections-mode)
  (let* ((server scooter-connections--server)
         (row (scooter-connections--at-point))
         (account (alist-get 'account row)))
    (when (and (scooter-connections--done-p account) (scooter-connections--oauth-p row))
      (user-error "%s is linked as %s; D unlinks it" (alist-get 'label row) (alist-get 'login account)))
    (if (scooter-connections--oauth-p row)
        (scooter-connections-browser-link server row)
      (scooter-connections-link-token))))

(defun scooter-connections-unlink ()
  "Unlink the account at point."
  (interactive nil scooter-connections-mode)
  (let* ((server scooter-connections--server)
         (row (scooter-connections--at-point))
         (label (alist-get 'label row)))
    (when (eq (scooter-connections-status (alist-get 'account row)) 'unlinked)
      (user-error "%s isn't linked" label))
    (when (yes-or-no-p (format "Unlink your %s account? Scooter acts as itself there again. " label))
      (scooter-request server "DELETE" (scooter-connections--path row "account"))
      (scooter-connections--forget server)
      (revert-buffer)
      (message "Scooter[%s]: unlinked %s" server label))))

;;;###autoload (autoload 'scooter-connections-dispatch "scooter-connections" nil t)
(transient-define-prefix scooter-connections-dispatch ()
  "Linked account commands."
  ["Linked accounts"
   ("RET" "Link (browser sign-in)" scooter-connections-link)
   ("t" "Link with a token" scooter-connections-link-token)
   ("D" "Unlink" scooter-connections-unlink)
   ("g" "Refresh" revert-buffer)])

;;;; Expired links, for the shell

(defvar scooter-connections-cache-seconds 300
  "How long a server's links are trusted before a shell asks again.")

(defvar scooter-connections--cache (make-hash-table :test #'eq)
  "Each server's rows, as (TIME . ROWS).")

(defun scooter-connections--remember (server rows)
  "Cache SERVER's ROWS."
  (puthash server (cons (float-time) rows) scooter-connections--cache))

(defun scooter-connections--forget (server)
  "Drop SERVER's cached rows."
  (remhash server scooter-connections--cache))

(defun scooter-connections-expired (server)
  "Return SERVER's rows whose link has expired, asking at most every few minutes.
Never prompts to sign in; nil when the server can't be asked."
  (let ((cached (gethash server scooter-connections--cache)))
    (unless (and cached (< (- (float-time) (car cached)) scooter-connections-cache-seconds))
      (setq cached (cons (float-time)
                         (unless (scooter-server-api-key-p server)
                           (let ((scooter-auth-quiet t)
                                 (scooter-http-timeout 5))
                             (ignore-errors (scooter-connections-fetch server))))))
      (puthash server cached scooter-connections--cache))
    (seq-filter (lambda (r) (eq (scooter-connections-status (alist-get 'account r)) 'expired))
                (cdr cached))))

(defun scooter-connections--relink-label (row)
  "Return the button text that re-links ROW."
  (format "[Re-link %s]" (alist-get 'label row)))

(defun scooter-connections-note (rows)
  "Return a note on the expired ROWS, one line each."
  (mapconcat (lambda (row)
               (format "%s no longer accepts your linked account, so Scooter acts as itself there. %s"
                       (alist-get 'label row) (scooter-connections--relink-label row)))
             rows "\n"))

(defun scooter-connections-buttonize (server rows beg end)
  "Make each of ROWS' re-link texts between BEG and END a button.
Each opens SERVER's accounts buffer on its row."
  (save-excursion
    (dolist (row rows)
      (let ((id (scooter-connections--id row)))
        (goto-char beg)
        (while (search-forward (scooter-connections--relink-label row) end t)
          (make-text-button (match-beginning 0) (match-end 0)
                            'action (lambda (_) (scooter-connections server id))
                            'follow-link t
                            'help-echo (format "Open %s's linked accounts" server)))))))

(provide 'scooter-connections)
;;; scooter-connections.el ends here
