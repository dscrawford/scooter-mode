;;; scooter-agent-shell-test.el --- Tests for answering requests in the shell  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter)
(require 'agent-shell)

(defconst scooter-agent-shell-test--ask-options
  '(((optionId . "approve-once") (name . "Allow once") (kind . "allow_once"))
    ((optionId . "approve") (name . "Allow for 1h") (kind . "allow_always"))
    ((optionId . "deny") (name . "Deny") (kind . "reject_once")))
  "The options the bridge passes on from a permissions.ask card.")

(defun scooter-agent-shell-test--request (id title options &optional answered)
  "A saved tool call ID with an open request TITLE offering OPTIONS.
ANSWERED non-nil means its request was already answered."
  (cons id `((:title . ,title)
             ,@(unless answered `((:permission-request-id . ,(concat "rpc-" id))))
             (:permission-actions . ,(agent-shell--make-permission-actions options)))))

(defmacro scooter-agent-shell-test--with-requests (calls &rest body)
  "Run BODY in a Scooter shell whose tool calls are CALLS, newest first.
`sent' collects each answer sent as (TOOL-CALL-ID REQUEST-ID OPTION-ID)."
  (declare (indent 1))
  `(let ((scooter-servers '((home :url "https://s.example")))
         (sent nil))
     (with-temp-buffer
       (setq-local agent-shell--state (list '(:agent-config (:identifier . scooter-home))
                                            '(:client . fake-client)
                                            (cons :tool-calls ,calls)))
       (cl-letf (((symbol-function 'agent-shell--send-permission-response)
                  (cl-function
                   (lambda (&key client request-id option-id state tool-call-id &allow-other-keys)
                     (should (eq client 'fake-client))
                     (should (eq state agent-shell--state))
                     (push (list tool-call-id request-id option-id) sent))))
                 ((symbol-function 'y-or-n-p) (lambda (_) t)))
         ,@body))))

(ert-deftest scooter-agent-shell-test-agent-shell-keeps-every-choice ()
  ;; agent-shell drops options of kinds it has no key for.
  (should (equal (mapcar (lambda (a) (map-elt a :option-id))
                         (agent-shell--make-permission-actions scooter-agent-shell-test--ask-options))
                 '("approve-once" "deny" "approve"))))

(ert-deftest scooter-agent-shell-test-answers-each-choice-together ()
  (dolist (case '(("allow_always" . "approve") ("allow_once" . "approve-once") ("reject_once" . "deny")))
    (scooter-agent-shell-test--with-requests
        (list (scooter-agent-shell-test--request "t3" "Ask ahead: k8s:write" scooter-agent-shell-test--ask-options)
              (scooter-agent-shell-test--request "t2" "Run rm?" scooter-agent-shell-test--ask-options t)
              (scooter-agent-shell-test--request "t1" "Ask ahead: github:pulls.write" scooter-agent-shell-test--ask-options))
      (scooter-agent-shell-answer-permissions (car case))
      ;; Oldest first, and never the one already answered.
      (should (equal (reverse sent) `(("t1" "rpc-t1" ,(cdr case)) ("t3" "rpc-t3" ,(cdr case))))))))

(ert-deftest scooter-agent-shell-test-leaves-requests-without-the-answer ()
  (scooter-agent-shell-test--with-requests
      (list (scooter-agent-shell-test--request
             "t2" "Ask ahead: k8s:write"
             (seq-remove (lambda (o) (equal (alist-get 'kind o) "allow_once")) scooter-agent-shell-test--ask-options))
            (scooter-agent-shell-test--request "t1" "github needs approval" scooter-agent-shell-test--ask-options))
    (let ((shown nil))
      (cl-letf (((symbol-function 'message) (lambda (fmt &rest args) (setq shown (apply #'format fmt args)))))
        (scooter-agent-shell-answer-permissions "allow_once"))
      (should (equal sent '(("t1" "rpc-t1" "approve-once"))))
      (should (equal shown "Scooter: Allow once for 1 request; 1 still open")))
    (setq sent nil)
    (should-error (scooter-agent-shell-answer-permissions "reject_always") :type 'user-error)))

(ert-deftest scooter-agent-shell-test-nothing-sent-when-declined ()
  (scooter-agent-shell-test--with-requests
      (list (scooter-agent-shell-test--request "t1" "Ask ahead: a" scooter-agent-shell-test--ask-options))
    (let ((asked nil))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) nil)))
        (scooter-agent-shell-answer-permissions "reject_once"))
      (should (string-match-p "\\`Deny for 1 request:\n  Ask ahead: a\n" asked))
      (should-not sent))))

(ert-deftest scooter-agent-shell-test-reads-only-the-offered-answers ()
  (scooter-agent-shell-test--with-requests
      (list (scooter-agent-shell-test--request
             "t1" "Ask ahead: a"
             (seq-remove (lambda (o) (equal (alist-get 'kind o) "allow_once")) scooter-agent-shell-test--ask-options)))
    (let ((offered nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt choices &rest _) (setq offered choices) "Allow for its time")))
        (call-interactively #'scooter-agent-shell-answer-permissions))
      (should (equal offered '("Allow for its time" "Deny")))
      (should (equal sent '(("t1" "rpc-t1" "approve")))))))

(ert-deftest scooter-agent-shell-test-finds-the-shell-with-requests ()
  (scooter-agent-shell-test--with-requests
      (list (scooter-agent-shell-test--request "t1" "Ask ahead: a" scooter-agent-shell-test--ask-options))
    (let ((shell (current-buffer)))
      (with-temp-buffer
        (should (eq (scooter-agent-shell--request-shell) shell))
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Deny")))
          (call-interactively #'scooter-agent-shell-answer-permissions))
        (should (equal sent '(("t1" "rpc-t1" "deny")))))))
  (with-temp-buffer
    (let ((scooter-servers '((home :url "https://s.example"))))
      (should-error (scooter-agent-shell--request-shell) :type 'user-error))))

(ert-deftest scooter-agent-shell-test-points-at-the-bulk-answer ()
  (scooter-agent-shell-test--with-requests
      (list (scooter-agent-shell-test--request "t2" "Ask ahead: b" scooter-agent-shell-test--ask-options)
            (scooter-agent-shell-test--request "t1" "Ask ahead: a" scooter-agent-shell-test--ask-options))
    (scooter-agent-shell-files-mode 1)
    (let ((shown nil))
      (cl-letf (((symbol-function 'message) (lambda (fmt &rest args) (setq shown (apply #'format fmt args)))))
        (scooter-agent-shell--note-requests))
      (should (equal shown "Scooter: 2 requests open; C-c C-y answers them all")))))

(provide 'scooter-agent-shell-test)
;;; scooter-agent-shell-test.el ends here
