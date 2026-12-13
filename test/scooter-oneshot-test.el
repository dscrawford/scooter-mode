;;; scooter-oneshot-test.el --- Tests for one-shot conversations  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter)
(require 'scooter-oneshot)
(require 'scooter-kanban)

;; Uses the macros of scooter-test.el and scooter-kanban-test.el, loaded first.

(setq auth-sources nil)

(ert-deftest scooter-oneshot-test-prefix ()
  (should (scooter-oneshot-prefix-p '(16)))
  (should (scooter-oneshot-prefix-p '(64)))
  (should-not (scooter-oneshot-prefix-p '(4)))
  (should-not (scooter-oneshot-prefix-p nil)))

(ert-deftest scooter-oneshot-test-start-watch-and-clean-up ()
  ;; Started from Emacs, it is marked in the list; once its run ends the
  ;; server deletes it and the next refresh drops the row, quietly.
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url)))
          (scooter-oneshot--known (make-hash-table :test #'equal))
          (scooter-list-view 'table)
          (scooter-list--folds-loaded t)
          (scooter-list--saved-folds nil)
          opened)
      (cl-letf (((symbol-function 'scooter-open) (lambda (server id) (setq opened (list server id))))
                ((symbol-function 'scooter-list--start-streams) #'ignore)
                ((symbol-function 'scooter-request-orig) (symbol-function 'scooter-request)))
        ;; Hold the message back, so the list sees it before its run ends.
        (cl-letf (((symbol-function 'scooter-request)
                   (lambda (server method path &optional body)
                     (unless (string-suffix-p "/messages" path)
                       (scooter-request-orig server method path body)))))
          (scooter-new-oneshot 'home "summarize the logs"))
        (should (equal opened '(home "n1")))
        (should (scooter-oneshot-p 'home "n1"))
        (save-window-excursion
          (scooter-list 'home)
          (unwind-protect
              (progn
                (should (string-match-p "^↯ One-shot (1)\n. ↯ New conversation" (buffer-string)))
                (scooter-test--goto "↯ New conversation")
                (search-forward "↯")
                (should (equal (get-text-property (1- (point)) 'help-echo) scooter-oneshot-help))
                (scooter-request 'home "POST" "/conversations/n1/messages" '((text . "go")))
                (scooter-list-refresh)
                (should-not (string-match-p "New conversation\\|One-shot" (buffer-string))))
            (kill-buffer "*scooter: home*")))))))

(ert-deftest scooter-oneshot-test-prefix-variants ()
  (scooter-test-with-requests '(("POST /conversations" . ((id . "o1") (oneshot . t))))
    (let ((scooter-servers '((home :url "https://s.example")))
          (scooter-oneshot--known (make-hash-table :test #'equal)))
      (cl-letf (((symbol-function 'scooter-open) #'ignore)
                ((symbol-function 'scooter-read-server) (lambda (&rest _) 'home))
                ((symbol-function 'scooter-read-model) (lambda (_) "m1"))
                ((symbol-function 'read-string) (lambda (&rest _) "hi"))
                ((symbol-function 'scooter--region-quote) (lambda () "REGION")))
        (let ((current-prefix-arg '(16))) (call-interactively #'scooter-new))
        (let ((current-prefix-arg '(16))) (call-interactively #'scooter-new-from-region))
        (let ((current-prefix-arg '(4))) (call-interactively #'scooter-new-from-region))
        (call-interactively #'scooter-new-oneshot))
      (should (equal (seq-filter (lambda (c) (equal (cadr c) "/conversations")) calls)
                     '(("POST" "/conversations" ((oneshot . t) (model . "m1")))
                       ("POST" "/conversations" ((oneshot . t)))
                       ("POST" "/conversations" nil)
                       ("POST" "/conversations" ((oneshot . t)))))))))

(ert-deftest scooter-oneshot-test-refusals ()
  (let ((scooter-servers '((key :url "https://k.example" :auth api-key)
                           (sandbox :self t)
                           (old :url "https://o.example"))))
    (should-error (scooter-oneshot-create 'key) :type 'user-error)
    (should-error (scooter-oneshot-create 'sandbox) :type 'user-error)
    ;; A server from before one-shots answers with an ordinary conversation.
    (scooter-test-with-requests '(("POST /conversations" . ((id . "x"))))
      (should-error (scooter-oneshot-create 'old) :type 'user-error))))

(ert-deftest scooter-oneshot-test-list-group-mark-and-hide ()
  (let ((scooter-list-view 'table)
        (scooter-oneshot--known (make-hash-table :test #'equal)))
    ;; n2 lacks the flag, as on a server whose list leaves it out, but this
    ;; Emacs made it.
    (scooter-oneshot-note 'home '((id . "n2") (oneshot . t)))
    (scooter-test-with-list
        (list '((id . "a") (title . "Ordinary") (lastActivityAt . 3))
              '((id . "n1") (title . "Nightly digest") (oneshot . t) (lastActivityAt . 2))
              '((id . "n2") (title . "From Emacs") (lastActivityAt . 1))
              '((id . "n3") (title . "Kept") (oneshot . t) (starred . t) (lastActivityAt . 1)))
      (let ((text (buffer-string)))
        (should (string-match-p "^★ Starred (1)\n.*↯ Kept" text))
        (should (string-match-p "^Recent (1)\n.*Ordinary.*\n↯ One-shot (2)\n.*↯ Nightly digest.*\n.*↯ From Emacs" text)))
      (scooter-test--goto "Nightly digest")
      (magit-section-show (magit-current-section))
      (should (string-match-p "state .* · one-shot" (buffer-string)))
      (scooter-list-toggle-oneshots)
      (unwind-protect
          (let ((text (buffer-string)))
            (should (string-match-p "1 conversation, 3 one-shots hidden (O shows)" text))
            (should-not (string-match-p "↯" text)))
        (scooter-list-toggle-oneshots)))))

(defun scooter-oneshot-test--deleted-event (buf)
  "The bridge's deletion notice for the shell BUF, as agent-shell hands it over."
  `((:state . ((:buffer . ,buf)))
    (:acp-notification . ((method . "session/update")
                          (params . ((sessionId . "abc")
                                     (update . ((sessionUpdate . "scooter_conversation_deleted")))))))))

(ert-deftest scooter-oneshot-test-shell-goes-read-only ()
  (let ((scooter-oneshot--known (make-hash-table :test #'equal))
        (shutdown 0))
    (scooter-test--in-shell
      (cl-letf (((symbol-function 'agent-shell--shutdown) (lambda () (cl-incf shutdown)))
                ((symbol-function 'agent-shell--update-header-and-mode-line)
                 (lambda (&rest _) (setq header-line-format "agent header")
                   (scooter-agent-shell--mark-header))))
        (agent-shell--update-header-and-mode-line)
        (should (equal header-line-format "agent header"))
        (scooter-oneshot-note 'home '((id . "abc") (oneshot . t)))
        (agent-shell--update-header-and-mode-line)
        (should (equal (substring-no-properties (car header-line-format)) "↯ one-shot "))
        (insert "Scooter> done.\n")
        ;; Other updates are agent-shell's.
        (should-not (scooter-agent-shell--on-notification
                     `((:state . ((:buffer . ,(current-buffer))))
                       (:acp-notification . ((params . ((update . ((sessionUpdate . "agent_message_chunk"))))))))))
        (should (scooter-agent-shell--on-notification (scooter-oneshot-test--deleted-event (current-buffer))))
        (should buffer-read-only)
        (should (= shutdown 1))
        (should (string-match-p "done\\.\n\n↯ This conversation was cleaned up when its run ended\\. The shell is read-only\\.\n\\'"
                                (buffer-string)))
        (should (string-prefix-p "↯ one-shot, cleaned up" (car header-line-format)))
        (should-error (insert "more") :type 'buffer-read-only)
        ;; A repeat changes nothing.
        (scooter-agent-shell--on-notification (scooter-oneshot-test--deleted-event (current-buffer)))
        (should (= shutdown 1))))))

(ert-deftest scooter-oneshot-test-board-card ()
  (let ((scooter-oneshot--known (make-hash-table :test #'equal)))
    (scooter-kanban-test-with-board
      (scooter-kanban-test--goto "In progress (")
      (cl-letf* ((reply (symbol-function 'scooter-request))
                 ((symbol-function 'scooter-request)
                  (lambda (s method path &optional body)
                    (if (equal (list method path) '("POST" "/conversations"))
                        (progn (push (list method path body) scooter-kanban-test--calls)
                               '((id . "new1") (oneshot . t)))
                      (funcall reply s method path body))))
                 (asked nil)
                 (answer nil)
                 ((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) answer))
                 ((symbol-function 'scooter-kanban-show-conversation) #'ignore))
        ;; Declined: nothing is made.
        (should-error (scooter-kanban-new t) :type 'user-error)
        (should (string-match-p "leaves the board" asked))
        (should-not (scooter-kanban-test--writes))
        (setq answer t)
        (let ((current-prefix-arg '(4))) (call-interactively #'scooter-kanban-new)))
      (should (equal (car (scooter-kanban-test--writes)) '("POST" "/conversations" ((oneshot . t)))))
      (should (scooter-oneshot-p 'home "new1")))))

(provide 'scooter-oneshot-test)
;;; scooter-oneshot-test.el ends here
