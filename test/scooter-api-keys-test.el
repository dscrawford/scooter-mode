;;; scooter-api-keys-test.el --- API-key servers and the keys buffer  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter)
(require 'scooter-test)
(require 'scooter-api-keys)
(require 'scooter-conversation)
(require 'scooter-kanban)
(require 'scooter-tramp)
(require 'scooter-admin)

(setq auth-sources nil)

(defmacro scooter-api-keys-test-on-key-server (&rest body)
  "Run BODY with `home' an API-key server whose requests must not be sent."
  (declare (indent 0))
  `(let ((scooter-servers '((home :url "http://127.0.0.1:1" :auth api-key)))
         (scooter-auth--cache (make-hash-table :test #'eq)))
     (scooter-auth--put 'home :api-key "sct_good")
     (cl-letf (((symbol-function 'scooter-http-curl)
                (lambda (method url &rest _) (error "Sent %s %s" method url))))
       ,@body)))

(defun scooter-api-keys-test--refusal (form-fn)
  "Return the text of the `user-error' FORM-FN signals, as Emacs shows it."
  (error-message-string (should-error (funcall form-fn) :type 'user-error)))

(ert-deftest scooter-api-keys-test-admin-says-why ()
  (scooter-api-keys-test-on-key-server
    (should (equal (scooter-admin--fetch 'home)
                   "Scooter[home]: The Admin Area: needs cookie or OIDC sign-in, not an API key"))))

;;;; Which server, which URL

(ert-deftest scooter-api-keys-test-list-form-and-webhooks-url ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url "http://127.0.0.1:1" :webhooks-url ,url
                                   :auth (api-key :browser firefox))))
          (scooter-auth--cache (make-hash-table :test #'eq)))
      (should (scooter-server-api-key-p 'home))
      (should (equal (scooter-server-api-url 'home "/whoami")
                     (concat url "/webhooks/agent-api/v1/whoami")))
      ;; The web UI stays at :url, for links and keys.
      (should (equal (scooter-server-url 'home "/chat/c1") "http://127.0.0.1:1/chat/c1"))
      (scooter-auth--put 'home :api-key "sct_good")
      (should (equal (scooter-request 'home "GET" "/whoami") '((id . "me"))))
      (should (equal (alist-get 'title (car (scooter-request 'home "GET" "/conversations")))
                     "Fix login")))))

(ert-deftest scooter-api-keys-test-routes-a-key-may-call ()
  (dolist (ok '(("GET" "/whoami") ("GET" "/models") ("GET" "/models?conversation=c1")
                ("GET" "/folders") ("GET" "/conversations") ("GET" "/conversations/c1")
                ("GET" "/conversations/c1/history") ("GET" "/conversations/c1/events.integrity")
                ("POST" "/conversations") ("POST" "/conversations/c1/messages")
                ("POST" "/conversations/c1/cancel") ("POST" "/conversations/c1/suspend")
                ("POST" "/agui") ("PATCH" "/conversations/c1/title")
                ("PATCH" "/conversations/c1/starred") ("PUT" "/conversations/c1/folder")))
    (should (apply #'scooter-server-api-key-allows-p ok)))
  (dolist (no '(("GET" "/conversations/events") ("GET" "/contrib-api/kanban/boards")
                ("GET" "/conversations/c1/links") ("GET" "/conversations/c1/web-services?refresh=1")
                ("POST" "/conversations/c1/resume") ("PATCH" "/conversations/c1/visibility")
                ("GET" "/user-skills") ("DELETE" "/conversations/c1")
                ("GET" "/contrib-api/apikeys/keys") ("GET" "/contrib-api/mcpservers/servers")))
    (should-not (apply #'scooter-server-api-key-allows-p no))))

;;;; Failing fast, naming the feature

(ert-deftest scooter-api-keys-test-refused-routes-name-the-feature ()
  (scooter-api-keys-test-on-key-server
    (pcase-dolist (`(,method ,path ,feature)
                   '(("GET" "/contrib-api/kanban/boards" "The kanban board")
                     ("GET" "/conversations/c1/contrib-api/kanban/card" "The kanban board")
                     ("GET" "/contrib-api/mcpservers/catalog" "Managing MCP servers")
                     ("GET" "/user-skills" "Personal skills")
                     ("GET" "/conversations/c1/links" "Links")
                     ("POST" "/conversations/c1/web-services/app/start" "Web services")
                     ("POST" "/conversations/c1/restart" "Sandbox controls")
                     ("DELETE" "/conversations/c1" "DELETE /conversations/c1")))
      (let ((msg (scooter-api-keys-test--refusal
                  (lambda () (scooter-request 'home method path)))))
        (should (string-match-p (concat "\\`Scooter\\[home\\]: " (regexp-quote feature)
                                        ": needs cookie or OIDC sign-in")
                                msg))))
    (should (string-match-p "Live updates"
                            (scooter-api-keys-test--refusal
                             (lambda () (scooter-http-stream 'home "/conversations/events" #'ignore)))))))

(ert-deftest scooter-api-keys-test-commands-refuse-on-a-key-server ()
  (scooter-api-keys-test-on-key-server
    (cl-letf (((symbol-function 'scooter-agent-shell-conversation) #'ignore))
      (should (string-match-p "The kanban board"
                              (scooter-api-keys-test--refusal (lambda () (scooter-kanban-file 'home "c1")))))
      (should (string-match-p "MCP servers"
                              (scooter-api-keys-test--refusal (lambda () (scooter-mcp-servers 'home)))))
      (should (string-match-p "Web services"
                              (scooter-api-keys-test--refusal (lambda () (scooter-web-services 'home "c1")))))
      (should (string-match-p "Links"
                              (scooter-api-keys-test--refusal (lambda () (scooter-links 'home "c1")))))
      (should (string-match-p "Tramp"
                              (scooter-api-keys-test--refusal (lambda () (scooter-find-file 'home "c1")))))
      (should (string-match-p "Tramp"
                              (scooter-api-keys-test--refusal (lambda () (scooter-tramp-spec-json 'home "c1"))))))
    (should-error (scooter-auth-set-cookie 'home "abc") :type 'user-error)
    (should-error (scooter-auth-browser-login 'home) :type 'user-error)
    (let ((err (should-error (scooter-api-keys 'home) :type 'user-error)))
      (should (string-match-p "scooter-auth-login" (cadr err))))))

(ert-deftest scooter-api-keys-test-kanban-shows-why-and-follows-nothing ()
  (scooter-api-keys-test-on-key-server
    (should (string-match-p "\\`Scooter\\[home\\]: The kanban board: needs cookie or OIDC sign-in"
                            (scooter-kanban--fetch 'home)))
    (should-not (scooter-kanban--fetch-user 'home))
    (with-temp-buffer
      (cl-letf (((symbol-function 'scooter-http-stream) (lambda (&rest _) (error "Followed"))))
        (scooter-kanban--follow (current-buffer) 'home)))))

(ert-deftest scooter-api-keys-test-sandbox-offers-what-a-key-may-do ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url :auth api-key)))
          (scooter-auth--cache (make-hash-table :test #'eq))
          offered)
      (scooter-auth--put 'home :api-key "sct_good")
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt actions &rest _) (setq offered actions) "browse"))
                ((symbol-function 'browse-url) #'ignore))
        (scooter-sandbox 'home "c1"))
      (should (equal offered '("suspend" "rename" "unstar" "browse" "files"))))))

(ert-deftest scooter-api-keys-test-403-says-why ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url :auth api-key)))
          (scooter-auth--cache (make-hash-table :test #'eq)))
      (scooter-auth--put 'home :api-key "sct_good")
      (let ((err (should-error (scooter-request 'home "PATCH" "/conversations/c1/title" '((title . "x")))
                               :type 'user-error)))
        (should (equal (cadr err) "Scooter[home]: this key lacks the write scope"))))))

(ert-deftest scooter-api-keys-test-proxied-webhooks-asks-for-webhooks-url ()
  (scooter-test-with-fake-server url
    ;; /proxied/... falls through to the fake's sign-in redirect.
    (let ((scooter-servers `((home :url ,url :webhooks-url ,(concat url "/proxied") :auth api-key)))
          (scooter-auth--cache (make-hash-table :test #'eq))
          (asked 0))
      (scooter-auth--put 'home :api-key "sct_good")
      (cl-letf (((symbol-function 'read-passwd) (lambda (&rest _) (cl-incf asked) "sct_good")))
        (let ((err (should-error (scooter-request 'home "GET" "/whoami") :type 'user-error)))
          (should (string-match-p ":webhooks-url" (cadr err)))))
      (should (= asked 0)))))

;;;; The keys buffer

(ert-deftest scooter-api-keys-test-list-create-revoke ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url :auth cookie)
                             (home-key :url ,url :auth api-key)
                             (elsewhere :url "http://other.example" :auth api-key)))
          (scooter-auth--cache (make-hash-table :test #'eq))
          saved)
      (scooter-auth--put 'home :cookie "good")
      (cl-letf (((symbol-function 'scooter-auth--save-secret)
                 (lambda (host user secret) (push (list host user secret) saved)))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
        (scooter-api-keys 'home)
        (with-current-buffer "*scooter-api-keys: home*"
          (goto-char (point-min))
          (should (equal (tabulated-list-get-id) "k1"))
          (should (equal (tabulated-list-get-entry)
                         ["laptop" "read-only" "2026-12-01" "2027-03-01" "2026-12-10 08:30 from 10.0.0.2"]))
          (should (string-match-p "1 of 10 keys" header-line-format))
          (scooter-api-keys-new "ci" nil 30)
          (with-current-buffer "*scooter-api-key*"
            (should (string-match-p "sct_good" (buffer-string)))
            (should (string-match-p "read and write" (buffer-string)))
            (kill-buffer))
          ;; Saved where `api-key' servers on that host read it, and in use there.
          (should (equal saved '(("127.0.0.1" "scooter-api-key" "sct_good"))))
          (should (equal (scooter-auth--get 'home-key :api-key) "sct_good"))
          (should-not (scooter-auth--get 'elsewhere :api-key))
          (goto-char (point-min))
          (scooter-api-keys-delete)
          (kill-buffer))))))

(ert-deftest scooter-api-keys-test-login-mints-a-key-with-a-borrowed-session ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url :auth api-key)))
          (scooter-auth--cache (make-hash-table :test #'eq))
          saved)
      (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?m "mint")))
                ((symbol-function 'read-passwd) (lambda (&rest _) "_oauth2_proxy=good"))
                ((symbol-function 'read-string) (lambda (&rest _) "ci"))
                ((symbol-function 'read-number) (lambda (&rest _) 30))
                ((symbol-function 'y-or-n-p) (lambda (prompt) (string-match-p "write" prompt)))
                ((symbol-function 'scooter-auth--save-secret)
                 (lambda (host user secret) (push (list host user secret) saved))))
        (should (equal (scooter-auth-login 'home) "sct_good")))
      (should (equal saved '(("127.0.0.1" "scooter-api-key" "sct_good"))))
      ;; The cookie was used once and not kept.
      (should-not (scooter-auth--get 'home :cookie))
      (should (equal (scooter-request 'home "GET" "/whoami") '((id . "me")))))))

(ert-deftest scooter-api-keys-test-login-refuses-a-signed-out-session ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url :auth api-key)))
          (scooter-auth--cache (make-hash-table :test #'eq)))
      (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?m "mint")))
                ((symbol-function 'read-passwd) (lambda (&rest _) "stale"))
                ((symbol-function 'y-or-n-p) #'ignore))
        (should-error (scooter-auth-login 'home) :type 'user-error)))))

;;; scooter-api-keys-test.el ends here
