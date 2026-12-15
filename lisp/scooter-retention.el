;;; scooter-retention.el --- Conversation retention policies  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Scooter deletes a conversation once it has been idle longer than its
;; folder's retention policy, an idle lifetime in hours where 0 is
;; forever.  A folder without one takes its parent's, and a conversation
;; in no folder the server's default from /whoami.  Starred
;; conversations are never deleted.  These helpers label, read and
;; resolve those policies as the web UI's `retention.ts' does.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'scooter-http)
(require 'scooter-link)

(declare-function nerd-icons-mdicon "nerd-icons" (icon-name &rest args))

(defconst scooter-retention-max-hours 87600
  "The longest lifetime the server takes: ten years.")

(defconst scooter-retention-presets
  '((0 . "Never") (24 . "1 day") (168 . "1 week") (720 . "30 days"))
  "Lifetimes offered before Custom…, as (HOURS . LABEL).")

(defconst scooter-retention--units '(("hours" . 1) ("days" . 24) ("weeks" . 168))
  "Units Custom… offers, with their hours.")

(defconst scooter-retention--hour-ms 3600000.0
  "Milliseconds in an hour.")

(defun scooter-retention-label (hours)
  "Return HOURS as \"never\", \"1 day\", \"2 weeks\" or \"12 hours\"."
  (if (zerop hours) "never"
    (let* ((unit (cond ((zerop (% hours 168)) "week")
                       ((zerop (% hours 24)) "day")
                       (t "hour")))
           (n (/ hours (cdr (assoc (concat unit "s") scooter-retention--units)))))
      (format "%d %s%s" n unit (if (= n 1) "" "s")))))

;; DejaVu and most monospace fonts lack an hourglass; nerd-icons has one.
(defun scooter-retention-icon (forever &optional face)
  "Return the hourglass, or the infinity sign when FOREVER, in FACE.
It is a nerd-icons icon when installed and `scooter-link-icons' is on."
  (if (and scooter-link-icons (require 'nerd-icons nil t))
      (nerd-icons-mdicon (if forever "nf-md-infinity" "nf-md-timer_sand") :face face)
    (propertize (if forever "∞" "⧗") 'font-lock-face face)))

(defun scooter-retention-parse (amount unit)
  "Return the hours in AMOUNT of UNIT, or signal why they aren't a lifetime.
AMOUNT is a string as typed; UNIT is \"hours\", \"days\" or \"weeks\"."
  (let ((text (string-trim amount)))
    (unless (and (string-match-p "\\`[0-9]+\\'" text) (>= (string-to-number text) 1))
      (user-error "Enter a whole number, 1 or more"))
    (let ((hours (* (string-to-number text) (cdr (assoc unit scooter-retention--units)))))
      (when (> hours scooter-retention-max-hours) (user-error "At most 10 years"))
      hours)))

(defun scooter-retention-default (server)
  "Return SERVER's default lifetime in hours from its cached /whoami, or nil."
  (let ((hours (alist-get 'defaultLifetimeHours
                          (alist-get 'retention (scooter-whoami-cached server)))))
    (and (natnump hours) hours)))

(defun scooter-retention-own (folder)
  "Return FOLDER's own lifetime in hours, or nil when it inherits."
  (let ((hours (alist-get 'conversationLifetimeHours folder)))
    (and (natnump hours) hours)))

(defun scooter-retention--find (folders id)
  "Return the folder ID among FOLDERS."
  (seq-find (lambda (f) (equal (alist-get 'id f) id)) folders))

(defun scooter-retention-effective (folders id)
  "Return (HOURS . FOLDER), the nearest lifetime set at or above folder ID.
FOLDERS are the server's folders.  Nil means the server's default."
  (let ((f (scooter-retention--find folders id)) (depth 0) found)
    (while (and f (not found) (< depth 5))
      (if-let* ((hours (scooter-retention-own f)))
          (setq found (cons hours f))
        (setq depth (1+ depth)
              f (and (alist-get 'parentId f)
                     (scooter-retention--find folders (alist-get 'parentId f))))))
    found))

(defun scooter-retention-of (conv folder-id folders default)
  "Return CONV's retention as a plist, or nil when it is never deleted.
FOLDER-ID is where CONV is filed, \"starred\" or nil; FOLDERS the
server's folders; DEFAULT the server's default lifetime in hours, or nil
when unknown.  The plist has :hours, :from (the folder whose policy it
is, nil for the default) and, when CONV has an activity time, :at, the
epoch ms it falls due."
  (unless (or (eq (alist-get 'starred conv) t)
              (alist-get 'parentId conv)
              (equal folder-id "starred"))
    (let* ((set (and folder-id (scooter-retention-effective folders folder-id)))
           (hours (if set (car set) default))
           (active (alist-get 'lastActivityAt conv)))
      (when (and hours (> hours 0))
        `(:hours ,hours :from ,(cdr set)
                 ,@(and (numberp active)
                        `(:at ,(+ active (* hours scooter-retention--hour-ms)))))))))

(defun scooter-retention-left (retention &optional now)
  "Return the time RETENTION has left once it is due soon, like \"23h\".
Soon is the last tenth of its lifetime, and at least the last day, as
the web sidebar warns.  NOW is epoch ms, the current time by default."
  (when-let* ((at (plist-get retention :at)))
    (let ((left (- at (or now (* 1000 (float-time))))))
      (when (<= left (* scooter-retention--hour-ms (max (* (plist-get retention :hours) 0.1) 24)))
        (let ((h (floor left scooter-retention--hour-ms)))
          (cond ((< h 1) "<1h")
                ((< h 24) (format "%dh" h))
                (t (format "%dd" (/ h 24)))))))))

(defun scooter-retention-choices (current fallback)
  "Return the policy choices as (LABEL . VALUE), VALUE hours, nil or `custom'.
CURRENT is the folder's own lifetime, nil when it inherits; a custom one
is offered among the presets.  FALLBACK labels the inherited choice."
  (let ((presets (if (or (null current) (assq current scooter-retention-presets))
                     scooter-retention-presets
                   (cl-sort (cons (cons current (scooter-retention-label current))
                                  (copy-sequence scooter-retention-presets))
                            (lambda (a b) (cond ((zerop a) t) ((zerop b) nil) (t (< a b))))
                            :key #'car))))
    (append (list (cons fallback nil))
            (mapcar (lambda (p) (cons (cdr p) (car p))) presets)
            (list (cons "Custom…" 'custom)))))

(defun scooter-retention-read (current fallback)
  "Read a retention policy; return its hours, or nil to inherit.
CURRENT and FALLBACK are as for `scooter-retention-choices'.  Custom…
reads a number and a unit, from 1 hour to 10 years."
  (let* ((choices (scooter-retention-choices current fallback))
         (labels (mapcar #'car choices))
         ;; Keep the web's order: completion UIs would sort it.
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      '(metadata (display-sort-function . identity) (cycle-sort-function . identity))
                    (complete-with-action action labels string pred))))
         (pick (cdr (assoc (completing-read "Delete conversations idle for: " table nil t nil nil
                                            (car (rassoc current choices)))
                           choices))))
    (if (not (eq pick 'custom)) pick
      (let* ((split (and current (> current 0)
                         (seq-find (lambda (u) (zerop (% current (cdr u))))
                                   (reverse scooter-retention--units))))
             (unit (completing-read "Unit: " (mapcar #'car scooter-retention--units) nil t nil nil
                                    (if split (car split) "days"))))
        (scooter-retention-parse
         (read-string (format "Number of %s: " unit)
                      (and split (equal unit (car split))
                           (number-to-string (/ current (cdr split)))))
         unit)))))

(provide 'scooter-retention)
;;; scooter-retention.el ends here
