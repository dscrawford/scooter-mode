;;; scooter-link.el --- A linked PR or MR's state, as the web UI draws it  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; A forge's webhooks record a linked PR or MR's state on its link: open,
;; draft, merged or closed.  The web UI draws it as a git icon in GitHub's
;; colours; here a link label takes the same colour and a tooltip naming
;; the state, after a nerd-icons git icon when that package is installed
;; and `scooter-link-icons' is on.  A link with no known state is drawn
;; as before.

;;; Code:

(require 'subr-x)

(declare-function nerd-icons-octicon "nerd-icons" (icon-name &rest args))

(defcustom scooter-link-icons t
  "Non-nil draws a PR or MR's state as a nerd-icons git icon, when installed.
Without the icon, its label still takes the state's colour and tooltip."
  :type 'boolean
  :group 'scooter)

(defface scooter-link-open '((((background dark)) :foreground "#4ade80")
                             (t :foreground "#16a34a"))
  "Face for an open PR or MR."
  :group 'scooter)

(defface scooter-link-draft '((t :inherit shadow))
  "Face for a draft PR or MR."
  :group 'scooter)

(defface scooter-link-merged '((((background dark)) :foreground "#c084fc")
                               (t :foreground "#9333ea"))
  "Face for a merged PR or MR."
  :group 'scooter)

(defface scooter-link-closed '((((background dark)) :foreground "#f87171")
                               (t :foreground "#dc2626"))
  "Face for a PR or MR closed without merging."
  :group 'scooter)

(defconst scooter-link--states
  '(("open" "Open" scooter-link-open "nf-oct-git_pull_request")
    ("draft" "Draft" scooter-link-draft "nf-oct-git_pull_request_draft")
    ("merged" "Merged" scooter-link-merged "nf-oct-git_merge")
    ("closed" "Closed" scooter-link-closed "nf-oct-git_pull_request_closed"))
  "Each state a forge records on a link: its label, face and octicon.")

(defun scooter-link-state (link)
  "Return LINK's state when it is one this client draws, else nil."
  (car (assoc (alist-get 'state link) scooter-link--states)))

(defun scooter-link-state-label (link)
  "Return LINK's state as a word (\"Merged\"), or nil when unknown."
  (nth 1 (assoc (scooter-link-state link) scooter-link--states)))

(defun scooter-link-icon (state)
  "Return STATE's git icon, or nil when icons are off or unavailable."
  (when-let* ((entry (assoc state scooter-link--states))
              ((and scooter-link-icons (require 'nerd-icons nil t))))
    (nerd-icons-octicon (nth 3 entry) :face (nth 2 entry))))

(defun scooter-link-decorate (link text &optional face)
  "Return TEXT, naming LINK, drawn in its state's colour after its icon.
The tooltip names the state and the link's title.  With no known state,
TEXT is drawn in FACE, if given, as it was before states existed."
  (if-let* ((entry (assoc (scooter-link-state link) scooter-link--states)))
      (let ((tip (string-join (delq nil (list (nth 1 entry) (alist-get 'title link))) ": ")))
        (concat (when-let* ((icon (scooter-link-icon (car entry))))
                  (concat (propertize icon 'help-echo tip) " "))
                (propertize text 'font-lock-face (nth 2 entry) 'help-echo tip)))
    (if face (propertize text 'font-lock-face face) text)))

(defun scooter-link-review-p (link)
  "Non-nil when LINK is a PR or MR."
  (member (alist-get 'resourceType link) '("pull_request" "merge_request")))

;;;###autoload
(defun scooter-toggle-link-icons ()
  "Toggle drawing PR and MR states as git icons, and redraw this buffer."
  (interactive)
  (setq scooter-link-icons (not scooter-link-icons))
  (when (derived-mode-p 'scooter-list-mode 'scooter-kanban-mode)
    (revert-buffer))
  (message "Scooter: link icons %s" (if scooter-link-icons "on" "off")))

(provide 'scooter-link)
;;; scooter-link.el ends here
