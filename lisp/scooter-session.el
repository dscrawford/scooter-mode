;;; scooter-session.el --- One conversation's Session and Approvals  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; `scooter-session' shows what the web UI's Session and Approvals tabs
;; show for one conversation: its sandbox, model, owner, usage, web
;; services, links and chats, then the requests waiting on you, the ones
;; answered lately and the grants left standing.  Approve or deny a
;; request on its row.  An answer goes to Scooter as the web UI's does,
;; so an open Scooter shell withdraws its own copy of the request.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'browse-url)
(require 'url-util)
(require 'magit-section)
(require 'transient)
(require 'scooter-server)
(require 'scooter-http)
(require 'scooter-list)
(require 'scooter-conversation)

(defvar scooter-auth-quiet)
(declare-function evil-set-initial-state "evil-core" (mode state))

(defface scooter-session-heading '((t :inherit magit-section-heading))
  "Face for the Session and Approvals headings."
  :group 'scooter)

(defcustom scooter-session-recent-decisions 5
  "How many answered requests the Approvals section lists."
  :type 'natnum
  :group 'scooter)

;;;; The event log

(defun scooter-session-fold (events)
  "Fold a conversation's EVENTS into what the Approvals section shows.
Return a plist: :pending, the requests still waiting, oldest first;
:decided, (REQUEST . OPTION-ID) for the answered ones, newest first,
OPTION-ID nil when dismissed; :usage, (USED . WINDOW) context tokens.
A request opens when a run finishes waiting on it and stays open until
its PERMISSION_RESOLVED, across runs, as agent-host tracks it."
  (let ((open nil) (decided nil) (usage nil))
    (dolist (ev events)
      (pcase (alist-get 'type ev)
        ("RUN_FINISHED"
         (let ((outcome (alist-get 'outcome ev)))
           (when (equal (alist-get 'type outcome) "interrupt")
             (dolist (intr (alist-get 'interrupts outcome))
               (let ((id (alist-get 'id intr)))
                 (setq open (append (seq-remove (lambda (o) (equal (car o) id)) open)
                                    (list (cons id intr)))))))))
        ("PERMISSION_RESOLVED"
         (let* ((id (alist-get 'toolCallId ev))
                (intr (cdr (assoc id open))))
           (when intr
             (setq open (seq-remove (lambda (o) (equal (car o) id)) open))
             (push (cons intr (alist-get 'optionId ev)) decided))))
        ("CONTEXT_USAGE"
         (setq usage (cons (alist-get 'usedTokens ev) (alist-get 'contextWindow ev))))))
    (list :pending (mapcar #'cdr open) :decided decided :usage usage)))

(defun scooter-session--history (server id)
  "Return SERVER's conversation ID's event log, or nil when unreadable."
  (condition-case nil
      (alist-get 'events (scooter-request server "GET" (scooter-conversation--path id "/history")))
    (scooter-http-error nil)))

;;;; Requests

(defun scooter-session-options (intr)
  "Return INTR's answer options."
  (map-nested-elt intr '(metadata options)))

(defun scooter-session--option (intr prefix)
  "Return INTR's only option whose kind starts with PREFIX, or nil."
  (let ((found (seq-filter (lambda (o) (string-prefix-p prefix (or (alist-get 'kind o) "")))
                           (scooter-session-options intr))))
    (and (= (length found) 1) (car found))))

(defun scooter-session-approve-option (intr)
  "Return INTR's approve option: its one allow when it also has a reject."
  (and (scooter-session--option intr "reject")
       (scooter-session--option intr "allow")))

(defun scooter-session-deny-option (intr)
  "Return INTR's deny option, or nil when it has none."
  (scooter-session--option intr "reject"))

(defun scooter-session-question-p (intr)
  "Non-nil when INTR asks questions, which only a shell or the web UI answers."
  (equal (map-nested-elt intr '(metadata kind)) "ask-user.questions"))

(defun scooter-session--approval (intr)
  "Return (CONTRIB . REQUEST-ID) when a contrib owns INTR, else nil."
  (let ((meta (alist-get 'metadata intr)))
    (when-let* ((contrib (alist-get 'contrib meta))
                ((stringp contrib))
                ((not (string-empty-p contrib))))
      (cons contrib (let ((rid (alist-get 'requestId meta)))
                      (if (and (stringp rid) (not (string-empty-p rid))) rid (alist-get 'id intr)))))))

(defun scooter-session--can-approve (server id intr)
  "Ask SERVER whether you may approve INTR on conversation ID.
Return the reply, or nil when no contrib owns INTR or the server can't say."
  (when-let* ((approval (scooter-session--approval intr)))
    (condition-case nil
        (scooter-request server "GET"
                         (scooter-conversation--path
                          id (format "/approvals/%s/%s/can-approve"
                                     (url-hexify-string (car approval))
                                     (url-hexify-string (cdr approval)))))
      (scooter-http-error '((canApprove . :false) (reason . "error"))))))

(defun scooter-session-answer-request (server id intr option-id)
  "Answer SERVER's conversation ID's request INTR with OPTION-ID."
  (scooter-request server "POST"
                   (scooter-conversation--path
                    id (concat "/permission/" (url-hexify-string (alist-get 'id intr))))
                   `((optionId . ,option-id))))

;;;; Fetching

(defun scooter-session--get (server path)
  "GET PATH on SERVER, or nil when the server has none."
  (condition-case nil (scooter-request server "GET" path)
    (scooter-http-error nil)))

(defun scooter-session-fetch (server id)
  "Read everything the buffer shows for SERVER's conversation ID, as a plist."
  (let* ((conv (scooter-request server "GET" (scooter-conversation--path id)))
         (fold (scooter-session-fold (scooter-session--history server id)))
         (pending (mapcar (lambda (intr)
                            (cons intr (scooter-session--can-approve server id intr)))
                          (plist-get fold :pending))))
    (list :conv conv
          :resources (scooter-session--get server (scooter-conversation--path id "/resources"))
          :sizes (scooter-session--get server "/sandbox-sizes")
          :services (and (equal (alist-get 'status conv) "running")
                         (ignore-errors (scooter-conversation--services server id)))
          :links (alist-get 'links (scooter-session--get server (scooter-conversation--path id "/links")))
          :chats (alist-get 'sessions (scooter-session--get server (scooter-conversation--path id "/sessions")))
          :usage (plist-get fold :usage)
          ;; A request its contrib has dropped can't be answered: the web
          ;; UI hides it too.
          :pending (seq-remove (lambda (p) (eq (alist-get 'pending (cdr p)) :false)) pending)
          :decided (seq-take (plist-get fold :decided) scooter-session-recent-decisions)
          :grants (alist-get 'grants (scooter-session--get server (scooter-conversation--path id "/grants"))))))

;;;; Approvals on the board

(defvar scooter-session--counts (make-hash-table :test #'equal)
  "(SERVER . ID) to (STAMP . COUNT): pending requests as last read.")

(defun scooter-session-approval-count (server conv)
  "Return how many requests SERVER's conversation CONV has waiting.
Only a conversation waiting on you is read, once per change to it."
  (if (not (alist-get 'awaitingInputAt conv)) 0
    (let* ((key (cons server (alist-get 'id conv)))
           (stamp (list (alist-get 'awaitingInputAt conv) (alist-get 'lastActivityAt conv)))
           (hit (gethash key scooter-session--counts)))
      (if (equal (car hit) stamp) (cdr hit)
        (let ((n (length (plist-get (scooter-session-fold
                                     (scooter-session--history server (alist-get 'id conv)))
                                    :pending))))
          (puthash key (cons stamp n) scooter-session--counts)
          n)))))

(defun scooter-session-approvals-summary (n)
  "Describe N waiting requests, or nil when none."
  (and (> n 0) (format "%d approval%s waiting" n (if (= n 1) "" "s"))))

;;;; Rendering

(defclass scooter-session-request-section (magit-section)
  ((can :initarg :can :initform nil)))
(defclass scooter-session-service-section (magit-section) ())
(defclass scooter-session-link-section (magit-section) ())
(defclass scooter-session-chat-section (magit-section) ())
(defclass scooter-session-grant-section (magit-section) ())

(cl-defmethod magit-section-ident-value ((section scooter-session-request-section))
  "Identify SECTION by its request id."
  (alist-get 'id (oref section value)))

(defvar-local scooter-session--server nil "This buffer's server.")
(defvar-local scooter-session--id nil "This buffer's conversation id.")
(defvar-local scooter-session--stream nil "The change stream this buffer follows.")
(defvar-local scooter-session--refresh-timer nil "Pending debounced refresh.")

(defun scooter-session--line (label value)
  "Insert LABEL and VALUE as a details line, nothing when VALUE is empty."
  (scooter-list--insert-detail label value))

(defun scooter-session--size (resources sizes)
  "Describe the sandbox size from RESOURCES and the SIZES presets."
  (let* ((limits (map-nested-elt resources '(resources limits)))
         (cpu (alist-get 'cpu limits))
         (memory (alist-get 'memory limits))
         (gpu (alist-get 'gpu limits))
         (preset (car (seq-find (lambda (s) (and cpu (equal (alist-get 'cpu (cdr s)) cpu)
                                                 (equal (alist-get 'memory (cdr s)) memory)))
                                (alist-get 'sizes sizes)))))
    (if (not cpu) "default"
      (concat (if preset (format "%s: " preset) "")
              (format "%s CPU, %s" cpu memory)
              (if (and (numberp gpu) (> gpu 0)) (format ", %s GPU" gpu) "")))))

(defun scooter-session--restart-note (resources)
  "Say what a restart would pick up, from RESOURCES."
  (let ((p (alist-get 'pendingRestart resources)))
    (string-join (delq nil (list (and (alist-get 'image p) "new image")
                                 (and (eq (alist-get 'size p) t) "new size")
                                 (and (eq (alist-get 'env p) t) "new settings")
                                 (and (alist-get 'template p) "new pod template")))
                 ", ")))

(defun scooter-session--usage (usage)
  "Describe USAGE, (USED . WINDOW) context tokens."
  (pcase usage
    (`(,(and used (pred numberp)) . ,(and window (pred numberp)))
     (if (> window 0)
         (format "%d%% of context (%s / %s tokens)" (round (* 100.0 (/ (float used) window)))
                 (file-size-human-readable used 'si) (file-size-human-readable window 'si))
       ""))
    (_ "")))

(defun scooter-session--insert-session (data)
  "Insert the Session section from DATA."
  (let* ((conv (plist-get data :conv))
         (resources (plist-get data :resources)))
    (magit-insert-section (session)
      (magit-insert-heading (propertize "Session" 'font-lock-face 'scooter-session-heading))
      (scooter-session--line "state" (scooter-list--state conv))
      (scooter-session--line "owner" (alist-get 'owner conv))
      (scooter-session--line "model" (or (alist-get 'model conv) "(default)"))
      (scooter-session--line "visibility" (or (alist-get 'visibility conv) "shared"))
      (scooter-session--line "size" (scooter-session--size resources (plist-get data :sizes)))
      (let ((ws (alist-get 'workspace resources)))
        (scooter-session--line "workspace"
                               (and ws (concat (alist-get 'requested ws)
                                               (if-let* ((cap (alist-get 'capacity ws)))
                                                   (format " (%s on disk)" cap) "")))))
      (let ((note (scooter-session--restart-note resources)))
        (unless (string-empty-p note)
          (scooter-session--line "restart" (propertize (concat note " on restart") 'font-lock-face 'warning))))
      (scooter-session--line "usage" (scooter-session--usage (plist-get data :usage)))
      (insert "\n")
      (magit-insert-section (services)
        (magit-insert-heading (format "  Services (%d)" (length (plist-get data :services))))
        (if (not (equal (alist-get 'status conv) "running"))
            (insert (propertize "     The sandbox isn't running; start it to reach its services.\n"
                                'font-lock-face 'scooter-list-dim))
          (dolist (s (plist-get data :services))
            (magit-insert-section (scooter-session-service-section s)
              (scooter-list--insert-detail
               (or (alist-get 'displayName s) (alist-get 'name s))
               (if (eq (alist-get 'running s) t) "running" "stopped")
               (propertize (alist-get 'url s) 'font-lock-face 'link))))))
      (magit-insert-section (links)
        (magit-insert-heading (format "  Links (%d)" (length (plist-get data :links))))
        (dolist (link (plist-get data :links))
          (magit-insert-section (scooter-session-link-section link)
            (scooter-list--insert-detail (or (alist-get 'source link) "")
                                         (scooter-conversation-link-label link)))))
      (when-let* ((chats (plist-get data :chats)))
        (magit-insert-section (chats)
          (magit-insert-heading (format "  Chats (%d)" (length chats)))
          (dolist (chat chats)
            (magit-insert-section (scooter-session-chat-section chat)
              (scooter-list--insert-detail (or (alist-get 'status chat) "")
                                           (or (alist-get 'title chat) (alist-get 'id chat)))))))
      (insert "\n"))))

(defun scooter-session--option-name (intr option-id)
  "Return the name INTR gives OPTION-ID."
  (or (alist-get 'name (seq-find (lambda (o) (equal (alist-get 'optionId o) option-id))
                                 (scooter-session-options intr)))
      option-id))

(defun scooter-session--title (intr)
  "Return INTR's one-line title."
  (car (split-string (or (alist-get 'message intr) "The agent needs your choice") "\n")))

(defun scooter-session--insert-request (intr can)
  "Insert pending request INTR; CAN is its can-approve reply."
  (let ((blocked (eq (alist-get 'canApprove can) :false)))
    (magit-insert-section (scooter-session-request-section intr nil :can can)
      (magit-insert-heading
        (concat "  " (propertize "!" 'font-lock-face 'scooter-list-awaiting) " "
                (propertize (scooter-session--title intr) 'font-lock-face 'bold)
                (when-let* ((contrib (car (scooter-session--approval intr))))
                  (propertize (format "  %s" contrib) 'font-lock-face 'scooter-list-dim))))
      (insert "     "
              (cond
               ((scooter-session-question-p intr)
                (propertize "Questions: answer them in the shell (o) or the web UI (w)"
                            'font-lock-face 'scooter-list-dim))
               (blocked
                (propertize (format "You can't approve this%s"
                                    (if-let* ((r (alist-get 'reason can))) (format " (%s)" r) ""))
                            'font-lock-face 'scooter-list-dim))
               (t
                (string-join
                 (delq nil (list (and (scooter-session-approve-option intr) "[a] Approve")
                                 (and (scooter-session-deny-option intr) "[d] Deny")
                                 (format "[RET] %s"
                                         (mapconcat (lambda (o) (alist-get 'name o))
                                                    (scooter-session-options intr) " / "))))
                 "  ")))
              "\n")
      (let ((body (string-trim (or (alist-get 'message intr) ""))))
        (when (string-search "\n" body)
          (dolist (line (cdr (split-string body "\n")))
            (insert "     " line "\n")))))))

(defun scooter-session-span (ms)
  "Format MS milliseconds as the web UI does: \"45m\", \"3h 5m\", \"2d 4h\"."
  (let* ((mins (max 1 (round ms 60000)))
         (hours (/ mins 60))
         (days (/ hours 24)))
    (cond ((< mins 60) (format "%dm" mins))
          ((< hours 24) (if (zerop (% mins 60)) (format "%dh" hours)
                          (format "%dh %dm" hours (% mins 60))))
          (t (if (zerop (% hours 24)) (format "%dd" days)
               (format "%dd %dh" days (% hours 24)))))))

(defun scooter-session-grant-status (grant &optional now)
  "Describe when GRANT ends, or ended, as the web UI words it, at epoch ms NOW."
  (let* ((now (or now (* 1000 (float-time))))
         (expires (alist-get 'expires_at grant))
         (ended (alist-get 'ended_at grant))
         (by (alist-get 'ended_by grant)))
    (pcase (alist-get 'status grant)
      ((and "active" (guard (null expires))) "Indefinite")
      ((and "active" (guard (> expires now)))
       (format "Expires in %s" (scooter-session-span (- expires now))))
      ("revoked" (concat "Revoked" (if by (concat " by " by) "")
                         (if ended (format " %s ago" (scooter-session-span (- now ended))) "")))
      (_ (if expires (format "Expired %s ago" (scooter-session-span (- now expires))) "Expired")))))

(defun scooter-session--insert-approvals (data)
  "Insert the Approvals section from DATA."
  (let ((pending (plist-get data :pending)))
    (magit-insert-section (approvals)
      (magit-insert-heading
        (propertize "Approvals" 'font-lock-face 'scooter-session-heading)
        (if pending (propertize (format " (%d)" (length pending)) 'font-lock-face 'scooter-list-awaiting) ""))
      (if (null pending)
          (insert (propertize "  No pending approvals.\n" 'font-lock-face 'scooter-list-dim))
        (pcase-dolist (`(,intr . ,can) pending)
          (scooter-session--insert-request intr can)))
      (when-let* ((decided (plist-get data :decided)))
        (insert "\n")
        (magit-insert-section (decided)
          (magit-insert-heading "  Recent decisions")
          (pcase-dolist (`(,intr . ,option) decided)
            (scooter-list--insert-detail
             (if option (scooter-session--option-name intr option) "dismissed")
             (scooter-session--title intr)))))
      (insert "\n")
      (magit-insert-section (grants)
        (magit-insert-heading (format "  Grants (%d)" (length (plist-get data :grants))))
        (if (null (plist-get data :grants))
            (insert (propertize "     No grants.\n" 'font-lock-face 'scooter-list-dim))
          (dolist (grant (plist-get data :grants))
            (magit-insert-section (scooter-session-grant-section grant)
              (scooter-list--insert-detail
               (or (alist-get 'contrib grant) "")
               (concat (or (alist-get 'title grant) (alist-get 'id grant)) "  "
                       (propertize (scooter-session-grant-status grant) 'font-lock-face 'scooter-list-dim)))))))
      (insert "\n"))))

(defun scooter-session--render (server data)
  "Render DATA for SERVER's conversation."
  (let ((inhibit-read-only t)
        (pos (point))
        (conv (plist-get data :conv)))
    (erase-buffer)
    (magit-insert-section (scooter-session-root)
      (magit-insert-heading
        (propertize (or (alist-get 'title conv) (alist-get 'id conv)) 'font-lock-face 'scooter-list-server)
        (propertize (format "  %s" server) 'font-lock-face 'scooter-list-dim))
      (insert "\n")
      (scooter-session--insert-session data)
      (scooter-session--insert-approvals data))
    (goto-char (min pos (point-max)))))

;;;; Commands

(defun scooter-session-refresh ()
  "Read the conversation again and redraw."
  (interactive)
  (scooter-session--render scooter-session--server
                           (scooter-session-fetch scooter-session--server scooter-session--id)))

(defun scooter-session--request-at-point ()
  "Return the section of the pending request at point, or signal."
  (let ((s (magit-current-section)))
    (while (and s (not (cl-typep s 'scooter-session-request-section)))
      (setq s (oref s parent)))
    (or s (user-error "No pending approval here"))))

(defun scooter-session--check-answerable (section)
  "Signal a `user-error' unless you can answer the request in SECTION here."
  (when (scooter-session-question-p (oref section value))
    (user-error "Answer questions in the shell (o) or the web UI (w)"))
  (when (eq (alist-get 'canApprove (oref section can)) :false)
    (user-error "You can't approve this request%s"
                (if-let* ((r (alist-get 'reason (oref section can)))) (format " (%s)" r) ""))))

(defun scooter-session--answer (section option)
  "Answer the request in SECTION with OPTION, an option alist."
  (let ((intr (oref section value)))
    (scooter-session--check-answerable section)
    (scooter-session-answer-request scooter-session--server scooter-session--id
                                    intr (alist-get 'optionId option))
    (message "Scooter: %s" (alist-get 'name option))
    (scooter-session-refresh)))

(defun scooter-session-approve ()
  "Approve the request at point."
  (interactive)
  (let ((section (scooter-session--request-at-point)))
    (scooter-session--answer section (or (scooter-session-approve-option (oref section value))
                                         (user-error "Not a yes-or-no request; RET picks an answer")))))

(defun scooter-session-deny ()
  "Deny the request at point."
  (interactive)
  (let ((section (scooter-session--request-at-point)))
    (scooter-session--answer section (or (scooter-session-deny-option (oref section value))
                                         (user-error "This request can't be denied; RET picks an answer")))))

(defun scooter-session-answer ()
  "Pick an answer for the request at point."
  (interactive)
  (let* ((section (scooter-session--request-at-point))
         (intr (oref section value))
         (table (mapcar (lambda (o) (cons (alist-get 'name o) o)) (scooter-session-options intr))))
    (scooter-session--check-answerable section)
    (unless table (user-error "This request has no answers to pick from"))
    (scooter-session--answer
     section (cdr (assoc (completing-read (concat (scooter-session--title intr) " ") table nil t) table)))))

(defun scooter-session-visit ()
  "Act on the row at point: answer a request, open a service, link or chat."
  (interactive)
  (let ((s (magit-current-section)))
    (cond
     ((cl-typep s 'scooter-session-request-section) (scooter-session-answer))
     ((cl-typep s 'scooter-session-service-section) (browse-url (alist-get 'url (oref s value))))
     ((cl-typep s 'scooter-session-link-section)
      (browse-url (or (alist-get 'url (oref s value)) (user-error "This link has no URL"))))
     ((cl-typep s 'scooter-session-chat-section)
      (scooter-open scooter-session--server (alist-get 'id (oref s value))))
     (t (magit-section-toggle s)))))

(defun scooter-session-open-shell ()
  "Open this conversation in a Scooter shell."
  (interactive)
  (scooter-open scooter-session--server scooter-session--id))

(defun scooter-session-browse ()
  "Open this conversation in the browser."
  (interactive)
  (browse-url (scooter-server-url scooter-session--server (format "/chat/%s" scooter-session--id))))

(defvar-keymap scooter-session-mode-map
  :doc "Keymap for `scooter-session-mode'."
  :parent magit-section-mode-map
  "RET" #'scooter-session-visit
  "a" #'scooter-session-approve
  "d" #'scooter-session-deny
  "o" #'scooter-session-open-shell
  "w" #'scooter-session-browse
  "m" #'scooter-sandbox
  "v" #'scooter-web-services
  "l" #'scooter-links
  "g" #'scooter-session-refresh
  "?" #'scooter-session-dispatch)

(define-derived-mode scooter-session-mode magit-section-mode "Scooter Session"
  "One Scooter conversation's session and the approvals waiting on you."
  (setq-local revert-buffer-function (lambda (&rest _) (scooter-session-refresh)))
  (add-hook 'kill-buffer-hook #'scooter-session--stop-stream nil t))

(with-eval-after-load 'evil
  (evil-set-initial-state 'scooter-session-mode 'emacs))

(transient-define-prefix scooter-session-dispatch ()
  "Commands for a conversation's session and approvals."
  [["Approval at point"
    ("a" "Approve" scooter-session-approve)
    ("d" "Deny" scooter-session-deny)
    ("RET" "Pick an answer / open the row" scooter-session-visit)]
   ["Conversation"
    ("o" "Open shell" scooter-session-open-shell)
    ("w" "Open in browser" scooter-session-browse)
    ("m" "Sandbox…" scooter-sandbox)
    ("v" "Web services" scooter-web-services)
    ("l" "Links" scooter-links)
    ("g" "Refresh" scooter-session-refresh)]])

;;;; Live updates

(defun scooter-session--schedule-refresh (buf)
  "Refresh BUF soon, coalescing bursts."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (unless (timerp scooter-session--refresh-timer)
        (setq scooter-session--refresh-timer
              (run-at-time 1 nil (lambda ()
                                   (when (buffer-live-p buf)
                                     (with-current-buffer buf
                                       (setq scooter-session--refresh-timer nil)
                                       (ignore-errors (scooter-session-refresh)))))))))))

(defun scooter-session-frame-p (frame id)
  "Non-nil when change FRAME concerns conversation ID."
  (or (equal (alist-get 'id frame) id)
      (equal (map-nested-elt frame '(conversation id)) id)))

(defun scooter-session--follow (buf)
  "Refresh BUF when its conversation changes, reconnecting while BUF lives."
  (when (buffer-live-p buf)
    (let* ((server (buffer-local-value 'scooter-session--server buf))
           (id (buffer-local-value 'scooter-session--id buf))
           (proc (ignore-errors
                   (let ((scooter-auth-quiet t))
                     (scooter-http-stream server "/conversations/events"
                                          (lambda (frame)
                                            (when (scooter-session-frame-p frame id)
                                              (scooter-session--schedule-refresh buf))))))))
      (if (not proc)
          (run-at-time 10 nil #'scooter-session--follow buf)
        (set-process-sentinel proc (lambda (_p _e)
                                     (when (buffer-live-p buf)
                                       (run-at-time 10 nil #'scooter-session--follow buf))))
        (with-current-buffer buf (setq scooter-session--stream proc))))))

(defun scooter-session--stop-stream ()
  "Stop this buffer's change stream."
  (when (process-live-p scooter-session--stream)
    (set-process-sentinel scooter-session--stream #'ignore)
    (delete-process scooter-session--stream))
  (setq scooter-session--stream nil))

;;;###autoload
(defun scooter-session (server id)
  "Show SERVER's conversation ID's session and the approvals waiting on you.
In a Scooter shell, `scooter-list' or `scooter-kanban', show that
conversation; with a prefix argument, pick one."
  (interactive (scooter-conversation-target current-prefix-arg))
  (let* ((data (scooter-session-fetch server id))
         (conv (plist-get data :conv))
         (buf (get-buffer-create (format "*scooter-session: %s*"
                                         (scooter-slug (alist-get 'title conv) id)))))
    (with-current-buffer buf
      (unless (derived-mode-p 'scooter-session-mode) (scooter-session-mode))
      (setq scooter-session--server server
            scooter-session--id id)
      (scooter-session--render server data)
      (unless (process-live-p scooter-session--stream)
        (scooter-session--follow buf)))
    (pop-to-buffer buf)))

(provide 'scooter-session)
;;; scooter-session.el ends here
