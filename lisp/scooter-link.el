;;; scooter-link.el --- Labels, icons and states for linked resources  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; A conversation's links are the PRs, issues, threads and pages it came
;; from or made, each a `source' and `resourceType'.  This names each kind
;; as the web UI's chips do, after its source's icon: nerd-icons' when
;; installed, else a dot in the source's colour.  A PR or MR whose state
;; the forge reported (open, draft, merged, closed) is drawn in that
;; state's colour after a git icon instead.  `scooter-list', the kanban
;; board and `scooter-links' all label links here.

;;; Code:

(require 'subr-x)
(require 'url-parse)

(declare-function nerd-icons-octicon "nerd-icons" (icon-name &rest args))
(declare-function nerd-icons-devicon "nerd-icons" (icon-name &rest args))
(declare-function nerd-icons-mdicon "nerd-icons" (icon-name &rest args))

(defcustom scooter-link-icons t
  "Non-nil puts an icon before each link: its source's, or a PR's state.
Icons come from nerd-icons when installed, else a dot in the source's
colour.  Without icons, a PR or MR still takes its state's colour."
  :type 'boolean
  :group 'scooter)

(defcustom scooter-link-sources
  '(("github" "GitHub" "nf-dev-github" nil)
    ("gitlab" "GitLab" "nf-dev-gitlab" "#FC6D26")
    ("jira" "Jira" "nf-dev-jira" "#0052CC")
    ("slack" "Slack" "nf-dev-slack" "#E01E5A")
    ("atlassian-confluence" "Confluence" "nf-dev-confluence" "#1868DB"))
  "Each link source's label, nerd-icons name and colour, as the web UI's chips.
A nil colour takes the theme's foreground, as GitHub's black mark does."
  :group 'scooter
  :type '(repeat (list (string :tag "Source") (string :tag "Label")
                       (string :tag "nerd-icons name") (choice (const nil) color))))

(defconst scooter-link-kinds
  '((("github" . "pr") . "PR")
    (("github" . "pull_request") . "PR")
    (("github" . "issue") . "issue")
    (("gitlab" . "mr") . "MR")
    (("gitlab" . "merge_request") . "MR")
    (("gitlab" . "issue") . "issue")
    (("jira" . "issue") . "issue")
    (("slack" . "thread") . "thread")
    (("atlassian-confluence" . "page") . "page"))
  "The noun for each (SOURCE . RESOURCE-TYPE) the server links.
Broker auto-links say pr and mr; webhooks say pull_request and
merge_request.  Any other kind reads as its resource type.")

(defun scooter-link--source (link)
  "LINK's row in `scooter-link-sources', or nil."
  (assoc (alist-get 'source link) scooter-link-sources))

(defun scooter-link-source-label (link)
  "LINK's source as the web UI names it.
A GitHub link off github.com adds its host, the one sign of which
GitHub profile made it."
  (let* ((source (or (alist-get 'source link) "link"))
         (label (or (nth 1 (scooter-link--source link)) (capitalize source)))
         (host (and (equal source "github") (scooter-link--host link))))
    (if (and host (not (member host '("github.com" "www.github.com"))))
        (format "%s (%s)" label host)
      label)))

(defun scooter-link--host (link)
  "The host of LINK's URL, or nil."
  (when-let* ((url (alist-get 'url link)))
    (url-host (url-generic-parse-url url))))

(defun scooter-link-kind (link)
  "LINK's noun: PR, issue, MR, thread, page, else its resource type."
  (let ((type (alist-get 'resourceType link)))
    (or (alist-get (cons (alist-get 'source link) type) scooter-link-kinds nil nil #'equal)
        (and type (string-replace "_" " " type)))))

(defun scooter-link-number (link)
  "LINK's short reference: #12 for a PR or issue, !12 for an MR, a Jira key."
  (let ((url (or (alist-get 'url link) ""))
        (title (or (alist-get 'title link) "")))
    (cond
     ((string-match "/merge_requests/\\([0-9]+\\)" url) (concat "!" (match-string 1 url)))
     ((string-match "/\\(?:pull\\|pulls\\|issues\\)/\\([0-9]+\\)" url) (concat "#" (match-string 1 url)))
     ((and (equal (alist-get 'source link) "jira")
           (or (and (string-match "/browse/\\([A-Z][A-Z0-9_]*-[0-9]+\\)" url) (match-string 1 url))
               (and (string-match "\\`\\([A-Z][A-Z0-9_]*-[0-9]+\\)\\'" title) (match-string 1 title))))))))

(defun scooter-link-source-icon (link)
  "LINK's source icon, or nil when `scooter-link-icons' is off."
  (when scooter-link-icons
    (pcase-let ((`(,_ ,_ ,name ,color) (scooter-link--source link)))
      (if (require 'nerd-icons nil t)
          (if name
              (nerd-icons-devicon name :face (if color `(:foreground ,color) 'default))
            (nerd-icons-mdicon "nf-md-link" :face 'shadow))
        (propertize "●" 'font-lock-face (if color `(:foreground ,color) (if name 'default 'shadow)))))))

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
  (member (scooter-link-kind link) '("PR" "MR")))

(defun scooter-link-label (link &optional short face)
  "LINK's label, its icon first.
In full, \"GitHub PR #12: title\", after a PR's state (\"Merged: \");
SHORT, for a list's narrow column, just #12, !12 or a Jira key, else the
source.  FACE is the text's `font-lock-face', leaving the icon its own
colour; a PR or MR with a known state takes the state's colour instead."
  (let* ((number (scooter-link-number link))
         (title (alist-get 'title link))
         (title (and title (not (equal title number)) title))
         (text (if short
                   (or number (scooter-link-source-label link))
                 (let ((head (string-join
                              (delq nil (list (scooter-link-source-label link)
                                              (scooter-link-kind link)
                                              ;; A webhook title like "o/r #12" already has it.
                                              (and number (not (and title (string-search number title)))
                                                   number)))
                              " ")))
                   (string-join (delq nil (list (scooter-link-state-label link) head title))
                                ": ")))))
    (if (scooter-link-state link)
        (scooter-link-decorate link text face)
      (let ((icon (scooter-link-source-icon link)))
        (when face (setq text (propertize text 'font-lock-face face)))
        (propertize (if icon (concat icon " " text) text) 'help-echo (alist-get 'url link))))))

;;;###autoload
(defun scooter-toggle-link-icons ()
  "Toggle link icons, and redraw this buffer."
  (interactive)
  (setq scooter-link-icons (not scooter-link-icons))
  (when (derived-mode-p 'scooter-list-mode 'scooter-kanban-mode)
    (revert-buffer))
  (message "Scooter: link icons %s" (if scooter-link-icons "on" "off")))

(provide 'scooter-link)
;;; scooter-link.el ends here
