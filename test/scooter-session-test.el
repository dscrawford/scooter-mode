;;; scooter-session-test.el --- Tests for the Session and Approvals buffer  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter-test)
(require 'scooter-session)

(setq auth-sources nil)

(defconst scooter-session-test--allow-deny
  '(((optionId . "allow") (name . "Allow") (kind . "allow_once"))
    ((optionId . "deny") (name . "Deny") (kind . "reject_once"))))

(defconst scooter-session-test--events
  `(((type . "RUN_FINISHED")
     (outcome (type . "interrupt")
              (interrupts ((id . "i1") (message . "Run kubectl?") (metadata (options . ,scooter-session-test--allow-deny)))
                          ((id . "i2") (message . "Pick a colour")
                           (metadata (options ((optionId . "red") (name . "Red") (kind . "allow_once"))
                                              ((optionId . "blue") (name . "Blue") (kind . "allow_once"))))))))
    ((type . "CONTEXT_USAGE") (usedTokens . 1000) (contextWindow . 4000))
    ((type . "PERMISSION_RESOLVED") (toolCallId . "i2") (optionId . "blue"))
    ((type . "RUN_FINISHED") (outcome (type . "success")))
    ;; An approval stays open across later runs until it's resolved.
    ((type . "RUN_FINISHED")
     (outcome (type . "interrupt")
              (interrupts ((id . "i3") (message . "Grant AWS read?\nAccount 1234")
                           (metadata (contrib . "aws") (requestId . "r3")
                                     (options . ,scooter-session-test--allow-deny))))))
    ((type . "RUN_FINISHED") (outcome (type . "interrupt")
                                      (interrupts ((id . "i4") (message . "Questions")
                                                   (metadata (kind . "ask-user.questions")
                                                             (options ((optionId . "answer") (name . "Answer"))))))))
    ((type . "CONTEXT_USAGE") (usedTokens . 3000) (contextWindow . 4000)))
  "A log with two requests open, one answered and one a question.")

(ert-deftest scooter-session-test-fold ()
  (let ((fold (scooter-session-fold scooter-session-test--events)))
    (should (equal (mapcar (lambda (i) (alist-get 'id i)) (plist-get fold :pending)) '("i1" "i3" "i4")))
    (should (equal (mapcar (lambda (d) (cons (alist-get 'id (car d)) (cdr d))) (plist-get fold :decided))
                   '(("i2" . "blue"))))
    (should (equal (plist-get fold :usage) '(3000 . 4000))))
  ;; A stray resolution changes nothing; nothing pending is empty.
  (should-not (plist-get (scooter-session-fold '(((type . "PERMISSION_RESOLVED") (toolCallId . "x")))) :decided))
  (should-not (plist-get (scooter-session-fold nil) :pending)))

(ert-deftest scooter-session-test-approve-and-deny-options ()
  (pcase-let ((`(,i1 ,i2) (plist-get (scooter-session-fold scooter-session-test--events) :pending)))
    (should (equal (alist-get 'optionId (scooter-session-approve-option i1)) "allow"))
    (should (equal (alist-get 'optionId (scooter-session-deny-option i1)) "deny"))
    (should (equal (scooter-session--approval i2) '("aws" . "r3"))))
  ;; A choice of colours is neither: RET picks.
  (let ((choice '((id . "c") (metadata (options ((optionId . "red") (kind . "allow_once"))
                                                ((optionId . "blue") (kind . "allow_once")))))))
    (should-not (scooter-session-approve-option choice))
    (should-not (scooter-session-deny-option choice))))

(ert-deftest scooter-session-test-grant-status ()
  (let ((now 1000000000))
    (should (equal (scooter-session-grant-status '((status . "active")) now) "Indefinite"))
    (should (equal (scooter-session-grant-status `((status . "active") (expires_at . ,(+ now (* 185 60000)))) now)
                   "Expires in 3h 5m"))
    (should (equal (scooter-session-grant-status `((status . "revoked") (ended_by . "dan") (ended_at . ,(- now 60000))) now)
                   "Revoked by dan 1m ago"))
    (should (equal (scooter-session-grant-status `((status . "expired") (expires_at . ,(- now (* 50 3600000)))) now)
                   "Expired 2d 2h ago"))))

(defun scooter-session-test--replies ()
  "Replies for conversation c1, its history `scooter-session-test--events'."
  `(("GET /conversations/c1" (id . "c1") (title . "Fix login") (status . "running") (owner . "dan@example.com")
     (model . "opus") (visibility . "private") (awaitingInputAt . 5))
    ("GET /conversations/c1/history" (events . ,scooter-session-test--events))
    ("GET /conversations/c1/resources" (resources (limits (cpu . "2") (memory . "4Gi")))
     (workspace (requested . "20Gi")) (pendingRestart (size . t)))
    ("GET /sandbox-sizes" (sizes (small (cpu . "2") (memory . "4Gi")) (large (cpu . "8") (memory . "32Gi")))
     (default . "small"))
    ("GET /conversations/c1/web-services?refresh=1"
     (services ((name . "app") (displayName . "Marimo") (running . t) (url . "/s/c1/app/"))))
    ("GET /conversations/c1/links" (links ((source . "github") (resourceType . "pull_request")
                                           (title . "#12 Fix") (url . "https://gh/pr/12"))))
    ("GET /conversations/c1/sessions" (sessions ((id . "c9") (title . "Side chat") (status . "running"))))
    ("GET /conversations/c1/approvals/aws/r3/can-approve" (canApprove . :false) (reason . "not_eligible"))
    ("GET /conversations/c1/grants" (grants ((contrib . "k8s") (id . "g1") (title . "Read pods") (status . "active"))))))

(defmacro scooter-session-test-with-buffer (&rest body)
  "Run BODY in c1's session buffer, requests in `calls'."
  (declare (indent 0))
  `(let ((scooter-servers '((home :url "https://s.example"))))
     (scooter-test-with-requests (scooter-session-test--replies)
       (cl-letf (((symbol-function 'scooter-session--follow) #'ignore))
         (save-window-excursion
           (scooter-session 'home "c1")
           (with-current-buffer "*scooter-session: fix-login*"
             (unwind-protect (progn ,@body)
               (kill-buffer))))))))

(defun scooter-session-test--goto (text)
  "Put point on the line holding TEXT."
  (goto-char (point-min))
  (search-forward text)
  (beginning-of-line))

(ert-deftest scooter-session-test-renders-session-and-approvals ()
  (scooter-session-test-with-buffer
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (dolist (re '("^Fix login  home$"
                    "owner +dan@example.com" "model +opus" "visibility +private"
                    "size +small: 2 CPU, 4Gi" "workspace +20Gi"
                    "restart +new size on restart" "usage +75% of context"
                    "Services (1)\n +Marimo +running +https://s.example/s/c1/app/"
                    "Links (1)\n +github +.*GitHub (gh) PR: #12 Fix"
                    "Chats (1)\n +running +Side chat"
                    "^Approvals (3)$"
                    "! Run kubectl\\?\n +\\[a\\] Approve  \\[d\\] Deny  \\[RET\\] Allow / Deny"
                    "! Grant AWS read\\?  aws\n +You can't approve this (not_eligible)\n +Account 1234"
                    "! Questions\n +Questions: answer them in the shell"
                    "Recent decisions\n +Blue +Pick a colour"
                    "Grants (1)\n +k8s +Read pods  Indefinite$"))
        (should (string-match-p re text))))))

(ert-deftest scooter-session-test-approve-posts-the-answer ()
  (scooter-session-test-with-buffer
    (scooter-session-test--goto "Run kubectl?")
    (scooter-session-approve)
    (scooter-session-test--goto "Run kubectl?")
    (scooter-session-deny)
    (should (equal (seq-filter (lambda (c) (equal (car c) "POST")) calls)
                   '(("POST" "/conversations/c1/permission/i1" ((optionId . "allow")))
                     ("POST" "/conversations/c1/permission/i1" ((optionId . "deny"))))))))

(ert-deftest scooter-session-test-refuses-what-it-cant-answer ()
  (scooter-session-test-with-buffer
    (scooter-session-test--goto "Grant AWS read?")
    (should-error (scooter-session-approve) :type 'user-error)
    (scooter-session-test--goto "Questions")
    (should-error (scooter-session-approve) :type 'user-error)
    (should-error (scooter-session-answer) :type 'user-error)
    (scooter-session-test--goto "owner")
    (should-error (scooter-session-deny) :type 'user-error)
    (should-not (seq-filter (lambda (c) (equal (car c) "POST")) calls))))

(ert-deftest scooter-session-test-ret-picks-an-answer ()
  (scooter-session-test-with-buffer
    (scooter-session-test--goto "Run kubectl?")
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Deny")))
      (scooter-session-visit))
    (should (member '("POST" "/conversations/c1/permission/i1" ((optionId . "deny"))) calls))))

(ert-deftest scooter-session-test-sandbox-commands-act-on-this-conversation ()
  (scooter-session-test-with-buffer
    (should (equal (scooter-conversation-target) '(home "c1")))))

(ert-deftest scooter-session-test-follows-only-its-conversation ()
  (should (scooter-session-frame-p '((kind . "upsert") (conversation (id . "c1"))) "c1"))
  (should (scooter-session-frame-p '((kind . "remove") (id . "c1")) "c1"))
  (should-not (scooter-session-frame-p '((kind . "upsert") (conversation (id . "c2"))) "c1")))

(ert-deftest scooter-session-test-approval-count-reads-once ()
  (clrhash scooter-session--counts)
  (scooter-test-with-requests (scooter-session-test--replies)
    (let ((conv '((id . "c1") (awaitingInputAt . 5) (lastActivityAt . 7))))
      (should (= (scooter-session-approval-count 'home conv) 3))
      (should (= (scooter-session-approval-count 'home conv) 3))
      (should (= (length calls) 1))
      ;; Not waiting: nothing read.
      (should (= (scooter-session-approval-count 'home '((id . "c2"))) 0))
      (should (= (length calls) 1))
      (should (equal (scooter-session-approvals-summary 1) "1 approval waiting"))
      (should-not (scooter-session-approvals-summary 0)))))

(ert-deftest scooter-session-test-against-the-fake-server ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((dev :url ,url))))
      (let* ((fold (scooter-session-fold (scooter-session--history 'dev "c1")))
             (intr (car (plist-get fold :pending))))
        (should (equal (mapcar (lambda (i) (alist-get 'id i)) (plist-get fold :pending)) '("i1")))
        (should (equal (plist-get fold :usage) '(50000 . 200000)))
        (should-not (scooter-session-answer-request 'dev "c1" intr "allow"))
        ;; Answered elsewhere first: the server says so.
        (should-error (scooter-session-answer-request 'dev "c1" '((id . "i2")) "allow")
                      :type 'scooter-http-error)))))

(provide 'scooter-session-test)
;;; scooter-session-test.el ends here
