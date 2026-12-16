;;; scooter-version-test.el --- Server, bridge and package versions  -*- lexical-binding: t; -*-

(require 'ert)
(require 'lisp-mnt)
(require 'scooter)
(require 'scooter-test)
(require 'scooter-version)
(require 'scooter-api-keys)
(require 'scooter-admin)

(setq auth-sources nil)

(defmacro scooter-version-test-on-fake (version &rest body)
  "Run BODY with `home' a signed-in cookie server serving VERSION.
VERSION \"\" serves a /version.json without one.  Binds `warnings' to
the warnings shown, oldest first."
  (declare (indent 1))
  `(let ((process-environment (cons (concat "FAKE_SCOOTER_VERSION=" ,version) process-environment)))
     (scooter-test-with-fake-server url
       (let ((scooter-servers `((home :url ,url :auth cookie)))
             (scooter-auth--cache (make-hash-table :test #'eq))
             (scooter-version--cache (make-hash-table :test #'eq))
             (scooter-version--warned nil)
             (warnings nil))
         (scooter-auth-set-cookie 'home "good")
         (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                   ((symbol-function 'display-warning)
                    (lambda (_type message &rest _) (setq warnings (append warnings (list message))))))
           ,@body)))))

(ert-deftest scooter-version-test-package-matches-header ()
  (should (equal scooter-version-package
                 (lm-version (expand-file-name "../lisp/scooter.el" scooter-test--dir)))))

(ert-deftest scooter-version-test-ahead ()
  (let ((scooter-version-synced "1.6.0"))
    (should-not (scooter-version-ahead-p "1.6.0"))
    (should-not (scooter-version-ahead-p "1.6.9"))
    (should-not (scooter-version-ahead-p "1.7.0"))
    (should-not (scooter-version-ahead-p "1.7.4"))
    (should-not (scooter-version-ahead-p "1.5.0"))
    (should-not (scooter-version-ahead-p "0.9.0"))
    (should (scooter-version-ahead-p "1.8.0"))
    (should (scooter-version-ahead-p "1.10.0"))
    (should (scooter-version-ahead-p "2.0.0"))
    (should-not (scooter-version-ahead-p "garbage"))))

(ert-deftest scooter-version-test-reads-and-caches ()
  (scooter-version-test-on-fake "1.6.0"
    (should (equal (scooter-server-version 'home) "1.6.0"))
    (should (equal (scooter-version-label 'home) "  v1.6.0"))
    ;; Cached: no second request.
    (cl-letf (((symbol-function 'scooter-http-curl) (lambda (&rest _) (error "Sent a request"))))
      (should (equal (scooter-server-version 'home) "1.6.0")))
    (should-not warnings)))

(ert-deftest scooter-version-test-warns-once-a-session ()
  (scooter-version-test-on-fake "1.8.2"
    (should (equal (scooter-server-version 'home) "1.8.2"))
    (should (equal (scooter-server-version 'home t) "1.8.2"))
    (should (= (length warnings) 1))
    (should (string-match-p "home runs Scooter 1\\.8\\.2.*synced against 1\\.6\\.0" (car warnings)))
    (should (string-search scooter-version-changelog (car warnings)))))

(ert-deftest scooter-version-test-one-release-ahead-stays-quiet ()
  (scooter-version-test-on-fake "1.7.3"
    (should (equal (scooter-server-version 'home) "1.7.3"))
    (should-not warnings)))

(ert-deftest scooter-version-test-older-server-is-unknown ()
  (scooter-version-test-on-fake ""
    (should-not (scooter-server-version 'home))
    (should (equal (scooter-version-label 'home) ""))
    (should (eq (gethash 'home scooter-version--cache) 'unknown))))

(ert-deftest scooter-version-test-never-prompts ()
  ;; Not signed in: the version is unknown, and nobody is asked to sign in.
  (scooter-version-test-on-fake "1.6.0"
    (scooter-auth-forget 'home)
    (cl-letf (((symbol-function 'read-passwd) (lambda (&rest _) (error "Prompted")))
              ((symbol-function 'y-or-n-p) (lambda (&rest _) (error "Prompted"))))
      (should-not (scooter-server-version 'home)))))

(ert-deftest scooter-version-test-api-key-server-sends-nothing ()
  (let ((scooter-servers '((home :url "http://127.0.0.1:1" :auth api-key)))
        (scooter-version--cache (make-hash-table :test #'eq)))
    (cl-letf (((symbol-function 'scooter-http-curl) (lambda (&rest _) (error "Sent a request"))))
      (should-not (scooter-server-version 'home)))))

(ert-deftest scooter-version-test-list-heading ()
  (let ((scooter-version--cache (make-hash-table :test #'eq)))
    (puthash 'home "1.6.0" scooter-version--cache)
    (scooter-test-with-list (list '((id . "a") (title . "One")))
      (should (string-match-p "^home  https://s.example  v1.6.0  1 conversation$" (buffer-string))))))

(ert-deftest scooter-version-test-about ()
  (let ((bridge (make-temp-file "scooter-bridge")))
    (unwind-protect
        (progn
          (with-temp-file bridge (insert "#!/bin/sh\necho v0.3.1\n"))
          (set-file-modes bridge #o755)
          (scooter-version-test-on-fake "1.8.0"
            (let ((scooter-servers (append scooter-servers
                                           '((keyed :url "http://127.0.0.1:1" :auth api-key))))
                  (scooter-acp-command (list bridge "acp")))
              (save-window-excursion
                (scooter-about)
                (with-current-buffer "*scooter-about*"
                  (let ((text (buffer-string)))
                    (should (string-match-p "^  scooter-mode  0\\.1\\.0 (synced against Scooter 1\\.6\\.0, main 2469e13)$" text))
                    (should (string-match-p "^  bridge        v0\\.3\\.1$" text))
                    (should (string-match-p
                             "^  home   v1\\.8\\.0  (newer than scooter-mode knows)  https://github\\.com/chadac-me/scooter/tree/v1\\.8\\.0$"
                             text))
                    (should (string-match-p "^  keyed  unknown (an API key can't read /version\\.json)$" text))
                    (goto-char (point-min))
                    (search-forward "tree/v1.8.0")
                    (should (button-at (1- (point)))))
                  (kill-buffer)))
              (should (= (length warnings) 1)))))
      (delete-file bridge))))

(ert-deftest scooter-version-test-about-without-bridge ()
  (let ((scooter-servers nil)
        (scooter-acp-command '("scooter-no-such-bridge" "acp")))
    (cl-letf (((symbol-function 'scooter-install-path) (lambda (&rest _) "/nonexistent/scooter")))
      (with-temp-buffer
        (scooter-about--insert nil (scooter-version-bridge))
        (should (string-match-p "^  bridge        not installed$" (buffer-string)))
        (should (string-match-p "None configured" (buffer-string)))))))

;;;; Missing routes

(ert-deftest scooter-version-test-missing-contrib-and-release ()
  (let ((scooter-servers '((home :url "https://s.example")))
        (scooter-version--cache (make-hash-table :test #'eq)))
    (should (equal (scooter-version-missing 'home "/contrib-api/apikeys/keys")
                   "Managing API keys needs the `apikeys' contrib, which home doesn't enable"))
    (should (equal (scooter-version-missing 'home "/conversations/c1/contrib-api/mcpservers/servers")
                   "Managing MCP servers needs the `mcpservers' contrib, which home doesn't enable"))
    (should (equal (scooter-version-missing 'home "/conversations/c1/contrib-api/kanban/card")
                   "The kanban board needs the `kanban' contrib, which home doesn't enable"))
    (should (equal (scooter-version-missing 'home "/roles")
                   "The Admin Area needs Scooter 1.6.0 or newer; home runs an older release"))
    (puthash 'home "1.5.1" scooter-version--cache)
    (should (equal (scooter-version-missing 'home "/users?q=a")
                   "The Admin Area needs Scooter 1.6.0 or newer; home runs v1.5.1"))
    (should-not (scooter-version-missing 'home "/conversations"))))

(ert-deftest scooter-version-test-404-messages ()
  (let ((scooter-servers '((home :url "https://s.example")))
        (scooter-version--cache (make-hash-table :test #'eq)))
    (puthash 'home "1.5.1" scooter-version--cache)
    (cl-letf (((symbol-function 'scooter-request)
               (lambda (_s method path &rest _)
                 (signal 'scooter-http-error (list (format "%s %s: 404 {}" method path)))))
              ((symbol-function 'scooter-api-keys--call)
               (lambda (_s method path &rest _)
                 (signal 'scooter-http-error (list (format "%s %s: 404 {}" method path)))))
              ((symbol-function 'scooter-whoami) #'ignore))
      (should (equal (scooter-admin--fetch 'home)
                     "The Admin Area needs Scooter 1.6.0 or newer; home runs v1.5.1."))
      (should (equal (error-message-string (should-error (scooter-api-keys-fetch 'home) :type 'user-error))
                     "Scooter[home]: Managing API keys needs the `apikeys' contrib, which home doesn't enable")))))

;;; scooter-version-test.el ends here
