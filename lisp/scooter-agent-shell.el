;;; scooter-agent-shell.el --- Chat with Scooter through agent-shell  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Each server becomes an agent-shell agent that runs `scooter acp'.  The
;; bridge asks this Emacs for auth headers through emacsclient, so login and
;; refresh stay in `scooter-auth'.  In a Scooter shell, `find-file' starts in
;; the conversation's sandbox over Tramp, and /workspace paths in the shell
;; open the sandbox file.  A shell on a one-shot says so in its header, and
;; goes read-only when the bridge reports the conversation deleted.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'server)
(require 'scooter-server)
(require 'scooter-auth)
(require 'scooter-http)
(require 'scooter-install)
(require 'scooter-list)
(require 'scooter-oneshot)
(require 'scooter-diagram)
(require 'scooter-connections)

(declare-function agent-shell-make-agent-config "agent-shell")
(declare-function agent-shell-start "agent-shell")
(declare-function agent-shell--make-acp-client "agent-shell")
(declare-function agent-shell--format-buffer-name "agent-shell")
(declare-function agent-shell--project-name "agent-shell")
(declare-function agent-shell-subscribe-to "agent-shell")
(declare-function agent-shell--shutdown "agent-shell")
(declare-function agent-shell--update-header-and-mode-line "agent-shell")
(declare-function agent-shell--update-fragment "agent-shell")
(declare-function agent-shell--send-permission-response "agent-shell")
(declare-function scooter-tramp-file-name "scooter-tramp")
(defvar agent-shell-agent-configs)
(defvar agent-shell--state)
(defvar agent-shell-elicitation--experimental-feature-enabled)

(defcustom scooter-acp-command '("scooter" "acp")
  "Command and leading arguments that run the ACP bridge.
If the command isn't on PATH, `scooter-install-binary' may download it."
  :type '(repeat string)
  :group 'scooter)

(defcustom scooter-agent-shell-forms t
  "Non-nil lets Scooter shells answer the agent's questions in a form.
This turns on agent-shell's experimental elicitation forms in those
buffers only.  With it off, a question points at the web UI instead."
  :type 'boolean
  :group 'scooter)

(defcustom scooter-acp-replay-turns nil
  "When a number N, opening a conversation replays only its last N turns.
Nil replays all of it."
  :type '(choice (const :tag "All" nil) natnum)
  :group 'scooter)

(defcustom scooter-emacsclient-program
  (or (executable-find "emacsclient") "emacsclient")
  "The emacsclient the bridge calls for auth headers."
  :type 'string
  :group 'scooter)

(defun scooter-agent-shell-headers-command (server)
  "Return the shell command printing SERVER's headers via emacsclient."
  (concat (shell-quote-argument scooter-emacsclient-program)
          " -s " (shell-quote-argument (if server-socket-dir
                                           (expand-file-name server-name server-socket-dir)
                                         server-name))
          ;; Single quotes, not `shell-quote-argument': {retry} must stay literal.
          (format " --eval '(scooter-auth-headers-json \"%s\" {retry})'" server)))

(defun scooter-agent-shell--headers-args (server)
  "Return the bridge's auth arguments for SERVER."
  (if (server-running-p server-name)
      (list "--headers-command" (scooter-agent-shell-headers-command server))
    ;; Without an Emacs server, hand over a snapshot; it can't refresh.
    (let ((file (with-file-modes #o600 (make-temp-file "scooter-acp-h"))))
      (with-temp-file file (insert (scooter-auth-headers-json server)))
      (list "--headers-file" file))))

(cl-defun scooter-acp-arguments (server &key project)
  "Return the bridge arguments for SERVER.
PROJECT non-nil puts the working directory's git checkout in the first prompt."
  (if (scooter-server-get server :self)
      (append (cdr scooter-acp-command) '("--self") (and project '("--project"))
              (scooter-agent-shell--replay-args))
    (append (cdr scooter-acp-command)
            (list "--server" (scooter-server-api-url server))
            (when-let* ((model (scooter-server-get server :model))) (list "--model" model))
            (and project '("--project"))
            (scooter-agent-shell--replay-args)
            (scooter-agent-shell--headers-args server))))

(defun scooter-agent-shell--replay-args ()
  "Return the bridge's replay arguments, from `scooter-acp-replay-turns'."
  (and scooter-acp-replay-turns
       (list "--replay-turns" (number-to-string scooter-acp-replay-turns))))

(defun scooter-agent-shell-name (server &optional title)
  "Return the agent name for SERVER's shell, showing TITLE when given."
  (if title (format "Scooter %s@%s" title server) (format "Scooter[%s]" server)))

(cl-defun scooter-agent-shell-config (server &key title project)
  "Return an agent-shell config for SERVER.
TITLE names the buffer; PROJECT is as in `scooter-acp-arguments'."
  (require 'agent-shell)
  (let ((name (scooter-agent-shell-name server title)))
    (agent-shell-make-agent-config
     :identifier (intern (format "scooter-%s" server))
     :mode-line-name (format "Scooter[%s]" server)
     :buffer-name name
     :shell-prompt "Scooter> "
     :shell-prompt-regexp "Scooter> "
     :client-maker
     (lambda (buffer)
       (when scooter-agent-shell-forms
         ;; Read when agent-shell sends initialize, after this runs.
         (with-current-buffer buffer
           (setq-local agent-shell-elicitation--experimental-feature-enabled t)))
       (agent-shell--make-acp-client
        :command (scooter-install-program (car scooter-acp-command))
        :command-params (scooter-acp-arguments server :project project)
        :context-buffer buffer))
     :notification-handler #'scooter-agent-shell--on-notification
     :install-instructions "Install the bridge: nix profile install github:chadac-me/scooter-mode")))

;;;; Buffer names

(defun scooter-agent-shell-retitle (&optional _event)
  "Rename this shell after its conversation's title slug.
A buffer the user renamed keeps its name."
  (when-let* ((conv (scooter-agent-shell-conversation))
              (reply (ignore-errors
                       (scooter-request (car conv) "GET" (format "/conversations/%s" (cadr conv)))))
              ((progn (scooter-oneshot-note (car conv) reply) t))
              (title (alist-get 'title reply))
              (old (map-nested-elt agent-shell--state '(:agent-config :buffer-name)))
              (new (scooter-agent-shell-name (car conv) (scooter-slug title)))
              ((not (equal old new)))
              (project (agent-shell--project-name))
              ((string-prefix-p (agent-shell--format-buffer-name old project) (buffer-name))))
    ;; Shadow rather than mutate: the config may be shared.
    (setf (map-elt agent-shell--state :agent-config)
          (cons (cons :buffer-name new) (map-elt agent-shell--state :agent-config)))
    (rename-buffer (agent-shell--format-buffer-name new project) t)))

(defun scooter-agent-shell--watch-title ()
  "Retitle Scooter shells after each turn."
  (when (scooter-agent-shell--server)
    (agent-shell-subscribe-to :shell-buffer (current-buffer) :event 'turn-complete
                              :on-event (lambda (_) (scooter-agent-shell-retitle)))))

(add-hook 'agent-shell-mode-hook #'scooter-agent-shell--watch-title)

;;;; One-shots

(defvar-local scooter-agent-shell--deleted nil
  "Non-nil once the bridge reports this shell's conversation deleted.")

(defun scooter-agent-shell--oneshot-label ()
  "Return this shell's one-shot header label, or nil."
  (when-let* ((conv (scooter-agent-shell-conversation)))
    (cond (scooter-agent-shell--deleted
           (propertize (concat scooter-oneshot-icon " one-shot, cleaned up: read-only ")
                       'face 'scooter-oneshot 'help-echo scooter-oneshot-help))
          ((scooter-oneshot-p (car conv) (cadr conv))
           (propertize (concat scooter-oneshot-icon " one-shot ")
                       'face 'scooter-oneshot 'help-echo scooter-oneshot-help)))))

(defun scooter-agent-shell--mark-header (&rest _)
  "Put the one-shot and run status labels in front of agent-shell's header."
  (when-let* ((labels (delq nil (list (scooter-agent-shell--oneshot-label)
                                      (scooter-agent-shell--run-label)))))
    (setq header-line-format (append labels (list header-line-format)))))

(advice-add 'agent-shell--update-header-and-mode-line :after #'scooter-agent-shell--mark-header)

(defun scooter-agent-shell--on-notification (event)
  "Handle the bridge's own session updates in EVENT; non-nil if handled."
  (let ((update (map-nested-elt (map-elt event :acp-notification) '(params update)))
        (buf (map-elt (map-elt event :state) :buffer)))
    (pcase (map-elt update 'sessionUpdate)
      ("scooter_conversation_deleted"
       (when (buffer-live-p buf)
         (with-current-buffer buf (scooter-agent-shell--deleted)))
       t)
      ("scooter_run_status"
       (when (buffer-live-p buf)
         (with-current-buffer buf (scooter-agent-shell--set-run-status update)))
       t))))

(defun scooter-agent-shell--refresh-header ()
  "Redraw this shell's header."
  (if (fboundp 'agent-shell--update-header-and-mode-line)
      (ignore-errors (agent-shell--update-header-and-mode-line))
    (scooter-agent-shell--mark-header))
  (force-mode-line-update))

(defun scooter-agent-shell--deleted ()
  "Make this shell read-only after its conversation was deleted."
  (unless scooter-agent-shell--deleted
    (setq scooter-agent-shell--deleted t)
    ;; The bridge has stopped following; nothing more will arrive.
    (ignore-errors (agent-shell--shutdown))
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char (point-max))
        (insert (propertize (concat "\n" scooter-oneshot-icon
                                    " This conversation was cleaned up when its run ended."
                                    " The shell is read-only.\n")
                            'font-lock-face 'scooter-oneshot 'face 'scooter-oneshot
                            'help-echo scooter-oneshot-help))))
    (setq buffer-read-only t)
    (scooter-agent-shell--refresh-header)))

;;;; Run status

(defface scooter-run-starting '((t :inherit shadow))
  "Face of a shell's header while its run starts."
  :group 'scooter)

(defface scooter-run-stalled '((t :inherit warning))
  "Face of a shell's header while its run is stalled or retrying."
  :group 'scooter)

(defvar-local scooter-agent-shell--run-status nil
  "This shell's run state: an alist of status, label, message, attempt, max.
The bridge sends it as scooter_run_status.  A stall's label and message
outlive the retries that follow it, until the run ends.")

(defun scooter-agent-shell--set-run-status (update)
  "Record the bridge's scooter_run_status UPDATE and redraw the header."
  (let ((status (map-elt update 'status))
        (old scooter-agent-shell--run-status))
    (setq scooter-agent-shell--run-status
          (pcase status
            ((or 'nil "") nil)
            ("stalled" (list (cons 'status status)
                             (cons 'label (map-elt update 'label))
                             (cons 'message (map-elt update 'message))))
            ("retrying" (append (list (cons 'status status)
                                      (cons 'attempt (map-elt update 'attempt))
                                      (cons 'max (map-elt update 'max)))
                                (seq-filter (lambda (c) (memq (car c) '(label message))) old)))
            (_ (cons (cons 'status status) (assq-delete-all 'status (copy-alist old))))))
    (scooter-agent-shell--refresh-header)))

(defun scooter-agent-shell--run-text ()
  "Return this shell's run state as a sentence, or nil when it has none."
  (when-let* ((s scooter-agent-shell--run-status))
    (let-alist s
      (string-join
       (delq nil (list (and .label (format "%s: %s" .label .message))
                       (and .attempt (format "Retrying (%s/%s)." .attempt .max))
                       (and (equal .status "starting") (not .label)
                            "Starting: waiting for the sandbox, MCP servers and agent session.")))
       " "))))

(defun scooter-agent-shell--run-label ()
  "Return this shell's run status header label, or nil."
  (when-let* ((s scooter-agent-shell--run-status))
    (let-alist s
      (propertize (concat (cond (.attempt (format "⟳ %s, retrying %s/%s" (or .label "Stalled") .attempt .max))
                                (.label (concat "⚠ " .label))
                                (t "◷ Starting…"))
                          " ")
                  'face (if .label 'scooter-run-stalled 'scooter-run-starting)
                  'help-echo (concat (scooter-agent-shell--run-text)
                                     (substitute-command-keys
                                      "\n\\[scooter-run-status] shows this again."))))))

(defun scooter-agent-shell--status-buffer ()
  "Return the Scooter shell to report on: this one, else the latest waiting one."
  (if (scooter-agent-shell--server)
      (current-buffer)
    (seq-find (lambda (b) (buffer-local-value 'scooter-agent-shell--run-status b))
              (buffer-list))))

;;;###autoload
(defun scooter-run-status ()
  "Say what this Scooter shell's run is waiting on, as the server put it.
Outside a Scooter shell, report on the most recent shell that is waiting."
  (interactive)
  (let ((buf (or (scooter-agent-shell--status-buffer)
                 (user-error "Scooter: no shell is waiting on its run"))))
    (message "%s: %s" (buffer-name buf)
             (or (with-current-buffer buf (scooter-agent-shell--run-text))
                 "not waiting on anything"))))

;;;; Expired linked accounts

(defcustom scooter-agent-shell-note-expired-accounts t
  "Non-nil notes, when a shell opens, linked accounts that have expired.
The note has a button into `scooter-connections' to link them again."
  :type 'boolean
  :group 'scooter)

(defvar-local scooter-agent-shell--accounts-checked nil
  "Non-nil once this shell has looked for expired linked accounts.")

(defun scooter-agent-shell--note-expired (server)
  "Note SERVER's expired linked accounts above this shell's prompt."
  (when-let* ((rows (scooter-connections-expired server))
              ((bound-and-true-p agent-shell--state)))
    (agent-shell--update-fragment
     :state agent-shell--state
     :namespace-id "scooter"
     :block-id "expired-accounts"
     :label-left "Linked accounts"
     :body (scooter-connections-note rows)
     :expanded t
     :navigation 'never
     :above-last-prompt t)
    (let ((inhibit-read-only t)
          (buffer-undo-list t))
      (scooter-connections-buttonize server rows (point-min) (point-max)))))

(defun scooter-agent-shell--check-accounts (&rest _)
  "Once this shell's conversation is known, look for expired linked accounts."
  (when (and scooter-agent-shell-note-expired-accounts
             (not scooter-agent-shell--accounts-checked))
    (when-let* ((conv (scooter-agent-shell-conversation)))
      (setq scooter-agent-shell--accounts-checked t)
      (let ((buf (current-buffer)))
        (run-with-idle-timer
         1 nil (lambda ()
                 (when (buffer-live-p buf)
                   (with-current-buffer buf
                     (scooter-agent-shell--note-expired (car conv))))))))))

(advice-add 'agent-shell--update-header-and-mode-line :after #'scooter-agent-shell--check-accounts)

;;;; Answering permission requests together

(defconst scooter-agent-shell--answer-kinds
  '(("allow_always" . "Allow for its time")
    ("allow_once" . "Allow once")
    ("reject_once" . "Deny"))
  "The answers to give every open request, by ACP option kind.
Scooter's permission asks offer Allow once (when the call can be retried
once), Allow for the rule's time, in this conversation only, and Deny.")

(defun scooter-agent-shell--open-requests ()
  "Return this shell's unanswered permission requests, oldest first.
Each is (TOOL-CALL-ID . TOOL-CALL)."
  (reverse (seq-filter (lambda (entry) (map-elt (cdr entry) :permission-request-id))
                       (map-elt agent-shell--state :tool-calls))))

(defun scooter-agent-shell--with-requests ()
  "Return the live Scooter shells with unanswered permission requests."
  (seq-filter (lambda (buffer)
                (with-current-buffer buffer
                  (and (scooter-agent-shell--server) (scooter-agent-shell--open-requests))))
              (buffer-list)))

(defun scooter-agent-shell--request-shell ()
  "Return the Scooter shell to answer requests in.
That is this one, else the only shell with open requests, else one read."
  (if (scooter-agent-shell--server)
      (current-buffer)
    (pcase (scooter-agent-shell--with-requests)
      ('() (user-error "Scooter: no shell has open permission requests"))
      (`(,only) only)
      (shells (get-buffer (completing-read "Answer requests in: " (mapcar #'buffer-name shells) nil t))))))

(defun scooter-agent-shell-answer-permissions (kind &optional buffer)
  "Give every open permission request in this Scooter shell the answer KIND.
KIND is an ACP option kind: \"allow_always\" allows each request for the
time its card shows, \"allow_once\" lets each blocked call retry once, and
\"reject_once\" denies them.  A request that doesn't offer KIND stays
open.  Use it when the agent asks ahead for several things at once.
Outside a Scooter shell, it picks one with open requests; BUFFER, when
given, is that shell."
  (interactive
   (let* ((buffer (scooter-agent-shell--request-shell))
          (offered (with-current-buffer buffer
                     (seq-uniq (mapcan (lambda (entry)
                                         (mapcar (lambda (a) (map-elt a :kind))
                                                 (map-elt (cdr entry) :permission-actions)))
                                       (scooter-agent-shell--open-requests)))))
          (choices (seq-filter (lambda (c) (member (car c) offered)) scooter-agent-shell--answer-kinds)))
     (unless choices (user-error "Scooter: no open permission request in %s" buffer))
     (list (car (rassoc (completing-read "Answer every request: " (mapcar #'cdr choices) nil t)
                        choices))
           buffer)))
  (with-current-buffer (or buffer (current-buffer))
    (unless (scooter-agent-shell--server) (user-error "Scooter: not a Scooter shell"))
    (let* ((state agent-shell--state)
           (label (or (cdr (assoc kind scooter-agent-shell--answer-kinds)) kind))
           (open (scooter-agent-shell--open-requests))
           (answers (delq nil (mapcar (lambda (entry)
                                        (when-let* ((action (seq-find (lambda (a) (equal (map-elt a :kind) kind))
                                                                      (map-elt (cdr entry) :permission-actions))))
                                          (list (car entry) (cdr entry) action)))
                                      open))))
      (cond
       ((null answers) (user-error "Scooter: no open request offers %s" label))
       ((not (y-or-n-p (format "%s for %d request%s:\n%s\n? " label (length answers)
                               (if (cdr answers) "s" "")
                               (mapconcat (lambda (a) (concat "  " (or (map-elt (nth 1 a) :title) (car a))))
                                          answers "\n"))))
        nil)
       (t
        (pcase-dolist (`(,id ,call ,action) answers)
          (agent-shell--send-permission-response
           :client (map-elt state :client)
           :request-id (map-elt call :permission-request-id)
           :option-id (map-elt action :option-id)
           :state state
           :tool-call-id id))
        (let ((left (- (length open) (length answers))))
          (message "Scooter: %s for %d request%s%s" label (length answers) (if (cdr answers) "s" "")
                   (if (> left 0) (format "; %d still open" left) ""))))))))

(defun scooter-agent-shell--note-requests (&rest _)
  "Say how to answer them together when several requests are open."
  (when-let* ((n (length (scooter-agent-shell--open-requests)))
              ((> n 1)))
    (message "Scooter: %d requests open; %s answers them all" n
             (substitute-command-keys "\\[scooter-agent-shell-answer-permissions]"))))

(defun scooter-agent-shell--watch-requests ()
  "Point out the bulk answer when requests pile up in a Scooter shell."
  (when (scooter-agent-shell--server)
    (agent-shell-subscribe-to :shell-buffer (current-buffer) :event 'permission-request
                              :on-event #'scooter-agent-shell--note-requests)))

(add-hook 'agent-shell-mode-hook #'scooter-agent-shell--watch-requests)

;;;; Sandbox files

(defun scooter-agent-shell--server ()
  "Return the Scooter server of this agent-shell buffer, or nil."
  (when-let* ((state (bound-and-true-p agent-shell--state))
              (id (map-nested-elt state '(:agent-config :identifier)))
              ((string-prefix-p "scooter-" (symbol-name id)))
              (server (intern (string-remove-prefix "scooter-" (symbol-name id))))
              ((memq server (scooter-server-names))))
    server))

(defvar-local scooter-agent-shell--directory nil
  "This shell's sandbox /workspace/ as a Tramp name, once known.")

(defun scooter-agent-shell-conversation ()
  "Return (SERVER ID) for this shell's remote conversation, or nil.
It is nil outside a Scooter shell, for a :self server, whose sandbox is
local, and before the conversation exists."
  (when-let* ((server (scooter-agent-shell--server))
              ((not (scooter-server-get server :self)))
              (id (map-nested-elt agent-shell--state '(:session :id))))
    (list server id)))

(defun scooter-agent-shell-directory ()
  "Return this shell's sandbox /workspace/ over Tramp, or nil."
  (or scooter-agent-shell--directory
      (when-let* ((conv (scooter-agent-shell-conversation)))
        (setq scooter-agent-shell--directory (apply #'scooter-tramp-file-name conv)))))

(defun scooter-agent-shell-find-file ()
  "Run `find-file' from this conversation's sandbox, when there is one."
  (interactive)
  (let ((default-directory (or (scooter-agent-shell-directory) default-directory)))
    (call-interactively #'find-file)))

(defun scooter-agent-shell-dired ()
  "Open Dired on this conversation's sandbox /workspace/."
  (interactive)
  (dired (or (scooter-agent-shell-directory)
             (user-error "Scooter: this shell has no remote sandbox yet"))))

;;;; Sandbox paths in the shell

(defcustom scooter-agent-shell-link-paths t
  "Non-nil makes /workspace paths in Scooter shells open the sandbox file.
A path may end in :LINE, :LINE:COLUMN or #LLINE."
  :type 'boolean
  :group 'scooter)

(defconst scooter-agent-shell--path-chars "[:alnum:]._~/@+-"
  "The chars of a linked path, as in `skip-chars-forward'.")

(defconst scooter-agent-shell--path-regexp
  (rx "/workspace" (? "/" (* (any alnum "._~/@+-")))
      (? (or ":" "#L") (group (+ digit)) (? ":" (group (+ digit)))))
  "A sandbox path, with the line and column it may name.")

(defun scooter-agent-shell-sandbox-file (path)
  "Return PATH, a path in this shell's sandbox, as a file name here.
In a remote conversation that is its Tramp name; else PATH itself."
  (if-let* ((dir (scooter-agent-shell-directory)))
      (concat (file-remote-p dir) path)
    path))

(defun scooter-agent-shell-open-path (path &optional line column)
  "Visit PATH in this shell's sandbox, at LINE and COLUMN when given."
  (let ((file (scooter-agent-shell-sandbox-file path)))
    (if (fboundp 'agent-shell-markdown-visit-file)
        (agent-shell-markdown-visit-file :file file :line-start line :column column)
      (find-file file)
      (when line
        (goto-char (point-min))
        (forward-line (1- line))
        (when column (move-to-column (1- column)))))))

(defun scooter-agent-shell-open-path-at-point (&optional event)
  "Visit the sandbox path at point, or where EVENT clicked."
  (interactive (list last-nonmenu-event))
  (let* ((pos (if (mouse-event-p event) (posn-point (event-end event)) (point)))
         (buffer (if (mouse-event-p event) (window-buffer (posn-window (event-end event))) (current-buffer)))
         (target (with-current-buffer buffer
                   (seq-some (lambda (ov) (overlay-get ov 'scooter-path)) (overlays-at pos)))))
    (unless target (user-error "No sandbox path here"))
    (with-current-buffer buffer
      (apply #'scooter-agent-shell-open-path target))))

(defvar-keymap scooter-agent-shell-path-map
  :doc "Keys on a sandbox path in a Scooter shell."
  "RET" #'scooter-agent-shell-open-path-at-point
  "<mouse-2>" #'scooter-agent-shell-open-path-at-point
  "<follow-link>" 'mouse-face)

(defun scooter-agent-shell--path-char-p (char)
  "Non-nil when CHAR can be part of a linked path."
  (and char (string-match-p (concat "[" scooter-agent-shell--path-chars "]") (string char))))

(defun scooter-agent-shell--link-paths (beg end)
  "Link the sandbox paths in the lines around BEG..END."
  (save-excursion
    (save-match-data
      (let ((beg (max (progn (goto-char beg) (line-beginning-position)) (- beg 512) (point-min)))
            (end (min (progn (goto-char end) (line-end-position)) (+ end 512) (point-max)))
            (case-fold-search nil))
        ;; Relink whole old links, which the edit may have cut short.
        (dolist (ov (overlays-in beg end))
          (when (overlay-get ov 'scooter-path)
            (setq beg (min beg (overlay-start ov))
                  end (max end (overlay-end ov)))
            (delete-overlay ov)))
        (goto-char beg)
        (while (re-search-forward scooter-agent-shell--path-regexp end t)
          (let* ((start (match-beginning 0))
                 (line (and (match-beginning 1) (string-to-number (match-string 1))))
                 (column (and (match-beginning 2) (string-to-number (match-string 2))))
                 (path-end (if line
                               ;; Before the ":" or "#L".
                               (- (match-beginning 1)
                                  (if (eq (char-before (match-beginning 1)) ?:) 1 2))
                             (match-end 0)))
                 ;; A sentence's full stop isn't part of the path.
                 (path (string-trim-right (buffer-substring-no-properties start path-end) "[.]+"))
                 (link-end (if line (match-end 0) (+ start (length path)))))
            (unless (or (scooter-agent-shell--path-char-p (char-before start))
                        ;; /workspacefoo, not /workspace.
                        (and (equal path "/workspace")
                             (scooter-agent-shell--path-char-p (char-after (+ start (length path)))))
                        ;; A path running into a word: /workspace/a:12b.
                        (and line (scooter-agent-shell--path-char-p (char-after link-end))
                             (not (eq (char-after link-end) ?.))))
              (let ((ov (make-overlay start link-end nil t nil)))
                (overlay-put ov 'scooter-path (list path line column))
                (overlay-put ov 'face 'link)
                (overlay-put ov 'mouse-face 'highlight)
                (overlay-put ov 'help-echo "RET, mouse-1: open in the Scooter sandbox")
                (overlay-put ov 'keymap scooter-agent-shell-path-map)
                (overlay-put ov 'evaporate t)))))))))

(defun scooter-agent-shell--link-changed (beg end _old-length)
  "Link sandbox paths in text changed between BEG and END."
  (scooter-agent-shell--link-paths beg end))

(defun scooter-agent-shell--unlink-paths ()
  "Remove this buffer's sandbox path links."
  (dolist (ov (overlays-in (point-min) (point-max)))
    (when (overlay-get ov 'scooter-path) (delete-overlay ov))))

(defvar-keymap scooter-agent-shell-files-mode-map
  :doc "Keys in a Scooter shell: its sandbox's files and open requests.
Rebind them here, e.g. (keymap-set scooter-agent-shell-files-mode-map
\"C-c f\" #\\='scooter-agent-shell-find-file)."
  ;; y, as agent-shell's allow key; C-c C-a is comint's.
  "C-c C-y" #'scooter-agent-shell-answer-permissions
  "<remap> <find-file>" #'scooter-agent-shell-find-file
  "C-c C-f" #'scooter-agent-shell-find-file
  ;; C-c C-d is comint's send-EOF; C-c C-j echoes C-x C-j, `dired-jump'.
  "C-c C-j" #'scooter-agent-shell-dired
  ;; i for info, as in `scooter-command-map'; C-c C-a is comint's.
  "C-c C-i" #'scooter-session)

(define-minor-mode scooter-agent-shell-files-mode
  "Open a Scooter shell's sandbox files.
`find-file' starts in the sandbox, and /workspace paths in the shell
\(with `scooter-agent-shell-link-paths') open the sandbox file, at the
line they name.

\\{scooter-agent-shell-files-mode-map}"
  :keymap scooter-agent-shell-files-mode-map
  (scooter-agent-shell--unlink-paths)
  (remove-hook 'after-change-functions #'scooter-agent-shell--link-changed t)
  (when (and scooter-agent-shell-files-mode scooter-agent-shell-link-paths)
    (add-hook 'after-change-functions #'scooter-agent-shell--link-changed nil t)
    (scooter-agent-shell--link-paths (point-min) (point-max))))

(defun scooter-agent-shell--enable-files ()
  "Turn on `scooter-agent-shell-files-mode' in Scooter shells."
  (when (scooter-agent-shell--server)
    (scooter-agent-shell-files-mode 1)))

(add-hook 'agent-shell-mode-hook #'scooter-agent-shell--enable-files)

(defcustom scooter-agent-shell-diagrams t
  "Non-nil gives diagrams in Scooter shells a button that draws them.
See `scooter-diagram-shell-mode'."
  :type 'boolean
  :group 'scooter)

(defun scooter-agent-shell--enable-diagrams ()
  "Turn on `scooter-diagram-shell-mode' in Scooter shells."
  (when (and scooter-agent-shell-diagrams (scooter-agent-shell--server))
    (scooter-diagram-shell-mode 1)))

(add-hook 'agent-shell-mode-hook #'scooter-agent-shell--enable-diagrams)

;;;###autoload
(defun scooter-agent-shell-register ()
  "Add one agent-shell agent per entry in `scooter-servers'."
  (interactive)
  (require 'agent-shell)
  (dolist (server (scooter-server-names))
    (let ((maker (lambda () (scooter-agent-shell-config server))))
      (if (functionp agent-shell-agent-configs)
          (let ((base agent-shell-agent-configs))
            (setq agent-shell-agent-configs (lambda () (cons maker (funcall base)))))
        (push maker agent-shell-agent-configs)))))

(provide 'scooter-agent-shell)
;;; scooter-agent-shell.el ends here
