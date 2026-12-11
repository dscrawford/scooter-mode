;;; scooter-grants-test.el --- Tests for a conversation's grants  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter)
(require 'scooter-grants)

(setq auth-sources nil)

(defconst scooter-grants-test--dir (file-name-directory (or load-file-name buffer-file-name))
  "This file's directory, captured at load time.")

(defmacro scooter-grants-test-with-buffer (&rest body)
  "Run BODY in conversation c1's grants buffer on a fresh fake server.
`posts' holds the paths POSTed, newest first."
  (declare (indent 0))
  `(let* ((proc (start-process "fake-scooter" (generate-new-buffer " *fake*") "emacs" "-Q" "--batch" "-l"
                               (expand-file-name "fake-server.el" scooter-grants-test--dir)))
          (port nil)
          (posts nil)
          (request (symbol-function 'scooter-request)))
     (unwind-protect
         (progn
           (with-current-buffer (process-buffer proc)
             (with-timeout (10 (error "Fake server didn't start"))
               (while (not (string-match "^\\([0-9]+\\)$" (buffer-string)))
                 (accept-process-output proc 0.1)))
             (setq port (match-string 1 (buffer-string))))
           (let ((scooter-servers `((home :url ,(format "http://127.0.0.1:%s" port)))))
             (cl-letf (((symbol-function 'scooter-request)
                        (lambda (server method path &optional body)
                          (when (equal method "POST") (push path posts))
                          (funcall request server method path body)))
                       ((symbol-function 'scooter--title-of) (lambda (&rest _) "fix-login")))
               (save-window-excursion
                 (scooter-grants 'home "c1")
                 (with-current-buffer "*Scooter grants: fix-login@home*"
                   (unwind-protect (progn ,@body)
                     (kill-buffer)))))))
       (delete-process proc))))

(defun scooter-grants-test--goto (text)
  "Move to the line showing TEXT."
  (goto-char (point-min))
  (search-forward text)
  (beginning-of-line))

(ert-deftest scooter-grants-test-span ()
  (should (equal (scooter-grants-span 1000) "1m"))
  (should (equal (scooter-grants-span (* 45 60000)) "45m"))
  (should (equal (scooter-grants-span (* 185 60000)) "3h 5m"))
  (should (equal (scooter-grants-span (* 8 3600000)) "8h"))
  (should (equal (scooter-grants-span (* 52 3600000)) "2d 4h"))
  (should (equal (scooter-grants-span (* 48 3600000)) "2d")))

(ert-deftest scooter-grants-test-status-line ()
  (let ((now 10000000))
    (should (equal (scooter-grants-status-line '((status . "active")) now) "Indefinite"))
    (should (equal (scooter-grants-status-line `((status . "active") (expires_at . ,(+ now 1800000))) now)
                   "Expires in 30m"))
    ;; Past its end before the server noticed.
    (should (equal (scooter-grants-status-line `((status . "active") (expires_at . ,(- now 120000))) now)
                   "Expired 2m ago"))
    (should (equal (scooter-grants-status-line `((status . "revoked") (ended_by . "bob") (ended_at . ,(- now 3600000))) now)
                   "Revoked by bob 1h ago"))
    (should (equal (scooter-grants-status-line '((status . "revoked")) now) "Revoked"))
    (should (equal (scooter-grants-status-line '((status . "expired")) now) "Expired"))))

(ert-deftest scooter-grants-test-split ()
  ;; As the web tab: active soonest-ending first, indefinite last; the rest newest first.
  (let* ((now 1000)
         (grants '(((id . "pinned") (status . "active"))
                   ((id . "late") (status . "active") (expires_at . 3000))
                   ((id . "soon") (status . "active") (expires_at . 2000))
                   ((id . "lapsed") (status . "active") (expires_at . 500))
                   ((id . "old") (status . "expired") (expires_at . 100))
                   ((id . "revoked") (status . "revoked") (ended_at . 900))))
         (split (scooter-grants-split grants now)))
    (should (equal (mapcar (lambda (g) (alist-get 'id g)) (car split)) '("soon" "late" "pinned")))
    (should (equal (mapcar (lambda (g) (alist-get 'id g)) (cdr split)) '("revoked" "lapsed" "old")))))

(defun scooter-grants-test--card (id &optional contrib)
  "A RUN_FINISHED event raising card ID, from CONTRIB when non-nil."
  `((type . "RUN_FINISHED")
    (outcome . ((type . "interrupt")
                (interrupts . (((id . ,id)
                                (metadata . ,(and contrib `((contrib . ,contrib)))))))))))

(ert-deftest scooter-grants-test-pending ()
  (let ((events (list (scooter-grants-test--card "a" "aws")
                      (scooter-grants-test--card "b" "aws")
                      '((type . "PERMISSION_RESOLVED") (toolCallId . "a"))
                      ;; A tool permission, not a contrib's card.
                      (scooter-grants-test--card "t")
                      ;; Raised again after a revive: one card, not two.
                      (scooter-grants-test--card "b" "aws"))))
    (should (equal (mapcar (lambda (in) (alist-get 'id in)) (scooter-grants-pending events)) '("b")))))

(ert-deftest scooter-grants-test-blocked-reason ()
  (should-not (scooter-grants-blocked-reason '((canApprove . t) (pending . t))))
  (should-not (scooter-grants-blocked-reason nil))
  ;; Gone cards are dropped, not explained.
  (should-not (scooter-grants-blocked-reason '((canApprove . :false) (pending . :false))))
  (should (string-match-p "already approved"
                          (scooter-grants-blocked-reason '((canApprove . :false) (reason . "already_approved")))))
  (should (string-match-p "Couldn't check"
                          (scooter-grants-blocked-reason '((canApprove . :false) (reason . "error")))))
  (should (string-match-p "admin"
                          (scooter-grants-blocked-reason '((canApprove . :false) (reason . "not_eligible"))))))

(ert-deftest scooter-grants-test-buffer-shows-grants-and-cards ()
  (scooter-grants-test-with-buffer
    (let ((text (buffer-string)))
      ;; Every column the web tab shows.
      (should (string-match-p "k8s +Write to namespace web  Expires in 3h [45]m" text))
      (should (string-match-p "Scope: cluster home · namespace web" text))
      (should (string-match-p "Granted by alice@example.com, " text))
      (should (string-match-p "aws +Role ReadOnly in 1234  Indefinite" text))
      ;; A verb this user may not use says why.
      (should (string-match-p "You can't revoke this grant: only someone who could approve" text))
      (should (string-match-p "Inactive  1" text))
      ;; Waiting cards: r1 says why it is greyed; r2 was answered, r3 is gone, t1 isn't a card.
      (should (string-match-p "aws +aws wants access\n +You don't have permission to approve this" text))
      (should-not (string-match-p "k8s +k8s wants access" text))
      (should-not (string-match-p "Run rm" text))
      ;; Active grants come before inactive ones, soonest-ending first.
      (should (< (string-search "Write to namespace" text) (string-search "Role ReadOnly" text)
                 (string-search "Inactive" text))))))

(ert-deftest scooter-grants-test-revoke-confirms-then-shows-revoked ()
  (scooter-grants-test-with-buffer
    (scooter-grants-test--goto "Write to namespace web")
    ;; Declining sends nothing.
    (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
      (call-interactively #'scooter-grants-revoke))
    (should-not posts)
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (call-interactively #'scooter-grants-revoke))
    (should (equal posts '("/conversations/c1/grants/k8s/g1/revoke")))
    ;; The refresh shows what the web tab would: revoked, among the inactive.
    (should (string-match-p "Inactive  2" (buffer-string)))
    (should (string-match-p "Write to namespace web  Revoked by me" (buffer-string)))
    (should (string-match-p "No active grants\\|Role ReadOnly" (buffer-string)))))

(ert-deftest scooter-grants-test-disallowed-verb-is-not-sent ()
  (scooter-grants-test-with-buffer
    (scooter-grants-test--goto "Role ReadOnly in 1234")
    (let ((err (should-error (call-interactively #'scooter-grants-revoke) :type 'user-error)))
      (should (string-match-p "only someone who could approve" (cadr err))))
    ;; Not offered at all.
    (should-error (call-interactively #'scooter-grants-revive) :type 'user-error)
    (should-not posts)))

(ert-deftest scooter-grants-test-server-refusal-is-shown ()
  (scooter-grants-test-with-buffer
    (magit-section-show-level-3-all)
    (scooter-grants-test--goto "Read workspace dbc-1")
    (cl-letf (((symbol-function 'completing-read) (lambda (_p coll &rest _) (car coll))))
      (let ((err (should-error (call-interactively #'scooter-grants-revive) :type 'user-error)))
        (should (string-match-p "403" (cadr err)))))
    (should (equal posts '("/conversations/c1/grants/databricks/g3/revive")))))

(ert-deftest scooter-grants-test-extend-offers-presets-and-pin ()
  (scooter-grants-test-with-buffer
    (scooter-grants-test--goto "Write to namespace web")
    (let (offered)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p coll &rest _) (setq offered coll) "Indefinite")))
        ;; The fake answers 403 to pin; what matters is the request.
        (ignore-errors (call-interactively #'scooter-grants-extend)))
      (should (equal offered '("+30m" "+1h" "+1d" "Indefinite")))
      (should (equal posts '("/conversations/c1/grants/k8s/g1/pin"))))))

;;; scooter-grants-test.el ends here
