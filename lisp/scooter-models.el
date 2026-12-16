;;; scooter-models.el --- Scooter's model catalog and picks  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; The model catalog as the web picker shows it: the model a run really
;; uses when none is picked, the models grouped by provider, and BYO
;; Claude's models unavailable while its container is offline.  Picks are
;; saved on the conversation at once, with no message sent.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'scooter-http)
(require 'scooter-server)
(require 'scooter-oneshot)

(defconst scooter-models-provider-labels
  '(("byoc" . "BYO Claude") ("copilot" . "GitHub Copilot")
    ("claude-code" . "Claude Code") ("goose" . "goose"))
  "Provider tags by the names people know them by; others show verbatim.")

(defun scooter-models-provider-label (tag)
  "Return provider TAG's display name."
  (or (cdr (assoc tag scooter-models-provider-labels)) tag))

(defun scooter-models-catalog (server &optional id)
  "Return SERVER's model catalog as conversation ID's runs resolve it.
The GET /models reply, plus `byocUp', nil while the caller's BYO Claude
is enabled but offline."
  (let ((cat (scooter-request server "GET" (concat "/models" (and id (concat "?conversation=" (url-hexify-string id))))))
        (up (condition-case nil
                (not (memq (alist-get 'connected (scooter-request server "GET" "/remote-agent/status"))
                           '(nil :false)))
              (error t))))
    (cons (cons 'byocUp up) cat)))

(defun scooter-models-unavailable (catalog provider)
  "Why PROVIDER in CATALOG can't serve a run now, or nil."
  (and (equal provider "byoc") (not (alist-get 'byocUp catalog))
       "BYO Claude isn't connected"))

(defun scooter-models--providers (catalog model)
  "The provider tags offering MODEL in CATALOG."
  (append (alist-get (intern model) (alist-get 'providers catalog)) nil))

(defun scooter-models-default-label (catalog)
  "Name the model a run uses with nothing picked, from CATALOG."
  (let ((model (alist-get 'default catalog))
        (provider (alist-get 'defaultProvider catalog)))
    (cond ((null model) "Default")
          (provider (format "Default (%s, %s)" model (scooter-models-provider-label provider)))
          (t (format "Default (%s)" model)))))

(defun scooter-models-choices (catalog)
  "CATALOG's picks as (LABEL VALUE PROVIDER WHY), the default first.
VALUE is \"provider:model\" or a bare id, nil for the default; WHY says
why the pick is unavailable."
  (let* ((available (append (alist-get 'available catalog) nil))
         (tagged (seq-some (lambda (m) (scooter-models--providers catalog m)) available))
         (rows nil))
    (dolist (m available)
      (let ((tags (or (scooter-models--providers catalog m) (list (and tagged "other")))))
        (dolist (tag tags)
          (push (list m tag) rows))))
    (setq rows (nreverse rows))
    ;; By provider in first-seen order, the default's first and untagged
    ;; last, as the web picker groups them.
    (let* ((first (alist-get 'defaultProvider catalog))
           (tags (seq-uniq (mapcar #'cadr rows)))
           (tags (append (and (member first tags) (list first))
                         (seq-remove (lambda (tag) (member tag (list first "other"))) tags)
                         (and (member "other" tags) '("other")))))
      (setq rows (seq-mapcat (lambda (tag) (seq-filter (lambda (r) (equal (cadr r) tag)) rows)) tags)))
    (cons (list (scooter-models-default-label catalog) nil (alist-get 'defaultProvider catalog) nil)
          (mapcar (lambda (r)
                    (pcase-let ((`(,m ,tag) r))
                      (list (if (and tag (< 1 (seq-count (lambda (o) (equal (car o) m)) rows)))
                                (format "%s (%s)" m (scooter-models-provider-label tag))
                              m)
                            (if tag (concat tag ":" m) m)
                            tag
                            (scooter-models-unavailable catalog tag))))
                  rows))))

(defun scooter-models-read (catalog &optional prompt current)
  "Read a pick from CATALOG with PROMPT; nil means the default.
CURRENT, the conversation's model, is marked.  An unavailable pick is
refused with its reason."
  (let* ((choices (scooter-models-choices catalog))
         (hints (alist-get 'hints catalog))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      `(metadata
                        (display-sort-function . identity)
                        (cycle-sort-function . identity)
                        (group-function
                         . ,(lambda (label transform)
                              (if transform label
                                (let ((c (assoc label choices)))
                                  (if (cadr c) (scooter-models-provider-label (or (nth 2 c) "Models")) "Default")))))
                        (annotation-function
                         . ,(lambda (label)
                              (let* ((c (assoc label choices))
                                     (model (and (cadr c) (car (last (split-string (cadr c) ":")))))
                                     (why (nth 3 c)))
                                (concat (and current model (equal current model) "  [current]")
                                        (cond (why (concat "  unavailable: " why))
                                              ((and model (alist-get (intern model) hints))
                                               (concat "  " (alist-get (intern model) hints)))))))))
                    (complete-with-action action choices string pred))))
         (pick (assoc (completing-read (or prompt "Model: ") table nil t nil nil (caar choices))
                      choices)))
    (when (nth 3 pick)
      (user-error "%s: %s" (car pick) (nth 3 pick)))
    (cadr pick)))

(defun scooter-models-set (server id value)
  "Save VALUE, \"[provider:]model\", as conversation ID's model on SERVER."
  (condition-case err
      (scooter-request server "PATCH" (format "/conversations/%s/model" (url-hexify-string id))
                       `((model . ,value)))
    (scooter-http-error
     ;; The route's own 404 names the conversation; a bare one is a server
     ;; without the route.
     (if (and (string-match-p ": 404 " (cadr err)) (not (string-match-p "\"error\"" (cadr err))))
         (user-error "%s cannot switch models without a message: pick one in the Scooter shell" server)
       (signal (car err) (cdr err))))))

(defun scooter-models-default-value (catalog)
  "CATALOG's default as a pick, \"provider:model\" when it names one."
  (when-let* ((model (alist-get 'default catalog)))
    (if-let* ((provider (alist-get 'defaultProvider catalog)))
        (concat provider ":" model)
      model)))

(defun scooter-models-create (server &optional value oneshot)
  "Create an empty conversation on SERVER using VALUE, else its :model.
With ONESHOT, it is a one-shot.  Return the new conversation's id."
  (let* ((value (or value (scooter-server-get server :model)))
         (model (scooter-models-bare value))
         (body (and model `((model . ,model))))
         (id (alist-get 'id (if oneshot (scooter-oneshot-create server body)
                              (scooter-request server "POST" "/conversations" body)))))
    ;; Creation takes a bare id; the provider rides the switch route.
    (when (and value (string-search ":" value))
      (scooter-models-set server id value))
    id))

(defun scooter-models-bare (value)
  "VALUE's model id, without its provider."
  (and value (car (last (split-string value ":")))))

(provide 'scooter-models)
;;; scooter-models.el ends here
