;;; scooter-oneshot.el --- One-shot conversations  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; A one-shot conversation is deleted, with its sandbox and volumes, once
;; a run ends with nothing queued after it; starring it keeps it.  It is
;; made by POST /conversations with "oneshot": true.  Rows carry
;; `oneshot' where the server sends it; one-shots this Emacs made or
;; looked up are remembered too, for servers whose list leaves it out.

;;; Code:

(require 'scooter-server)
(require 'scooter-http)

(defface scooter-oneshot '((t :inherit font-lock-constant-face))
  "Face for the mark on one-shot conversations."
  :group 'scooter)

(defconst scooter-oneshot-icon "↯"
  "The mark on one-shot conversations.")

(defconst scooter-oneshot-help
  "One-shot: deleted with its sandbox when its run ends; star it to keep it"
  "What the one-shot mark means.")

(defvar scooter-oneshot--known (make-hash-table :test #'equal)
  "One-shots seen in replies that carry the flag, keyed by (SERVER . ID).")

(defun scooter-oneshot-note (server conv)
  "Remember SERVER's CONV, a conversation alist, if it is a one-shot."
  (when (eq (alist-get 'oneshot conv) t)
    (puthash (cons server (alist-get 'id conv)) t scooter-oneshot--known)))

(defun scooter-oneshot-p (server conv)
  "Non-nil when SERVER's CONV, an alist or an id, is a one-shot."
  (if (stringp conv)
      (gethash (cons server conv) scooter-oneshot--known)
    (or (eq (alist-get 'oneshot conv) t)
        (gethash (cons server (alist-get 'id conv)) scooter-oneshot--known))))

(defun scooter-oneshot-mark ()
  "Return the one-shot mark, its meaning in the tooltip."
  (propertize scooter-oneshot-icon 'font-lock-face 'scooter-oneshot 'face 'scooter-oneshot
              'help-echo scooter-oneshot-help))

(defun scooter-oneshot-prefix-p (arg)
  "Non-nil when the raw prefix ARG is C-u C-u or more, asking for a one-shot."
  (>= (prefix-numeric-value arg) 16))

(defun scooter-oneshot-check (server)
  "Signal a `user-error' when SERVER can't start a one-shot."
  (cond ((scooter-server-get server :self)
         (user-error "%s is sandbox self-access, which can't start conversations" server))
        ((scooter-server-api-key-p server)
         (user-error "%s signs in with an API key, and the key API can't start one-shots" server))))

(defun scooter-oneshot-create (server &optional body)
  "Start an empty one-shot conversation on SERVER and return its alist.
BODY is more of the POST /conversations body, e.g. its model."
  (scooter-oneshot-check server)
  (let ((conv (scooter-request server "POST" "/conversations" (cons '(oneshot . t) body))))
    ;; An older server ignores the flag.
    (unless (eq (alist-get 'oneshot conv) t)
      (user-error "%s made an ordinary conversation: it predates one-shots" server))
    (scooter-oneshot-note server conv)
    conv))

(provide 'scooter-oneshot)
;;; scooter-oneshot.el ends here
