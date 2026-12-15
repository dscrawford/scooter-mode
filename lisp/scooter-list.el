;;; scooter-list.el --- Conversation list for Scooter  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; `scooter-list' shows each server's conversations as a table of
;; `magit-section's, starred ones first, under a row of column names per
;; server.  An icon gives each conversation's status, as in the web UI,
;; and each row folds open to the conversation's details.  The list
;; refreshes when /conversations/events reports a change.
;;
;; The folder view (`scooter-list-view') groups them as the web sidebar
;; does: Starred, then the user's folders under one Folders heading, the
;; kanban boards last among them, then Recent.  A conversation's folder
;; comes from GET /folders' placements; a board is a locked folder whose
;; stages are its subfolders, and RET on it opens `scooter-kanban'.
;;
;; One-shots, deleted once their run ends, are marked ↯ and grouped
;; under Recent in their own One-shot heading; `O' hides them.

;;; Code:

(require 'cl-lib)
(require 'magit-section)
(require 'scooter-server)
(require 'scooter-http)
(require 'scooter-link)
(require 'scooter-version)
(require 'scooter-oneshot)
(require 'scooter-retention)
(require 'scooter-models)
(require 'transient)
(require 'url-util)

(defvar scooter-auth-quiet)

(declare-function scooter-open "scooter" (server id))
(declare-function scooter-new "scooter" (server text &optional model oneshot))
(autoload 'scooter-dispatch "scooter" nil t)
(autoload 'scooter-sandbox "scooter-conversation" nil t)
(autoload 'scooter-web-services "scooter-conversation" nil t)
(autoload 'scooter-links "scooter-conversation" nil t)
(autoload 'scooter-set-model "scooter-conversation" nil t)
(autoload 'scooter-kanban-goto-board "scooter-kanban")
(autoload 'scooter-grants "scooter-grants" nil t)
(declare-function evil-set-initial-state "evil-core" (mode state))

(defface scooter-list-awaiting '((t :inherit (warning bold)))
  "Face for the icon of a conversation waiting on you."
  :group 'scooter)

(defface scooter-list-running '((t :inherit success))
  "Face for the icon of a conversation whose agent is working."
  :group 'scooter)

(defface scooter-list-idle '((t :inherit shadow))
  "Face for the icon of an idle conversation with a running sandbox."
  :group 'scooter)

(defface scooter-list-failed '((t :inherit error))
  "Face for the icon of a conversation whose sandbox failed."
  :group 'scooter)

(defface scooter-list-star '((t :inherit warning))
  "Face for the star on starred conversations."
  :group 'scooter)

(defface scooter-list-model '((t :inherit font-lock-type-face))
  "Face for the model column."
  :group 'scooter)

(defface scooter-list-dim '((t :inherit shadow))
  "Face for secondary columns."
  :group 'scooter)

(defface scooter-list-server '((t :inherit (magit-section-heading bold) :height 1.15))
  "Face for server names."
  :group 'scooter)

(defface scooter-list-header '((t :inherit (bold shadow) :underline t))
  "Face for the row of column names under each server."
  :group 'scooter)

(defface scooter-list-link '((t :inherit link :underline nil))
  "Face for the Links column."
  :group 'scooter)

(defface scooter-list-draft '((t :inherit (shadow italic)))
  "Face for a conversation that was created but never sent."
  :group 'scooter)

(defface scooter-list-folder '((t :inherit magit-section-heading))
  "Face for folder names."
  :group 'scooter)

(defface scooter-list-expiring '((t :inherit warning))
  "Face for a conversation its retention policy deletes soon."
  :group 'scooter)

(defcustom scooter-list-view 'folders
  "How `scooter-list' groups each server's conversations.
`folders': Starred, your folders and kanban boards, then Recent, as the
web sidebar.  `table': Starred, then Recent.  `F' switches."
  :type '(choice (const :tag "Folders" folders) (const :tag "Table" table))
  :group 'scooter)

(defcustom scooter-list-folds-file (locate-user-emacs-file "scooter-list-folds.eld")
  "File remembering which folders the folder view shows folded."
  :type 'file
  :group 'scooter)

(defcustom scooter-list-show-oneshots t
  "Non-nil shows one-shot conversations in `scooter-list'.  `O' toggles."
  :type 'boolean
  :group 'scooter)

(defconst scooter-list-max-folder-depth 3
  "Folders nest this deep; a top-level folder is depth 1.")

(defconst scooter-list--statuses
  '((awaiting "!" scooter-list-awaiting "Waiting on you"
              "The agent asked a question or needs an approval.")
    (running "●" scooter-list-running "Agent working" "A turn is in progress.")
    (idle "●" scooter-list-idle "Sandbox running"
          "The agent is idle but its sandbox is still up.")
    (suspended "○" scooter-list-idle "Sandbox suspended" "Its sandbox is suspended.")
    (failed "●" scooter-list-failed "Sandbox failed" "The sandbox could not run."))
  "Each status's icon, icon face, label and hint, as in the web UI's sidebar.")

(defvar-local scooter-list--servers nil
  "Servers this buffer shows.")

(defvar-local scooter-list--streams nil
  "Live event stream processes, one per server.")

(defvar-local scooter-list--refresh-timer nil
  "Pending debounced refresh.")

(defun scooter-list-status (conv)
  "Return the status symbol for CONV, an alist, ranked as the web UI does."
  (let ((status (alist-get 'status conv)))
    (cond
     ((equal status "failed") 'failed)
     ((alist-get 'awaitingInputAt conv) 'awaiting)
     ((equal status "suspended") 'suspended)
     ((alist-get 'runStartedAt conv) 'running)
     (t 'idle))))

(defun scooter-slug (title &optional id)
  "Return the slug for TITLE, or ID's first 8 characters when untitled."
  (let ((slug (string-trim (replace-regexp-in-string "[^a-z0-9]+" "-" (downcase (or title ""))) "-+" "-+")))
    (if (string-empty-p slug)
        (substring (or id "") 0 (min 8 (length (or id ""))))
      (string-trim-right (substring slug 0 (min 40 (length slug))) "-+"))))

(defun scooter-list--age (ms)
  "Format epoch MS as a short age."
  (if (not (numberp ms)) ""
    (let ((s (- (float-time) (/ ms 1000.0))))
      (cond ((< s 60) "<1m")
            ((< s 3600) (format "%dm" (/ s 60)))
            ((< s 86400) (format "%dh" (/ s 3600)))
            (t (format "%dd" (/ s 86400)))))))

(defclass scooter-server-section (magit-section) ())
(defclass scooter-group-section (magit-section) ())
(defclass scooter-conversation-section (magit-section) ())
(defclass scooter-folders-section (magit-section) ())
(defclass scooter-folder-section (magit-section) ())
(defclass scooter-board-section (magit-section) ())

(cl-defmethod magit-section-ident-value ((section scooter-folder-section))
  "Identify SECTION by server and folder id, so a rename keeps its fold."
  (let ((value (oref section value)))
    (cons (car value) (alist-get 'id (cdr value)))))

(cl-defmethod magit-section-ident-value ((section scooter-board-section))
  "Identify SECTION by server and folder id."
  (let ((value (oref section value)))
    (cons (car value) (alist-get 'id (cdr value)))))

(cl-defmethod magit-section-ident-value ((section scooter-conversation-section))
  "Identify SECTION by server and id, so expanded rows survive refreshes."
  (let ((value (oref section value)))
    (cons (car value) (alist-get 'id (cdr value)))))

(defvar-keymap scooter-list-mode-map
  :doc "Keymap for `scooter-list-mode'."
  :parent magit-section-mode-map
  "RET" #'scooter-list-open
  "c" #'scooter-list-new
  "s" #'scooter-list-star
  "t" #'scooter-list-retitle
  "k" #'scooter-list-cancel
  "z" #'scooter-list-suspend
  "f" #'scooter-list-files
  "w" #'scooter-list-copy-url
  "b" #'scooter-list-browse
  "m" #'scooter-sandbox
  "v" #'scooter-web-services
  "l" #'scooter-links
  "G" #'scooter-grants
  "=" #'scooter-set-model
  "g" #'scooter-list-refresh
  "F" #'scooter-list-toggle-view
  "M" #'scooter-list-move
  "+" #'scooter-list-new-folder
  "R" #'scooter-list-rename-folder
  "D" #'scooter-list-delete-folder
  "L" #'scooter-list-retention
  "I" #'scooter-toggle-link-icons
  "O" #'scooter-list-toggle-oneshots
  "?" #'scooter-list-dispatch)

(define-derived-mode scooter-list-mode magit-section-mode "Scooter"
  "Scooter conversations by server, starred ones first."
  (setq-local revert-buffer-function (lambda (&rest _) (scooter-list-refresh)))
  (add-hook 'window-size-change-functions #'scooter-list--refit nil t)
  (add-hook 'kill-buffer-hook #'scooter-list--stop-streams nil t)
  (add-hook 'kill-buffer-hook #'scooter-list--save-folds nil t))

;; Evil's normal state would shadow every key here, `?' included.
(with-eval-after-load 'evil
  (evil-set-initial-state 'scooter-list-mode 'emacs))

(transient-define-prefix scooter-list-dispatch ()
  "Commands for the conversation list."
  [["Conversation at point"
    ("RET" "Open" scooter-list-open)
    ("s" "Star" scooter-list-star)
    ("t" "Retitle" scooter-list-retitle)
    ("k" "Stop run" scooter-list-cancel)
    ("z" "Suspend" scooter-list-suspend)
    ("m" "Sandbox…" scooter-sandbox)
    ("v" "Web services" scooter-web-services)
    ("G" "Grants and approvals" scooter-grants)

    ("=" "Model" scooter-set-model)]
   ["Links"
    ("f" "Files" scooter-list-files)
    ("b" "Browse" scooter-list-browse)
    ("w" "Copy URL" scooter-list-copy-url)
    ("l" "Linked resources" scooter-links)]
   ["Folders"
    ("M" "Move to folder" scooter-list-move)
    ("+" "New folder" scooter-list-new-folder)
    ("R" "Rename folder" scooter-list-rename-folder)
    ("D" "Delete folder" scooter-list-delete-folder)
    ("L" "Retention policy" scooter-list-retention)
    ("F" "Folders / table" scooter-list-toggle-view)]
   ["List"
    ("c" "New (in the folder at point; C-u: one-shot)" scooter-list-new)
    ("g" "Refresh" scooter-list-refresh)
    ("I" "PR icons on/off" scooter-toggle-link-icons)
    ("O" "One-shots shown/hidden" scooter-list-toggle-oneshots)
    ("S" "More Scooter commands" scooter-dispatch)]])

;;;###autoload
(defun scooter-list (&optional server)
  "List conversations on every server, or only SERVER with a prefix argument."
  (interactive (list (and current-prefix-arg (scooter-read-server))))
  (let ((buf (get-buffer-create (if server (format "*scooter: %s*" server) "*scooter*"))))
    (with-current-buffer buf
      (unless (derived-mode-p 'scooter-list-mode)
        (scooter-list-mode)
        (scooter-list--load-folds)
        (setq scooter-list--folded scooter-list--saved-folds))
      ;; Self-access cannot list conversations.
      (setq scooter-list--servers (if server (list server)
                                    (seq-remove (lambda (s) (scooter-server-get s :self))
                                                (scooter-server-names))))
      (scooter-list-refresh)
      (scooter-list--start-streams))
    (pop-to-buffer-same-window buf)))

(defun scooter-list--fetch (server)
  "Return SERVER's conversations, or an error string."
  (condition-case err
      (let ((rows (scooter-request server "GET" "/conversations")))
        (mapc (lambda (c) (scooter-oneshot-note server c)) rows)
        (prog1 (cl-sort (seq-remove (lambda (c) (alist-get 'parentId c)) rows)
                        #'> :key (lambda (c) (or (alist-get 'lastActivityAt c) 0)))
          (scooter-whoami server t)
          (scooter-server-version server)))
    (error (error-message-string err))))

(defconst scooter-list--columns
  '(("" 1 scooter-list--col-status)
    ("Title" title scooter-list--col-title)
    ("Model" 18 scooter-list--col-model)
    ("Links" 14 scooter-list--col-links)
    ("Owner" 10 scooter-list--col-owner)
    ("Active" 6 scooter-list--col-active))
  "Table columns as (LABEL WIDTH CELL-FUNCTION).
WIDTH `title' takes whatever the window leaves.  CELL-FUNCTION takes a
conversation alist and returns a string.")

(defcustom scooter-list-min-title-width 24
  "Narrowest the Title column gets, however small the window."
  :type 'natnum
  :group 'scooter)

(defvar-local scooter-list--title-width 40
  "Title column width for the current render.")

(defvar-local scooter-list--data nil
  "The last rendered (SERVER . CONVERSATIONS-OR-ERROR) list.")

(defun scooter-list--title-width ()
  "Return the Title column width that fills this buffer's window."
  (let ((fixed (cl-loop for (_ w) in scooter-list--columns
                        sum (if (numberp w) (1+ w) 1)))
        (win (or (get-buffer-window) (selected-window))))
    (max scooter-list-min-title-width (- (window-max-chars-per-line win) fixed))))

(defun scooter-list--pad-to (line col)
  "Return LINE extended with space to column COL.
The space is a display stop, so columns align in proportional fonts too."
  (concat line (propertize (make-string (max 1 (- col (string-width line))) ?\s)
                           'display `(space :align-to ,col))))

(defun scooter-list--cells (cells)
  "Join CELLS, one string per column, each padded to its column's width."
  (let ((line "") (col 0))
    (cl-loop for (_ w) in scooter-list--columns
             for cell in cells
             for width = (if (numberp w) w scooter-list--title-width)
             do (setq col (+ col width 1)
                      line (scooter-list--pad-to
                            (concat line (truncate-string-to-width cell width nil nil "…"))
                            col)))
    line))

(defun scooter-list--row (conv)
  "Return CONV's table row, without a newline."
  (string-trim-right
   (scooter-list--cells (mapcar (lambda (col) (funcall (nth 2 col) conv))
                                scooter-list--columns))))

(defun scooter-list--header ()
  "Return the row naming each column."
  (propertize (string-trim-right (scooter-list--cells (mapcar #'car scooter-list--columns)))
              'font-lock-face 'scooter-list-header))

(defun scooter-list--col-status (conv)
  "Status icon for CONV, its meaning in the tooltip."
  (pcase-let ((`(,_ ,icon ,face) (assq (scooter-list-status conv) scooter-list--statuses)))
    (propertize icon 'font-lock-face face 'help-echo (scooter-list--state conv t))))

(defvar-local scooter-list--server nil
  "The server whose rows are being drawn.")

(defun scooter-list--col-title (conv)
  "Title cell for CONV, falling back to its short id; one-shots are marked."
  (concat (if (scooter-oneshot-p scooter-list--server conv) (concat (scooter-oneshot-mark) " ") "")
          (scooter-list--title-text conv)))

(defun scooter-list--title-text (conv)
  "CONV's title, or what stands in for it."
  (let ((title (alist-get 'title conv)))
    (cond ((scooter-list-draft-p conv)
           (propertize "New conversation (draft)" 'font-lock-face 'scooter-list-draft
                       'help-echo "Created, but no message sent yet"))
          ((and title (not (string-empty-p title))) title)
          (t (propertize (scooter-slug nil (alist-get 'id conv)) 'font-lock-face 'scooter-list-dim)))))

(defun scooter-list-draft-p (conv)
  "Non-nil when CONV was created but never sent: untitled, and it never ran.
The server has no flag for it, so this reads what a first send changes."
  (and (member (alist-get 'title conv) '(nil "" "New chat"))
       (not (eq (alist-get 'userTitled conv) t))
       (not (alist-get 'runStartedAt conv))
       (not (alist-get 'lastReplyAt conv))
       (not (alist-get 'awaitingInputAt conv))))

(defun scooter-list--state (conv &optional hint)
  "Describe CONV's status and how long it has held, with its HINT if non-nil."
  (let* ((status (scooter-list-status conv))
         (spec (assq status scooter-list--statuses)))
    (cl-flet ((since (key fmt)
                (let ((ms (alist-get key conv)))
                  (if (numberp ms) (format fmt (scooter-list--age ms)) ""))))
      (concat (nth 3 spec)
              (pcase status
                ('awaiting (since 'awaitingInputAt " for %s"))
                ('running (since 'runStartedAt " for %s"))
                ('idle (since 'lastReplyAt ", last reply %s ago")))
              (and hint (concat "\n" (nth 4 spec)))))))

(defun scooter-list--col-model (conv)
  "Model cell for CONV; with none picked, the default a run would use."
  (cond ((alist-get 'model conv)
         (propertize (alist-get 'model conv) 'font-lock-face 'scooter-list-model))
        ((alist-get 'defaultModel conv)
         (propertize (alist-get 'defaultModel conv) 'font-lock-face 'scooter-list-dim
                     'help-echo "The server's default: none picked"))
        (t (propertize "(default)" 'font-lock-face 'scooter-list-dim))))

(defun scooter-list--link-label (link)
  "Short label for LINK: a PR or issue number, else its source."
  (let ((url (or (alist-get 'url link) "")))
    (if (string-match "/\\(?:pull\\|issues\\|merge_requests\\)/\\([0-9]+\\)" url)
        (format "#%s" (match-string 1 url))
      (alist-get 'source link))))

(defun scooter-list--links (conv)
  "Return CONV's linked resources, from links or else bare sources."
  (or (append (alist-get 'links conv) nil)
      (mapcar (lambda (s) `((source . ,s))) (alist-get 'sources conv))))

(defun scooter-list--col-links (conv)
  "Links cell for CONV, each PR or MR in its state's colour."
  (let ((seen nil))
    (string-join
     (delq nil (mapcar (lambda (link)
                         (when-let* ((label (scooter-list--link-label link))
                                     ((not (member label seen))))
                           (push label seen)
                           (scooter-link-decorate link label 'scooter-list-link)))
                       (scooter-list--links conv)))
     " ")))

(defun scooter-list--col-owner (conv)
  "Owner cell for CONV, its user part when an email."
  (propertize (car (split-string (or (alist-get 'owner conv) "") "@"))
              'font-lock-face 'scooter-list-dim))

(defvar scooter-list--row-retention nil
  "The retention of the conversation whose row is being drawn.")

(defun scooter-list--col-active (conv)
  "Last-activity cell for CONV, or its time left once deletion is near."
  (if-let* ((left (scooter-retention-left scooter-list--row-retention)))
      (propertize (concat (scooter-retention-icon nil 'scooter-list-expiring)
                          (propertize left 'font-lock-face 'scooter-list-expiring))
                  'help-echo (format "Deleted in %s for being idle; use, star or move it to keep it" left))
    (propertize (scooter-list--age (alist-get 'lastActivityAt conv)) 'font-lock-face 'scooter-list-dim)))

(defun scooter-list--placement (server conv)
  "Return (FOLDERS . FOLDER-ID) for CONV on SERVER, or nil when unknown.
FOLDER-ID is where CONV is filed, or nil."
  (when-let* ((info (alist-get server scooter-list--folders))
              ((plist-get info :placed)))
    (cons (plist-get info :folders)
          (alist-get (intern (alist-get 'id conv)) (plist-get info :placements)))))

(defun scooter-list--retention (server conv)
  "Return CONV's retention on SERVER, as `scooter-retention-of' does.
Nil too when this buffer can't tell where CONV is filed."
  (when-let* ((at (scooter-list--placement server conv)))
    (scooter-retention-of conv (cdr at) (car at) (scooter-retention-default server))))

(defun scooter-list--cleanup (server conv)
  "Describe when CONV on SERVER is deleted for being idle, or nil if unknown."
  (when-let* ((at (scooter-list--placement server conv)))
    (let* ((default (scooter-retention-default server))
           (set (and (cdr at) (scooter-retention-effective (car at) (cdr at))))
           (whose (lambda (folder) (if folder (format "%s's policy" (alist-get 'name folder))
                                     "the default")))
           (r (scooter-retention-of conv (cdr at) (car at) default)))
      (cond
       (r (let ((due (plist-get r :at))
                (left (scooter-retention-left r))
                (why (format "after %s idle, %s" (scooter-retention-label (plist-get r :hours))
                             (funcall whose (plist-get r :from)))))
            (if (not due) why
              (concat (propertize (concat (scooter-list--date due) (and left (format " (in %s)" left)))
                                  'font-lock-face (if left 'scooter-list-expiring 'default))
                      ", " why))))
       ((or (eq (alist-get 'starred conv) t) (equal (cdr at) "starred")) "never, starred")
       (set (format "never, %s" (funcall whose (cdr set))))
       ((eql default 0) "never, the default")))))

(defun scooter-list--date (ms)
  "Format epoch MS as a local date and time."
  (format-time-string "%Y-%m-%d %H:%M" (/ ms 1000.0)))

(defun scooter-list--insert-detail (label &rest fields)
  "Insert a details line: LABEL, then FIELDS at successive tab stops.
Insert nothing when the last field is empty."
  (let ((value (car (last fields))))
    (unless (string-empty-p (or value ""))
      ;; Plain spaces first: a display stretch where a fold's hidden text
      ;; starts is still drawn, and would indent the line after the fold.
      (let ((line (make-string 5 ?\s)))
        (cl-loop for text in (cons (propertize label 'font-lock-face 'scooter-list-dim) (butlast fields))
                 for col in '(16 26 42)
                 do (setq line (scooter-list--pad-to (concat line text) col)))
        (insert line value "\n")))))

(defun scooter-list--insert-details (server conv)
  "Insert CONV's details, shown when its row on SERVER is expanded."
  (let ((created (alist-get 'createdAt conv))
        (label "links"))
    (scooter-list--insert-detail "id" (propertize (alist-get 'id conv) 'font-lock-face 'scooter-list-model))
    (scooter-list--insert-detail "title" (alist-get 'title conv))
    (when (numberp created)
      (scooter-list--insert-detail
       "created" (format "%s (%s ago)" (scooter-list--date created) (scooter-list--age created))))
    (scooter-list--insert-detail
     "state" (string-join (delq nil (list (scooter-list--state conv) (alist-get 'visibility conv)
                                          (and (scooter-oneshot-p server conv)
                                               (propertize "one-shot" 'help-echo scooter-oneshot-help))))
                          " · "))
    (scooter-list--insert-detail "owner" (alist-get 'owner conv))
    (scooter-list--insert-detail "cleanup" (scooter-list--cleanup server conv))
    (dolist (link (scooter-list--links conv))
      (let ((short (scooter-list--link-label link))
            (source (alist-get 'source link)))
        (scooter-list--insert-detail
         label (or source "") (or (alist-get 'resourceType link) "")
         (string-join (delq nil (list (and (not (equal short source))
                                           (scooter-link-decorate link short 'scooter-list-link))
                                      (string-join (delq nil (list (scooter-link-state-label link)
                                                                   (or (alist-get 'title link)
                                                                       (alist-get 'url link))))
                                                   ": ")))
                      " ")))
      (setq label ""))
    (scooter-list--insert-detail
     "url" (propertize (scooter-server-url server (format "/chat/%s" (alist-get 'id conv)))
                       'font-lock-face 'link))))

(defun scooter-list--insert-conversation (server conv)
  "Insert one row for CONV on SERVER, its details folded beneath."
  (magit-insert-section (scooter-conversation-section (cons server conv) t)
    (magit-insert-heading (let ((scooter-list--row-retention (scooter-list--retention server conv)))
                            (scooter-list--row conv)))
    (magit-insert-section-body
      (scooter-list--insert-details server conv))))

;;;; Folders

(defvar-local scooter-list--folders nil
  "Each server's folders as last fetched, (SERVER . PLIST).
See `scooter-list--fetch-folders'.")

(defvar-local scooter-list--folded nil
  "Keys of the folder sections shown folded, as (SERVER . FOLDER-ID).
The Folders heading's folder id is `folders'.")

(defvar scooter-list--folds-loaded nil
  "Non-nil once `scooter-list-folds-file' has been read.")

(defvar scooter-list--saved-folds nil
  "Folded keys of every list buffer, as `scooter-list-folds-file' keeps them.")

(defun scooter-list--board-ids (server)
  "Return the folder ids of SERVER's kanban boards; none without kanban."
  (condition-case nil
      (mapcar (lambda (b) (alist-get 'folder b))
              (alist-get 'boards (scooter-request server "GET" "/contrib-api/kanban/boards")))
    (error nil)))

(defun scooter-list--fetch-folders (server)
  "Return SERVER's folders as a plist, or nil when it serves none.
:folders the folders, Starred included; :placements conversation id
symbol → folder id; :placed nil when SERVER withholds placements, as it
does from an API key; :boards the kanban boards' folder ids."
  (condition-case nil
      (let ((reply (scooter-request server "GET" "/folders")))
        (list :folders (alist-get 'folders reply)
              :placements (alist-get 'placements reply)
              :placed (and (assq 'placements reply) t)
              :boards (scooter-list--board-ids server)))
    (error nil)))

(defun scooter-list--folder (folders id)
  "Return the folder ID among FOLDERS."
  (seq-find (lambda (f) (equal (alist-get 'id f) id)) folders))

(defun scooter-list--folder-depth (folders id)
  "Return folder ID's level among FOLDERS, 1 at the top."
  (let ((depth 0) (f (scooter-list--folder folders id)))
    (while (and f (<= depth scooter-list-max-folder-depth))
      (setq depth (1+ depth)
            f (and (alist-get 'parentId f) (scooter-list--folder folders (alist-get 'parentId f)))))
    depth))

(defun scooter-list--folder-path (folders id)
  "Return folder ID's name with its ancestors', like \"Work / Scooter\"."
  (let (names (f (scooter-list--folder folders id)))
    (while (and f (<= (length names) scooter-list-max-folder-depth))
      (push (alist-get 'name f) names)
      (setq f (and (alist-get 'parentId f) (scooter-list--folder folders (alist-get 'parentId f)))))
    (string-join names " / ")))

(defun scooter-list--user-folder-p (folder)
  "Non-nil when FOLDER is one of the user's, not Starred."
  (equal (alist-get 'kind folder) "user"))

(defun scooter-list--children (folders parent)
  "Return the user folders among FOLDERS directly in PARENT, by position.
PARENT nil is the top level."
  (cl-sort (seq-filter (lambda (f) (and (scooter-list--user-folder-p f)
                                        (equal (alist-get 'parentId f) parent)))
                       folders)
           #'< :key (lambda (f) (or (alist-get 'position f) 0))))

(defun scooter-list--board-of (info id)
  "Return the board folder holding folder ID in INFO, itself included."
  (let ((folders (plist-get info :folders)) (boards (plist-get info :boards)) found)
    (while (and id (not found))
      (if (member id boards) (setq found id)
        (setq id (alist-get 'parentId (scooter-list--folder folders id)))))
    found))

(defun scooter-list--home (info conv)
  "Return the folder id CONV shows under in INFO.
That is a folder, a board, `starred', or nil for Recent; a conversation
filed in a board's stage shows under the board."
  (let* ((placed (alist-get (intern (alist-get 'id conv)) (plist-get info :placements)))
         (folder (and placed (scooter-list--folder (plist-get info :folders) placed))))
    (cond ((equal placed "starred") 'starred)
          ((and folder (scooter-list--user-folder-p folder))
           (or (scooter-list--board-of info placed) placed))
          ((eq (alist-get 'starred conv) t) 'starred))))

(defun scooter-list--drafts-last (convs)
  "Return CONVS with unsent ones last, where the web shows them."
  (append (seq-remove #'scooter-list-draft-p convs) (seq-filter #'scooter-list-draft-p convs)))

(defun scooter-list--count (n)
  "Format N as a heading's count."
  (propertize (format " (%d)" n) 'font-lock-face 'scooter-list-dim))

(defun scooter-list--hidden-p (server id)
  "Non-nil when SERVER's folder ID is folded."
  (and (member (cons server id) scooter-list--folded) t))

(defun scooter-list--insert-group (server group icon label members)
  "Insert GROUP, a heading with ICON and LABEL over MEMBERS' rows on SERVER."
  (when members
    (magit-insert-section (scooter-group-section group)
      (magit-insert-heading
        (propertize icon 'font-lock-face 'scooter-list-star)
        (propertize (format "%s (%d)" label (length members))
                    'font-lock-face 'magit-section-heading))
      (dolist (c members) (scooter-list--insert-conversation server c)))))

(defun scooter-list--policy (folder)
  "Return FOLDER's own retention policy for its heading, or \"\"."
  (if-let* ((hours (scooter-retention-own folder)))
      (propertize (concat "  " (scooter-retention-icon (zerop hours) 'scooter-list-dim)
                          (and (> hours 0)
                               (propertize (concat " " (scooter-retention-label hours))
                                           'font-lock-face 'scooter-list-dim)))
                  'help-echo (if (zerop hours) "Conversations here are kept forever"
                               (format "Conversations here are deleted after %s idle"
                                       (scooter-retention-label hours))))
    ""))

(defun scooter-list--insert-folder (server info folder homes indent)
  "Insert SERVER's FOLDER from INFO, with its rows and subfolders.
HOMES maps folder ids to their conversations; INDENT prefixes the heading."
  (let* ((id (alist-get 'id folder))
         (board (member id (plist-get info :boards)))
         (rows (alist-get id homes nil nil #'equal)))
    (if board
        (magit-insert-section (scooter-board-section (cons server folder))
          (magit-insert-heading
            indent (propertize "▦ " 'font-lock-face 'scooter-list-dim)
            (propertize (alist-get 'name folder) 'font-lock-face 'scooter-list-folder)
            (scooter-list--count (length rows))
            (scooter-list--policy folder)
            (propertize "  board, RET opens it" 'font-lock-face 'scooter-list-dim)))
      (magit-insert-section (scooter-folder-section (cons server folder)
                                                    (scooter-list--hidden-p server id))
        (magit-insert-heading
          indent (propertize (alist-get 'name folder) 'font-lock-face 'scooter-list-folder)
          (scooter-list--count (length rows))
          (scooter-list--policy folder))
        (dolist (c (scooter-list--drafts-last rows)) (scooter-list--insert-conversation server c))
        (dolist (child (scooter-list--children (plist-get info :folders) id))
          (scooter-list--insert-folder server info child homes (concat indent "  ")))))))

(defun scooter-list--insert-folders (server convs info)
  "Insert SERVER's CONVS by folder, as the web sidebar shows them, from INFO."
  (let* ((homes (seq-group-by (lambda (c) (scooter-list--home info c)) convs))
         (tops (scooter-list--children (plist-get info :folders) nil))
         (boards (plist-get info :boards)))
    (scooter-list--insert-group server 'starred "★ " "Starred" (alist-get 'starred homes))
    (when tops
      (magit-insert-section (scooter-folders-section server (scooter-list--hidden-p server 'folders))
        (magit-insert-heading
          (propertize "Folders" 'font-lock-face 'magit-section-heading)
          (scooter-list--count (length tops)))
        ;; The user's own folders first, then the boards.
        (dolist (f (append (seq-remove (lambda (f) (member (alist-get 'id f) boards)) tops)
                           (seq-filter (lambda (f) (member (alist-get 'id f) boards)) tops)))
          (scooter-list--insert-folder server info f homes "  "))))
    (scooter-list--insert-recent server (alist-get nil homes))))

(defun scooter-list--insert-recent (server convs)
  "Insert SERVER's unfiled CONVS: Recent, then One-shot."
  (let ((oneshots (seq-filter (lambda (c) (scooter-oneshot-p server c)) convs)))
    (scooter-list--insert-group server 'recent "" "Recent"
                                (scooter-list--drafts-last (seq-difference convs oneshots #'eq)))
    (scooter-list--insert-group server 'oneshot (concat scooter-oneshot-icon " ") "One-shot"
                                oneshots)))

(defun scooter-list--insert-table (server convs)
  "Insert SERVER's CONVS, starred ones first."
  (let ((starred (seq-group-by (lambda (c) (eq (alist-get 'starred c) t)) convs)))
    (scooter-list--insert-group server 'starred "★ " "Starred" (alist-get t starred))
    (scooter-list--insert-recent server (alist-get nil starred))))

;;;; Remembered folds

(defun scooter-list--load-folds ()
  "Read `scooter-list-folds-file' once."
  (unless scooter-list--folds-loaded
    (setq scooter-list--folds-loaded t
          scooter-list--saved-folds
          (ignore-errors
            (with-temp-buffer
              (insert-file-contents scooter-list-folds-file)
              (read (current-buffer)))))))

(defun scooter-list--note-folds ()
  "Record which folder sections this buffer shows folded."
  (when magit-root-section
    (let ((seen nil) (folded nil))
      (magit-map-sections
       (lambda (s)
         (let ((key (cond ((cl-typep s 'scooter-folder-section)
                           (cons (car (oref s value)) (alist-get 'id (cdr (oref s value)))))
                          ((cl-typep s 'scooter-folders-section)
                           (cons (oref s value) 'folders)))))
           (when key
             (push key seen)
             (when (oref s hidden) (push key folded)))))
       magit-root-section)
      ;; Folders not drawn this time (another view, an unreachable
      ;; server) keep their fold.
      (setq scooter-list--folded
            (append folded (seq-remove (lambda (k) (member k seen)) scooter-list--folded))))))

(defun scooter-list--save-folds ()
  "Write this buffer's folds to `scooter-list-folds-file' when they changed."
  (scooter-list--note-folds)
  (let* ((servers scooter-list--servers)
         (folds (delete-dups
                 (append scooter-list--folded
                         (seq-remove (lambda (k) (memq (car k) servers)) scooter-list--saved-folds)))))
    (unless (equal folds scooter-list--saved-folds)
      (setq scooter-list--saved-folds folds)
      (ignore-errors
        (with-temp-file scooter-list-folds-file
          (prin1 folds (current-buffer)))))))

(defun scooter-list--shown (server convs)
  "Return SERVER's CONVS less the one-shots, when they are hidden."
  (if (or scooter-list-show-oneshots (stringp convs)) convs
    (seq-remove (lambda (c) (scooter-oneshot-p server c)) convs)))

(defun scooter-list--insert-server (server all)
  "Insert SERVER's heading and conversations ALL, or the error string ALL."
  (let ((info (alist-get server scooter-list--folders))
        (convs (scooter-list--shown server all)))
    (setq scooter-list--server server)
    (magit-insert-section (scooter-server-section server)
      (magit-insert-heading
        (propertize (format "%s" server) 'font-lock-face 'scooter-list-server)
        (propertize (format "  %s" (scooter-server-url server)) 'font-lock-face 'scooter-list-dim)
        (propertize (scooter-version-label server) 'font-lock-face 'scooter-list-dim)
        (propertize (scooter-whoami-label server) 'font-lock-face 'scooter-list-dim)
        (propertize (if (stringp convs) "  unreachable"
                      (format "  %d conversation%s" (length convs) (if (= (length convs) 1) "" "s")))
                    'font-lock-face 'scooter-list-dim)
        (if (and (listp all) (/= (length all) (length convs)))
            (propertize (format ", %d one-shot%s hidden (O shows)" (- (length all) (length convs))
                                (if (= (- (length all) (length convs)) 1) "" "s"))
                        'font-lock-face 'scooter-list-dim)
          ""))
      (cond
       ((stringp convs)
        (insert "  " (propertize convs 'font-lock-face 'error) "\n"))
       (t
        (insert (scooter-list--header) "\n")
        (cond
         ((not (eq scooter-list-view 'folders)) (scooter-list--insert-table server convs))
         ((and info (not (plist-get info :placed)))
          (insert (propertize "  This sign-in can't see which folder holds what; showing the table.\n"
                              'font-lock-face 'scooter-list-dim))
          (scooter-list--insert-table server convs))
         (t (scooter-list--insert-folders server convs info)))))
      (insert "\n"))))

(defun scooter-list--render (data)
  "Render DATA, a list of (SERVER . CONVERSATIONS-OR-ERROR)."
  (let ((inhibit-read-only t)
        (pos (point)))
    (scooter-list--note-folds)
    (setq scooter-list--data data
          scooter-list--title-width (scooter-list--title-width))
    (erase-buffer)
    (magit-insert-section (root)
      (pcase-dolist (`(,server . ,convs) data)
        (scooter-list--insert-server server convs)))
    ;; A section drawn folded only marks it so; showing the root hides
    ;; each folded body, as magit's own refresh does.
    (let ((magit-section-cache-visibility nil))
      (magit-section-show magit-root-section))
    (goto-char (min pos (point-max)))))

(defun scooter-list--refit (win)
  "Redraw WIN's list when its width changes the Title column."
  (with-current-buffer (window-buffer win)
    (when (and scooter-list--data
               (/= scooter-list--title-width (scooter-list--title-width)))
      (save-excursion (scooter-list--render scooter-list--data)))))

(defun scooter-list-refresh ()
  "Refetch and redraw the list."
  (interactive)
  (let ((data (mapcar (lambda (s) (cons s (scooter-list--with-defaults s (scooter-list--fetch s))))
                      scooter-list--servers)))
    (setq scooter-list--folders
          (mapcar (lambda (d) (cons (car d) (and (listp (cdr d)) (scooter-list--fetch-folders (car d)))))
                  data))
    (scooter-list--render data)
    (scooter-list--save-folds)))

(defun scooter-list--fetch-default (server)
  "SERVER's default model for conversations with none picked, or nil."
  (or (scooter-server-get server :model)
      (ignore-errors (alist-get 'default (scooter-request server "GET" "/models")))))

(defun scooter-list--with-defaults (server convs)
  "CONVS, each without a model carrying SERVER's default as `defaultModel'."
  (if-let* (((listp convs))
            ((seq-some (lambda (c) (not (alist-get 'model c))) convs))
            (default (scooter-list--fetch-default server)))
      (mapcar (lambda (c) (if (alist-get 'model c) c (cons (cons 'defaultModel default) c))) convs)
    convs))

(defun scooter-list--save-all-folds ()
  "Save the folds of every list buffer, as Emacs exits."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (derived-mode-p 'scooter-list-mode)
        (scooter-list--save-folds)))))

(add-hook 'kill-emacs-hook #'scooter-list--save-all-folds)

(defun scooter-list--schedule-refresh (buf)
  "Refresh BUF soon, coalescing bursts of change events."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (unless (timerp scooter-list--refresh-timer)
        (setq scooter-list--refresh-timer
              (run-at-time 1 nil
                           (lambda ()
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (setq scooter-list--refresh-timer nil)
                                 (ignore-errors (scooter-list-refresh)))))))))))

(defun scooter-list--start-streams ()
  "Follow each shown server's change stream."
  (scooter-list--stop-streams)
  (let ((buf (current-buffer)))
    (dolist (server scooter-list--servers)
      (scooter-list--follow buf server))))

(defun scooter-list--follow (buf server)
  "Follow SERVER's change stream for BUF, reconnecting while BUF lives."
  (when (and (buffer-live-p buf)
             ;; The API-key endpoint serves no change stream; `g' refreshes.
             (not (scooter-server-api-key-p server)))
    (let ((proc (ignore-errors
                  ;; Quietly: not being signed in is no reason for a
                  ;; background stream to open the sign-in page.
                  (let ((scooter-auth-quiet t))
                    (scooter-http-stream server "/conversations/events"
                                         (lambda (frame)
                                           (unless (equal (alist-get 'kind frame) "snapshot")
                                             (scooter-list--schedule-refresh buf))))))))
      (unless proc
        (run-at-time 10 nil #'scooter-list--follow buf server))
      (when proc
        (set-process-sentinel
         proc (lambda (_p _e)
                (when (buffer-live-p buf)
                  (run-at-time 10 nil #'scooter-list--follow buf server))))
        (with-current-buffer buf (push proc scooter-list--streams))))))

(defun scooter-list--stop-streams ()
  "Stop this buffer's change streams."
  (dolist (p scooter-list--streams)
    (set-process-sentinel p #'ignore)
    (delete-process p))
  (setq scooter-list--streams nil))

(defun scooter-list--at-point ()
  "Return (SERVER . CONVERSATION) at point, or signal."
  (let ((section (magit-current-section)))
    (or (and (cl-typep section 'scooter-conversation-section) (oref section value))
        (user-error "No conversation here"))))

(defun scooter-list--server-at-point ()
  "Return the server whose section contains point."
  (let ((s (magit-current-section)))
    (while (and s (not (cl-typep s 'scooter-server-section)))
      (setq s (oref s parent)))
    (if s (oref s value) (scooter-current-server))))

(defun scooter-list--id (entry) (alist-get 'id (cdr entry)))

(defun scooter-list-open ()
  "Open the conversation at point in agent-shell.
On a board, open it in `scooter-kanban'; on a folder, fold or unfold it."
  (interactive)
  (let ((section (magit-current-section)))
    (cond
     ((cl-typep section 'scooter-board-section)
      (let ((value (oref section value)))
        (scooter-kanban-goto-board (car value) (alist-get 'id (cdr value)))))
     ((cl-typep section '(or scooter-folder-section scooter-folders-section))
      (magit-section-toggle section))
     (t (let ((e (scooter-list--at-point)))
          (scooter-open (car e) (scooter-list--id e)))))))

(defun scooter-list--section-up (class)
  "Return the nearest section of CLASS at or around point."
  (let ((s (magit-current-section)))
    (while (and s (not (cl-typep s class)))
      (setq s (oref s parent)))
    s))

(defun scooter-list--folder-at-point ()
  "Return (SERVER . FOLDER) for the folder at or around point, or nil."
  (when-let* ((s (scooter-list--section-up 'scooter-folder-section)))
    (oref s value)))

(defun scooter-list--info (server)
  "Return SERVER's folders as last fetched, or signal."
  (or (alist-get server scooter-list--folders)
      (user-error "No folders on %s" server)))

(defun scooter-list--changeable (server)
  "Return SERVER's folder info if this sign-in may change folders; else signal."
  (let ((info (scooter-list--info server)))
    (unless (plist-get info :placed)
      (user-error "Folders on %s change only with a browser sign-in" server))
    info))

(defun scooter-list--open-folder (server folder)
  "Signal unless SERVER's FOLDER may be renamed, deleted or nested in."
  (when (or (eq (alist-get 'locked folder) t)
            (scooter-list--board-of (alist-get server scooter-list--folders) (alist-get 'id folder)))
    (user-error "%s is managed by Scooter, not by you" (alist-get 'name folder))))

(defun scooter-list-new (text &optional oneshot)
  "Start a conversation with TEXT on the server at point.
In a folder, start an empty one filed there, and open it: it is filed
before its first message, typed in the shell, so that run sees its folder.
With ONESHOT, interactively a prefix argument, it is a one-shot."
  (interactive (list (and (not (scooter-list--folder-at-point))
                          (if (scooter-list--section-up 'scooter-board-section)
                              (user-error "RET opens the board; `c' on a stage there adds a card")
                            (read-string (if current-prefix-arg "New one-shot: " "New conversation: "))))
                     (and current-prefix-arg t)))
  (if-let* ((at (scooter-list--folder-at-point)))
      (scooter-list--new-in (car at) (cdr at) oneshot)
    (scooter-new (scooter-list--server-at-point) text nil oneshot)))

(defun scooter-list--new-in (server folder &optional oneshot)
  "Start an empty conversation on SERVER filed in FOLDER, and open it.
With ONESHOT, it is a one-shot."
  (let ((id (scooter-models-create server nil oneshot)))
    (scooter-list--file server id (alist-get 'id folder))
    (revert-buffer)
    (scooter-open server id)
    id))

(defun scooter-list--file (server id folder-id)
  "File SERVER's conversation ID in FOLDER-ID; nil unfiles it."
  (scooter-request server "PUT" (format "/conversations/%s/folder" (url-hexify-string id))
                   `((folderId . ,folder-id))))

(defun scooter-list--read-folder (server prompt &optional none filter)
  "Read one of SERVER's own folders with PROMPT, by its path; return its id.
NONE, when non-nil, is offered too and returns nil.  FILTER, when
non-nil, keeps only the folders it accepts.  Boards and other folders
only a service changes are never offered."
  (let* ((info (scooter-list--info server))
         (folders (plist-get info :folders))
         (table (delq nil
                      (mapcar (lambda (f)
                                (and (scooter-list--user-folder-p f)
                                     (not (eq (alist-get 'locked f) t))
                                     (not (scooter-list--board-of info (alist-get 'id f)))
                                     (or (null filter) (funcall filter f))
                                     (cons (scooter-list--folder-path folders (alist-get 'id f))
                                           (alist-get 'id f))))
                              folders)))
         (table (if none (cons (cons none nil) table) table)))
    (unless table (user-error "No folders on %s; `+' makes one" server))
    (cdr (assoc (completing-read prompt table nil t) table))))

(defun scooter-list-move ()
  "Move the conversation at point into one of your folders, or back to Recent.
Kanban boards are left out: `scooter-kanban-file' puts it on one."
  (interactive)
  (pcase-let* ((`(,server . ,conv) (scooter-list--at-point))
               (folder (scooter-list--read-folder server "Move to folder: " "Recent")))
    (scooter-list--file server (alist-get 'id conv) folder)
    (revert-buffer)
    (message "Moved to %s" (if folder (scooter-list--folder-path
                                       (plist-get (scooter-list--info server) :folders) folder)
                             "Recent"))))

(defun scooter-list-new-folder (name &optional top)
  "Make a folder called NAME inside the folder at point.
At the top level when point is on no folder, or TOP (prefix argument)."
  (interactive (list (read-string "New folder: ") current-prefix-arg))
  (let* ((at (and (not top) (scooter-list--folder-at-point)))
         (server (if at (car at) (scooter-list--server-at-point)))
         (info (scooter-list--changeable server))
         (parent (and at (alist-get 'id (cdr at)))))
    (when (string-empty-p (string-trim name)) (user-error "A folder needs a name"))
    (when at
      (scooter-list--open-folder server (cdr at))
      (when (>= (scooter-list--folder-depth (plist-get info :folders) parent) scooter-list-max-folder-depth)
        (user-error "Folders nest %d deep at most" scooter-list-max-folder-depth)))
    (scooter-request server "POST" "/folders"
                     `((name . ,(string-trim name)) ,@(and parent `((parentId . ,parent)))))
    (revert-buffer)))

(defun scooter-list--folder-or-read (prompt)
  "Return (SERVER . FOLDER) at point, or read one of the server's with PROMPT."
  (or (scooter-list--folder-at-point)
      (let* ((server (scooter-list--server-at-point))
             (id (scooter-list--read-folder server prompt)))
        (cons server (scooter-list--folder (plist-get (scooter-list--info server) :folders) id)))))

(defun scooter-list-rename-folder (at name)
  "Rename AT, the (SERVER . FOLDER) at point, to NAME."
  (interactive (let ((at (scooter-list--folder-or-read "Rename folder: ")))
                 (list at (read-string "Name: " (alist-get 'name (cdr at))))))
  (pcase-let ((`(,server . ,folder) at))
    (scooter-list--changeable server)
    (scooter-list--open-folder server folder)
    (when (string-empty-p (string-trim name)) (user-error "A folder needs a name"))
    (scooter-request server "PATCH" (format "/folders/%s" (url-hexify-string (alist-get 'id folder)))
                     `((name . ,(string-trim name))))
    (revert-buffer)))

(defun scooter-list-delete-folder (&optional subfolders)
  "Delete the folder at point; its contents move up a level.
With SUBFOLDERS (prefix argument), delete its subfolders too; their
conversations go back to Recent."
  (interactive "P")
  (pcase-let ((`(,server . ,folder) (scooter-list--folder-or-read "Delete folder: ")))
    (scooter-list--changeable server)
    (scooter-list--open-folder server folder)
    (when (yes-or-no-p (format "Delete folder %s%s? " (alist-get 'name folder)
                               (if subfolders " and its subfolders" "")))
      (scooter-request server "DELETE"
                       (concat (format "/folders/%s" (url-hexify-string (alist-get 'id folder)))
                               (if subfolders "?subfolders=delete" "")))
      (revert-buffer))))

(defun scooter-list-toggle-oneshots ()
  "Show or hide one-shot conversations."
  (interactive)
  (setq scooter-list-show-oneshots (not scooter-list-show-oneshots))
  (scooter-list--render scooter-list--data)
  (message "One-shots %s" (if scooter-list-show-oneshots "shown" "hidden")))

(defun scooter-list--inherited (server folders folder)
  "Label the policy FOLDER on SERVER falls back to, among FOLDERS."
  (let ((above (and (alist-get 'parentId folder)
                    (scooter-retention-effective folders (alist-get 'parentId folder))))
        (default (scooter-retention-default server)))
    (cond (above (format "Same as %s (%s)" (alist-get 'name (cdr above))
                         (scooter-retention-label (car above))))
          (default (format "Default (%s)" (scooter-retention-label default)))
          (t "Default"))))

(defun scooter-list-retention (at hours)
  "Delete conversations in AT, a (SERVER . FOLDER), after HOURS idle.
HOURS 0 keeps them forever; nil returns to the policy above it.  Offers
the web's choices: the inherited one, presets, and Custom…."
  (interactive
   (let ((board (scooter-list--section-up 'scooter-board-section)))
     (when board
       (scooter-list--open-folder (car (oref board value)) (cdr (oref board value))))
     (let* ((at (scooter-list--folder-or-read "Retention policy of folder: "))
            (folders (plist-get (scooter-list--info (car at)) :folders)))
       (scooter-list--open-folder (car at) (cdr at))
       (list at (scooter-retention-read (scooter-retention-own (cdr at))
                                        (scooter-list--inherited (car at) folders (cdr at)))))))
  (pcase-let ((`(,server . ,folder) at))
    (scooter-list--changeable server)
    (scooter-list--open-folder server folder)
    (scooter-request server "PATCH" (format "/folders/%s" (url-hexify-string (alist-get 'id folder)))
                     `((conversationLifetimeHours . ,hours)))
    (revert-buffer)
    (message "%s: %s" (alist-get 'name folder)
             (cond ((null hours) "back to the policy above it")
                   ((zerop hours) "conversations kept forever")
                   (t (format "conversations deleted after %s idle" (scooter-retention-label hours)))))))

(defun scooter-list-toggle-view ()
  "Switch this list between the folder view and the flat table."
  (interactive)
  (setq-local scooter-list-view (if (eq scooter-list-view 'folders) 'table 'folders))
  (scooter-list--render scooter-list--data)
  (message "Showing %s" (if (eq scooter-list-view 'folders) "folders" "the table")))

(defun scooter-list-star ()
  "Toggle the star on the conversation at point."
  (interactive)
  (let ((e (scooter-list--at-point)))
    (scooter-request (car e) "PATCH" (format "/conversations/%s/starred" (scooter-list--id e))
                     `((starred . ,(if (eq (alist-get 'starred (cdr e)) t) :json-false t))))
    (revert-buffer)))

(defun scooter-list-retitle (title)
  "Set the conversation at point's TITLE."
  (interactive (list (read-string "Title: " (alist-get 'title (cdr (scooter-list--at-point))))))
  (let ((e (scooter-list--at-point)))
    (scooter-request (car e) "PATCH" (format "/conversations/%s/title" (scooter-list--id e))
                     `((title . ,title)))
    (revert-buffer)))

(defun scooter-list-cancel ()
  "Stop the run of the conversation at point."
  (interactive)
  (let ((e (scooter-list--at-point)))
    (when (yes-or-no-p (format "Stop the run in %s? " (scooter-slug (alist-get 'title (cdr e)) (scooter-list--id e))))
      (scooter-request (car e) "POST" (format "/conversations/%s/cancel" (scooter-list--id e))))))

(defun scooter-list-suspend ()
  "Suspend the sandbox of the conversation at point."
  (interactive)
  (let ((e (scooter-list--at-point)))
    (scooter-request (car e) "POST" (format "/conversations/%s/suspend" (scooter-list--id e)))
    (revert-buffer)))

(defun scooter-list--url (entry &optional files)
  "Return ENTRY's browser URL, or its files viewer when FILES."
  (scooter-server-url (car entry)
                      (if files (format "/c/%s/files/" (scooter-list--id entry))
                        (format "/chat/%s" (scooter-list--id entry)))))

(defun scooter-list-files ()
  "Open the files viewer of the conversation at point in a browser."
  (interactive)
  (browse-url (scooter-list--url (scooter-list--at-point) t)))

(defun scooter-list-browse ()
  "Open the conversation at point in a browser."
  (interactive)
  (browse-url (scooter-list--url (scooter-list--at-point))))

(defun scooter-list-copy-url ()
  "Copy the browser URL of the conversation at point."
  (interactive)
  (let ((url (scooter-list--url (scooter-list--at-point))))
    (kill-new url)
    (message "Copied %s" url)))

(provide 'scooter-list)
;;; scooter-list.el ends here
