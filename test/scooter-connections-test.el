;;; scooter-connections-test.el --- Linked accounts  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter)
(require 'scooter-test)
(require 'scooter-connections)

(setq auth-sources nil)

(defmacro scooter-connections-test-with-buffer (&rest body)
  "Run BODY in server home's accounts buffer on a fresh fake server."
  (declare (indent 0))
  `(scooter-test-with-fake-server url
     (let ((scooter-servers `((home :url ,url :auth cookie)))
           (scooter-auth--cache (make-hash-table :test #'eq))
           (scooter-connections--cache (make-hash-table :test #'eq)))
       (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore))
         (scooter-auth-set-cookie 'home "good")
         (save-window-excursion
           (scooter-connections 'home)
           (with-current-buffer "*scooter-connections: home*"
             (unwind-protect (progn ,@body)
               (kill-buffer))))))))

(defun scooter-connections-test--rows ()
  "Return the buffer's rows as (ACCOUNT STATUS LINKED-AS VIA)."
  (mapcar (lambda (e) (mapcar #'substring-no-properties (append (cadr e) nil)))
          tabulated-list-entries))

(defun scooter-connections-test--goto (id)
  "Move to the row ID."
  (goto-char (point-min))
  (while (not (equal (tabulated-list-get-id) id)) (forward-line 1)))

(ert-deftest scooter-connections-test-status ()
  (should (eq (scooter-connections-status '((connected . :false) (oauth . t))) 'unlinked))
  (should (eq (scooter-connections-status '((connected . t) (broken . :false))) 'linked))
  (should (eq (scooter-connections-status '((connected . t) (broken . t))) 'expired))
  (should (eq (scooter-connections-status nil) 'unlinked)))

(ert-deftest scooter-connections-test-lists-every-profile ()
  (scooter-connections-test-with-buffer
    (should (equal (scooter-connections-test--rows)
                   '(("GitHub" "linked" "octo (Octo Cat)" "sign-in")
                     ("GitHub (ghe.x.com)" "not linked" "" "")
                     ("GitLab" "expired" "gl" "sign-in"))))
    (should (equal (mapcar #'car tabulated-list-entries)
                   '(("github" . "") ("github" . "work") ("gitlab" . ""))))
    (should (string-match-p "3 linkable accounts" header-line-format))))

(ert-deftest scooter-connections-test-none-offered ()
  (cl-letf (((symbol-function 'scooter-request)
             (lambda (_s _m path &optional _b)
               (signal 'scooter-http-error (list (format "GET %s: 404 {\"detail\":\"Not Found\"}" path))))))
    (should-not (scooter-connections-fetch 'home))
    (should (string-match-p "home offers no accounts to link" (scooter-connections--header 'home nil)))))

(ert-deftest scooter-connections-test-api-key-server-says-why ()
  (let ((scooter-servers '((home :url "http://127.0.0.1:1" :auth api-key))))
    (cl-letf (((symbol-function 'scooter-http-curl)
               (lambda (method url &rest _) (error "Sent %s %s" method url))))
      (should (equal (cadr (should-error (scooter-connections-fetch 'home) :type 'user-error))
                     "Scooter[home]: Linked accounts: needs cookie or OIDC sign-in, not an API key"))
      ;; The shell's check stays quiet.
      (let ((scooter-connections--cache (make-hash-table :test #'eq)))
        (should-not (scooter-connections-expired 'home))))))

(ert-deftest scooter-connections-test-missing-names-the-contrib ()
  (should (equal (scooter-version-missing 'home "/contrib-api/gitlab/account")
                 "Linking GitLab accounts needs the `gitlab' contrib, which home doesn't enable")))

(ert-deftest scooter-connections-test-relink-in-browser ()
  (scooter-connections-test-with-buffer
    (let ((scooter-connections-poll-interval 0.1)
          (opened nil))
      (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url))))
        (scooter-connections-test--goto '("gitlab" . ""))
        (scooter-connections-link)
        (should (equal opened "https://forge.example/authorize?for=gitlab/"))
        (with-timeout (10 (error "The sign-in was never noticed"))
          (while scooter-connections--polls (accept-process-output nil 0.05)))
        (should (equal (car (last (scooter-connections-test--rows)))
                       '("GitLab" "linked" "gl2 (GL Two)" "sign-in")))))))

(ert-deftest scooter-connections-test-healthy-link-is-not-redone ()
  (scooter-connections-test-with-buffer
    (cl-letf (((symbol-function 'browse-url) (lambda (&rest _) (error "Opened a browser"))))
      (scooter-connections-test--goto '("github" . ""))
      (should (equal (cadr (should-error (scooter-connections-link) :type 'user-error))
                     "GitHub is linked as octo; D unlinks it")))))

(ert-deftest scooter-connections-test-token-only-profile-reads-a-password ()
  (scooter-connections-test-with-buffer
    (let ((prompts nil))
      (cl-letf (((symbol-function 'read-passwd)
                 (lambda (prompt &rest _) (push prompt prompts) (if (cdr prompts) "ghp_good" "nope"))))
        (scooter-connections-test--goto '("github" . "work"))
        ;; RET on a profile without a browser sign-in asks for a token.
        (should (equal (cadr (should-error (scooter-connections-link) :type 'user-error))
                       "Scooter[home]: GitHub (ghe.x.com) refused the token: Bad credentials"))
        (scooter-connections-link-token)
        (should (equal prompts '("GitHub (ghe.x.com) personal access token: "
                                 "GitHub (ghe.x.com) personal access token: ")))
        (should (equal (nth 1 (scooter-connections-test--rows))
                       '("GitHub (ghe.x.com)" "linked" "octo-work" "token")))))))

(ert-deftest scooter-connections-test-unlink ()
  (scooter-connections-test-with-buffer
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (scooter-connections-test--goto '("github" . ""))
      (scooter-connections-unlink)
      (should (equal (car (scooter-connections-test--rows)) '("GitHub" "not linked" "" "")))
      (scooter-connections-test--goto '("github" . ""))
      (should-error (scooter-connections-unlink) :type 'user-error))))

(ert-deftest scooter-connections-test-expired-note ()
  (scooter-connections-test-with-buffer
    (let ((expired (scooter-connections-expired 'home)))
      (should (equal (mapcar #'scooter-connections--id expired) '(("gitlab" . ""))))
      (with-temp-buffer
        (insert (scooter-connections-note expired))
        (should (equal (buffer-string)
                       "GitLab no longer accepts your linked account, so Scooter acts as itself there. [Re-link GitLab]"))
        (scooter-connections-buttonize 'home expired (point-min) (point-max))
        (goto-char (point-min))
        (search-forward "[Re")
        (let ((shown nil))
          (cl-letf (((symbol-function 'scooter-connections)
                     (lambda (server &optional focus) (setq shown (list server focus)))))
            (push-button))
          (should (equal shown '(home ("gitlab" . "")))))))))

(ert-deftest scooter-connections-test-shell-notes-expired-once ()
  (scooter-test--in-shell
    (let ((checks 0) (idle nil) (scooter-agent-shell-note-expired-accounts t))
      (cl-letf (((symbol-function 'scooter-connections-expired)
                 (lambda (server)
                   (cl-incf checks)
                   (should (eq server 'home))
                   (list '((contrib . "github") (connection . "work") (label . "GitHub (ghe.x.com)")
                           (account (connected . t) (broken . t))))))
                ((symbol-function 'run-with-idle-timer)
                 (lambda (_secs _repeat fn) (push fn idle)))
                ((symbol-function 'agent-shell--update-fragment)
                 (cl-function (lambda (&key body label-left &allow-other-keys)
                                (goto-char (point-max))
                                (insert label-left "\n" body "\n")))))
        (scooter-agent-shell--check-accounts)
        (scooter-agent-shell--check-accounts)
        (should (= (length idle) 1))
        (funcall (car idle))
        (should (= checks 1))
        (goto-char (point-min))
        (search-forward "[Re-link GitHub (ghe.x.com)]")
        (should (button-at (1- (point))))))))


(ert-deftest scooter-connections-test-expired-is-cached ()
  (let ((scooter-connections--cache (make-hash-table :test #'eq))
        (scooter-servers '((home :url "https://s.example")))
        (calls 0))
    (cl-letf (((symbol-function 'scooter-connections-fetch)
               (lambda (_) (cl-incf calls)
                 (list '((contrib . "gitlab") (connection . "") (label . "GitLab")
                         (account (connected . t) (broken . t)))))))
      (should (scooter-connections-expired 'home))
      (should (scooter-connections-expired 'home))
      (should (= calls 1))
      (scooter-connections--forget 'home)
      (scooter-connections-expired 'home)
      (should (= calls 2)))))

(provide 'scooter-connections-test)
;;; scooter-connections-test.el ends here
