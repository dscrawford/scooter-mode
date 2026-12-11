;;; scooter-grants.el --- A conversation's standing grants  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; `scooter-grants' shows what a conversation has already been allowed,
;; as the web Approvals tab does: the grants approving a card left behind
;; (a k8s namespace, an AWS role, a Databricks workspace, a permission
;; ask's "always"), each with its scope, who granted it, when, and when it
;; ends.  `k' revokes the grant at point, `e' extends or pins it, `v'
;; revives an ended one.  The contrib renders every title and scope, and
;; says which verbs this user may use; a verb they may not use says why
;; instead of being sent.
;;
;; Above the grants come the approval cards still waiting, each saying
;; whether you may approve it and, when not, why (the server's
;; can-approve answer).  Cards the server no longer has are left out.
;;
;; `scooter-grants-insert-sections' draws both into any `magit-section'
;; buffer, for a session view to embed.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'magit-section)
(require 'transient)
(require 'scooter-server)
(require 'scooter-http)
(require 'scooter-list)
(require 'scooter)
(require 'scooter-conversation)

(declare-function evil-set-initial-state "evil-core" (mode state))

(defcustom scooter-grants-tail-events 2000
  "How many of the conversation's latest events to search for waiting cards.
The server caps it at 2000; an older card that is still waiting is missed."
  :type 'integer
  :group 'scooter)

(defface scooter-grants-heading '((t :inherit (magit-section-heading bold)))
  "Face for the Grants and Waiting on approval headings."
  :group 'scooter)

(defface scooter-grants-blocked '((t :inherit warning))
  "Face for why you may not approve a card or use a grant's verb."
  :group 'scooter)

;;;; Wire data

(defun scooter-grants--path (id &rest parts)
  "Return conversation ID's API path, followed by PARTS, each URL-escaped."
  (mapconcat #'identity
             (cons (concat "/conversations/" (url-hexify-string id))
                   (mapcar #'url-hexify-string parts))
             "/"))

(defun scooter-grants--now ()
  "The time now, in epoch milliseconds."
  (truncate (* 1000 (float-time))))

(defun scooter-grants--live-p (grant now)
  "Non-nil when GRANT is active at NOW; one past its end counts as ended."
  (let-alist grant
    (and (equal .status "active") (or (null .expires_at) (> .expires_at now)))))

(defun scooter-grants-split (grants now)
  "Split GRANTS at NOW into (ACTIVE . INACTIVE), as the web Approvals tab does.
Active ones end soonest first, indefinite last; inactive ones newest first."
  (let* ((end (lambda (g) (or (alist-get 'expires_at g) 1.0e+INF)))
         (ended (lambda (g) (or (alist-get 'ended_at g) (alist-get 'expires_at g)
                                (alist-get 'granted_at g) 0)))
         (live (seq-filter (lambda (g) (scooter-grants--live-p g now)) grants))
         (dead (seq-remove (lambda (g) (scooter-grants--live-p g now)) grants)))
    (cons (sort live (lambda (a b) (< (funcall end a) (funcall end b))))
          (sort dead (lambda (a b) (> (funcall ended a) (funcall ended b)))))))

(defun scooter-grants-span (ms)
  "Format MS milliseconds as the two largest units: \"45m\", \"3h 5m\", \"2d 4h\"."
  (let ((mins (max 1 (round ms 60000))))
    (if (< mins 60) (format "%dm" mins)
      (let ((hours (/ mins 60)))
        (if (< hours 24)
            (if (zerop (% mins 60)) (format "%dh" hours) (format "%dh %dm" hours (% mins 60)))
          (let ((days (/ hours 24)))
            (if (zerop (% hours 24)) (format "%dd" days) (format "%dd %dh" days (% hours 24)))))))))

(defun scooter-grants-status-line (grant now)
  "When GRANT ends, or ended and why, at NOW; the web tab's wording."
  (let-alist grant
    (cond
     ((and (equal .status "active") (null .expires_at)) "Indefinite")
     ((and (equal .status "active") (> .expires_at now))
      (concat "Expires in " (scooter-grants-span (- .expires_at now))))
     ((equal .status "revoked")
      (let ((by (if .ended_by (concat " by " .ended_by) "")))
        (if .ended_at (format "Revoked%s %s ago" by (scooter-grants-span (- now .ended_at)))
          (concat "Revoked" by))))
     (.expires_at (format "Expired %s ago" (scooter-grants-span (- now .expires_at))))
     (t "Expired"))))

(defun scooter-grants--verb (grant verb)
  "GRANT's VERB entry, or nil when the grant doesn't offer it now."
  (seq-find (lambda (v) (equal (alist-get 'verb v) verb)) (alist-get 'verbs grant)))

(defun scooter-grants--allowed-p (verb)
  "Non-nil unless the server said this user may not use VERB."
  (not (eq (alist-get 'allowed verb) :false)))

(defun scooter-grants--refusal (verb)
  "Why this user may not use VERB, a grant's verb entry."
  (format "You can't %s this grant: only someone who could approve the original request can."
          (downcase (or (alist-get 'label verb) (alist-get 'verb verb)))))

(defun scooter-grants-pending (events)
  "The approval cards EVENTS raised and nothing settled since, oldest first.
Only contribs' cards, which carry `metadata.contrib', can be checked."
  (let (pending)
    (dolist (e events)
      (pcase (alist-get 'type e)
        ("RUN_FINISHED"
         (let ((outcome (alist-get 'outcome e)))
           (when (equal (alist-get 'type outcome) "interrupt")
             (dolist (in (alist-get 'interrupts outcome))
               (when (map-nested-elt in '(metadata contrib))
                 (setq pending (cons in (seq-remove (lambda (p) (equal (alist-get 'id p) (alist-get 'id in)))
                                                    pending))))))))
        ("PERMISSION_RESOLVED"
         (let ((id (alist-get 'toolCallId e)))
           (setq pending (seq-remove (lambda (p) (or (equal (alist-get 'id p) id)
                                                     (equal (alist-get 'toolCallId p) id)))
                                     pending))))))
    (nreverse pending)))

(defun scooter-grants-gone-p (answer)
  "Non-nil when a can-approve ANSWER says the card is gone."
  (or (eq (alist-get 'pending answer) :false)
      (equal (alist-get 'reason answer) "not_pending")))

(defun scooter-grants-blocked-reason (answer)
  "Why a can-approve ANSWER keeps this user from approving, or nil when it doesn't."
  (unless (or (null answer) (not (eq (alist-get 'canApprove answer) :false))
              (scooter-grants-gone-p answer))
    (pcase (alist-get 'reason answer)
      ("already_approved" "You already approved this; it is waiting on other approvers.")
      ("error" "Couldn't check your approval rights; g tries again.")
      (_ "You don't have permission to approve this; an admin must."))))

(defun scooter-grants--can-approve (server id card)
  "SERVER's can-approve answer for CARD in conversation ID; an error is a refusal."
  (let ((contrib (map-nested-elt card '(metadata contrib)))
        (request (or (map-nested-elt card '(metadata requestId)) (alist-get 'id card))))
    (condition-case nil
        (scooter-request server "GET" (scooter-grants--path id "approvals" contrib request "can-approve"))
      (scooter-http-error '((canApprove . :false) (reason . "error"))))))

(defun scooter-grants-fetch (server id)
  "Fetch conversation ID's grants and waiting cards from SERVER.
Returns (GRANTS . CARDS); each CARD is (INTERRUPT . CAN-APPROVE).  A part
the server refused is an error string."
  (cons (condition-case err
            (alist-get 'grants (scooter-request server "GET" (scooter-grants--path id "grants")))
          (scooter-http-error (error-message-string err)))
        (condition-case err
            (let ((events (alist-get 'events
                                     (scooter-request server "GET"
                                                      (format "%s?limit=%d" (scooter-grants--path id "tail")
                                                              scooter-grants-tail-events)))))
              (seq-remove (lambda (c) (scooter-grants-gone-p (cdr c)))
                          (mapcar (lambda (in) (cons in (scooter-grants--can-approve server id in)))
                                  (scooter-grants-pending events))))
          (scooter-http-error (error-message-string err)))))

;;;; Drawing

(defclass scooter-grants-section (magit-section) ())
(defclass scooter-grant-section (magit-section) ())
(defclass scooter-grants-card-section (magit-section) ())

(cl-defmethod magit-section-ident-value ((section scooter-grant-section))
  (alist-get 'id (oref section value)))

(cl-defmethod magit-section-ident-value ((section scooter-grants-card-section))
  (alist-get 'id (car (oref section value))))

(defun scooter-grants--time (ms)
  "Format epoch MS as a local date and time."
  (if ms (format-time-string "%F %R" (/ ms 1000.0)) "?"))

(defun scooter-grants--insert-grant (grant now)
  "Insert GRANT's row as at NOW."
  (let-alist grant
    (magit-insert-section (scooter-grant-section grant)
      (magit-insert-heading
        (format "  %-12s " .contrib)
        (propertize (or .title .id) 'font-lock-face 'bold)
        "  "
        (propertize (scooter-grants-status-line grant now)
                    'font-lock-face (if (scooter-grants--live-p grant now) 'success 'scooter-list-dim)))
      (when .scope
        (insert "      Scope: " (string-join .scope " · ") "\n"))
      (insert (propertize (format "      Granted by %s, %s\n" (or .granted_by "?")
                                  (scooter-grants--time .granted_at))
                          'font-lock-face 'scooter-list-dim))
      (when .parent_id
        (insert (propertize (format "      Revives %s\n" .parent_id) 'font-lock-face 'scooter-list-dim)))
      (dolist (v .verbs)
        (unless (scooter-grants--allowed-p v)
          (insert "      " (propertize (scooter-grants--refusal v) 'font-lock-face 'scooter-grants-blocked) "\n"))))))

(defun scooter-grants--insert-card (card)
  "Insert CARD, (INTERRUPT . CAN-APPROVE), a card still waiting."
  (let* ((in (car card))
         (message (car (split-string (or (alist-get 'message in) "") "\n")))
         (why (scooter-grants-blocked-reason (cdr card))))
    (magit-insert-section (scooter-grants-card-section card)
      (insert (format "  %-12s " (map-nested-elt in '(metadata contrib)))
              (if (string-empty-p message) (alist-get 'id in) message) "\n"
              "      "
              (if why (propertize why 'font-lock-face 'scooter-grants-blocked)
                (propertize "You may approve this; RET opens the shell." 'font-lock-face 'success))
              "\n"))))

(defun scooter-grants-insert-sections (server id &optional data)
  "Insert conversation ID's waiting cards and grants from SERVER.
DATA is what `scooter-grants-fetch' returned, fetched when nil."
  (pcase-let ((`(,grants . ,cards) (or data (scooter-grants-fetch server id)))
              (now (scooter-grants--now)))
    (when (or (stringp cards) cards)
      (magit-insert-section (scooter-grants-section 'cards)
        (magit-insert-heading (propertize "Waiting on approval" 'font-lock-face 'scooter-grants-heading))
        (if (stringp cards) (insert "  " (propertize cards 'font-lock-face 'error) "\n")
          (mapc #'scooter-grants--insert-card cards))
        (insert "\n")))
    (magit-insert-section (scooter-grants-section 'grants)
      (magit-insert-heading (propertize "Grants" 'font-lock-face 'scooter-grants-heading))
      (cond
       ((stringp grants) (insert "  " (propertize grants 'font-lock-face 'error) "\n"))
       ((null grants)
        (insert (propertize "  Nothing granted: approving a card that leaves access behind adds one.\n"
                            'font-lock-face 'scooter-list-dim)))
       (t (pcase-let ((`(,active . ,inactive) (scooter-grants-split grants now)))
            (if active (dolist (g active) (scooter-grants--insert-grant g now))
              (insert (propertize "  No active grants.\n" 'font-lock-face 'scooter-list-dim)))
            (when inactive
              (magit-insert-section (scooter-grants-section 'inactive t)
                (magit-insert-heading
                  (propertize (format "  Inactive  %d" (length inactive)) 'font-lock-face 'scooter-list-dim))
                (dolist (g inactive) (scooter-grants--insert-grant g now))))))))))

;;;; Buffer

(defvar-local scooter-grants--conversation nil
  "(SERVER ID) of the conversation this buffer shows.")

(defun scooter-grants--render (data)
  "Redraw this buffer from DATA, keeping point on the same row."
  (pcase-let ((`(,server ,id) scooter-grants--conversation)
              (inhibit-read-only t)
              (pos (point))
              (here (when-let* ((s (magit-current-section))) (magit-section-ident s))))
    (erase-buffer)
    (magit-insert-section (root)
      (scooter-grants-insert-sections server id data))
    (let ((magit-section-cache-visibility nil))
      (magit-section-show magit-root-section))
    (let ((s (and here (magit-get-section here))))
      (goto-char (if s (oref s start) (min pos (point-max)))))))

(defun scooter-grants-refresh ()
  "Fetch this conversation's grants and waiting cards again."
  (interactive)
  (pcase-let ((`(,server ,id) (or scooter-grants--conversation (user-error "Not a grants buffer"))))
    (scooter-grants--render (scooter-grants-fetch server id))))

(defun scooter-grants--conversation-here ()
  "(SERVER ID) of this buffer's conversation, or of the one picked as usual."
  (or scooter-grants--conversation (scooter-conversation-target current-prefix-arg)))

(defun scooter-grants--at-point ()
  "The grant at point, or signal."
  (let ((s (magit-current-section)))
    (while (and s (not (cl-typep s 'scooter-grant-section))) (setq s (oref s parent)))
    (if s (oref s value) (user-error "No grant here"))))

(defun scooter-grants--usable (grant verb)
  "GRANT's VERB entry if this user may use it, else signal why not."
  (let ((v (or (scooter-grants--verb grant verb)
               (user-error "This grant can't %s now" verb))))
    (unless (scooter-grants--allowed-p v) (user-error "%s" (scooter-grants--refusal v)))
    v))

(defun scooter-grants--act (grant verb &optional minutes)
  "Run VERB on GRANT, with MINUTES for extend and revive, then refresh."
  (pcase-let ((`(,server ,id) (scooter-grants--conversation-here)))
    (condition-case err
        (scooter-request server "POST"
                         (scooter-grants--path id "grants" (alist-get 'contrib grant) (alist-get 'id grant) verb)
                         (if minutes `((minutes . ,minutes)) '()))
      (scooter-http-error (user-error "Scooter: %s" (error-message-string err))))
    (message "Scooter: %s: %s" (alist-get 'title grant) verb)
    (when scooter-grants--conversation (scooter-grants-refresh))))

(defun scooter-grants--read-minutes (verb prompt &optional pin)
  "Read one of VERB's preset durations with PROMPT; PIN adds \"Indefinite\".
Returns minutes, or the symbol `pin'."
  (let* ((table (append (mapcar (lambda (m) (cons (concat "+" (scooter-grants-span (* m 60000))) m))
                                (alist-get 'presets_minutes verb))
                        (and pin '(("Indefinite" . pin)))))
         (choice (completing-read prompt (mapcar #'car table) nil t)))
    (cdr (assoc choice table))))

(defun scooter-grants-revoke (grant)
  "Revoke GRANT, the grant at point, after confirming.
The agent is told its access changed, and a card it raised under it is
withdrawn everywhere, the shell included."
  (interactive (list (scooter-grants--at-point)))
  (scooter-grants--usable grant "revoke")
  (when (yes-or-no-p (format "Revoke %s? The agent loses this access now. " (alist-get 'title grant)))
    (scooter-grants--act grant "revoke")))

(defun scooter-grants-extend (grant)
  "Extend GRANT, the grant at point, by a preset, or make it indefinite."
  (interactive (list (scooter-grants--at-point)))
  (let* ((extend (scooter-grants--verb grant "extend"))
         (pin (let ((p (scooter-grants--verb grant "pin"))) (and p (scooter-grants--allowed-p p))))
         (_ (unless (or extend pin) (user-error "This grant can't be extended now")))
         (_ (when extend (scooter-grants--usable grant "extend")))
         (choice (scooter-grants--read-minutes extend (format "Extend %s by: " (alist-get 'title grant)) pin)))
    (if (eq choice 'pin) (scooter-grants--act grant "pin")
      (scooter-grants--act grant "extend" choice))))

(defun scooter-grants-revive (grant)
  "Revive GRANT, an ended grant at point, as a new grant for a preset time."
  (interactive (list (scooter-grants--at-point)))
  (let ((v (scooter-grants--usable grant "revive")))
    (scooter-grants--act grant "revive"
                         (scooter-grants--read-minutes v (format "Revive %s for: " (alist-get 'title grant))))))

(defun scooter-grants-visit ()
  "Open this conversation's shell, where a waiting card can be answered."
  (interactive)
  (pcase-let ((`(,server ,id) (scooter-grants--conversation-here)))
    (scooter-open server id)))

(defvar-keymap scooter-grants-mode-map
  :doc "Keymap for `scooter-grants-mode'."
  :parent magit-section-mode-map
  "RET" #'scooter-grants-visit
  "k" #'scooter-grants-revoke
  "e" #'scooter-grants-extend
  "v" #'scooter-grants-revive
  "g" #'scooter-grants-refresh
  "?" #'scooter-grants-dispatch)

(define-derived-mode scooter-grants-mode magit-section-mode "Scooter Grants"
  "A Scooter conversation's standing grants and the cards waiting on approval."
  (setq-local revert-buffer-function (lambda (&rest _) (scooter-grants-refresh))))

(with-eval-after-load 'evil
  (evil-set-initial-state 'scooter-grants-mode 'emacs))

;;;###autoload (autoload 'scooter-grants-dispatch "scooter-grants" nil t)
(transient-define-prefix scooter-grants-dispatch ()
  "Commands for a conversation's grants."
  [["Grant at point"
    ("k" "Revoke" scooter-grants-revoke)
    ("e" "Extend or make indefinite" scooter-grants-extend)
    ("v" "Revive" scooter-grants-revive)]
   ["Conversation"
    ("RET" "Open shell" scooter-grants-visit)
    ("g" "Refresh" scooter-grants-refresh)
    ("S" "More Scooter commands" scooter-dispatch)]])

;;;###autoload
(defun scooter-grants (server id)
  "Show SERVER's conversation ID's grants and the cards waiting on approval.
In a Scooter shell, `scooter-list' or `scooter-kanban', act on that
conversation; with a prefix argument, pick one."
  (interactive (scooter-conversation-target current-prefix-arg))
  (let ((buf (get-buffer-create
              (format "*Scooter grants: %s@%s*" (or (scooter--title-of server id) id) server))))
    (with-current-buffer buf
      (scooter-grants-mode)
      (setq scooter-grants--conversation (list server id))
      (scooter-grants-refresh))
    (pop-to-buffer buf)))

(provide 'scooter-grants)
;;; scooter-grants.el ends here
