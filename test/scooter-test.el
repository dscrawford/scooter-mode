;;; scooter-test.el --- Tests for scooter-mode  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter)
(require 'scooter-admin)
(require 'scooter-link)

;; Keep tests away from the user's auth-source files.
(setq auth-sources nil)

(ert-deftest scooter-test-slug ()
  (should (equal (scooter-slug "Fix the login redirect!" "abc") "fix-the-login-redirect"))
  (should (equal (scooter-slug "  --Ünïcode & spaces--  " "abc") "n-code-spaces"))
  (should (equal (scooter-slug nil "0123456789abcdef") "01234567"))
  (should (equal (scooter-slug "" "abc") "abc"))
  (should (<= (length (scooter-slug (make-string 60 ?a) "x")) 40)))

(ert-deftest scooter-test-status ()
  (should (eq (scooter-list-status '((status . "running") (awaitingInputAt . 5) (runStartedAt . 1))) 'awaiting))
  (should (eq (scooter-list-status '((status . "running") (runStartedAt . 1))) 'running))
  (should (eq (scooter-list-status '((status . "running"))) 'idle))
  (should (eq (scooter-list-status '((status . "suspended") (runStartedAt . 1))) 'suspended))
  (should (eq (scooter-list-status '((status . "failed") (awaitingInputAt . 5))) 'failed)))

(ert-deftest scooter-test-auth-wall ()
  (should (scooter-http-auth-wall-p 401 "application/json"))
  (should (scooter-http-auth-wall-p 302 ""))
  (should (scooter-http-auth-wall-p 403 "text/html"))
  (should (scooter-http-auth-wall-p 200 "text/html; charset=utf-8"))
  (should-not (scooter-http-auth-wall-p 403 "application/json"))
  (should-not (scooter-http-auth-wall-p 404 "application/json"))
  (should-not (scooter-http-auth-wall-p 200 "application/json")))

(ert-deftest scooter-test-jwt-exp ()
  (let ((token (concat "e30." (base64url-encode-string "{\"exp\":1700000000}" t) ".sig")))
    (should (= (scooter-auth--jwt-exp token) 1700000000)))
  (should (= (scooter-auth--jwt-exp "garbage") 0)))

(ert-deftest scooter-test-pkce ()
  ;; Expected value computed independently with Perl's Digest::SHA.
  (should (equal (scooter-auth-pkce-challenge "dBjftJeZ4CVP-mJ92K1hgPLBEsl4XBO6pqR1Vie9rF8")
                 "niQw9d7JkLeYdv9DhxacziU9zeJo1l1b1rGVtP0T2i4"))
  (let ((a (scooter-auth--random 32)) (b (scooter-auth--random 32)))
    (should (= (length a) 43))
    (should-not (equal a b))))

(ert-deftest scooter-test-cookie-replaces-saved-one ()
  (let* ((file (make-temp-file "scooter-authinfo"))
         (auth-sources (list file))
         (auth-source-save-behavior t)
         (scooter-servers '((home :url "https://s.example" :auth cookie)))
         (scooter-auth--cache (make-hash-table :test #'eq)))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "machine other.example login me password keep\n"
                    "machine s.example login _oauth2_proxy password stale\n"))
          (scooter-auth-set-cookie 'home "fresh")
          ;; A restart: only auth-source remembers the cookie.
          (clrhash scooter-auth--cache)
          (auth-source-forget-all-cached)
          (should (equal (scooter-auth--cookie 'home) "fresh"))
          (with-temp-buffer
            (insert-file-contents file)
            (should (= (count-matches "_oauth2_proxy" (point-min) (point-max)) 1))
            (should (search-forward "password keep" nil t))))
      (delete-file file))))

(ert-deftest scooter-test-headers-json ()
  (let ((scooter-servers '((home :url "https://s.example" :auth cookie)
                           (dev :url "http://localhost:8080")))
        (scooter-auth--cache (make-hash-table :test #'eq)))
    (scooter-auth-set-cookie 'home "_oauth2_proxy=abc")
    (should (equal (json-parse-string (scooter-auth-headers-json "home") :object-type 'alist)
                   '((Cookie . "_oauth2_proxy=abc"))))
    (should (equal (scooter-auth-headers-json "dev") "{}"))))

(ert-deftest scooter-test-cookie-name-names-the-header-and-the-secret ()
  ;; A server whose oauth2-proxy runs with --cookie-name: the header, the
  ;; pasted prefix and the auth-source entry all use that name.
  (let ((scooter-servers '((home :url "https://s.example"
                                 :auth (cookie :cookie-name "__Host-scooter_oauth2"))))
        (scooter-auth--cache (make-hash-table :test #'eq))
        saved)
    (cl-letf (((symbol-function 'scooter-auth--save-secret)
               (lambda (_host user secret) (push (cons user secret) saved)))
              ((symbol-function 'scooter-auth--secret)
               (lambda (_host user) (and (equal user "__Host-scooter_oauth2") "stored"))))
      (scooter-auth-set-cookie 'home "__Host-scooter_oauth2=abc")
      (should (equal (scooter-auth-headers 'home) '(("Cookie" . "__Host-scooter_oauth2=abc"))))
      (should (equal saved '(("__Host-scooter_oauth2" . "abc"))))
      ;; A restart: the cookie comes back from auth-source under that name.
      (clrhash scooter-auth--cache)
      (should (equal (scooter-auth-headers 'home) '(("Cookie" . "__Host-scooter_oauth2=stored")))))))

(ert-deftest scooter-test-headers-command-keeps-placeholder ()
  (let ((server-socket-dir "/tmp/emacs-sock") (server-name "server"))
    (should (string-match-p "{retry})'\\'" (scooter-agent-shell-headers-command 'home)))))

(ert-deftest scooter-test-acp-arguments ()
  (let ((scooter-servers '((home :url "https://s.example/" :model "m1")))
        (scooter-acp-command '("scooter" "acp")))
    (cl-letf (((symbol-function 'scooter-agent-shell--headers-args) (lambda (_) '("--headers-file" "f"))))
      (should (equal (scooter-acp-arguments 'home :project t)
                     '("acp" "--server" "https://s.example" "--model" "m1" "--project" "--headers-file" "f"))))))

(ert-deftest scooter-test-acp-arguments-self ()
  (let ((scooter-servers '((sandbox :self t)))
        (scooter-acp-command '("scooter" "acp")))
    (should (equal (scooter-acp-arguments 'sandbox) '("acp" "--self")))))

(ert-deftest scooter-test-acp-arguments-replay-turns ()
  (let ((scooter-servers '((sandbox :self t)))
        (scooter-acp-command '("scooter" "acp"))
        (scooter-acp-replay-turns 30))
    (should (equal (scooter-acp-arguments 'sandbox) '("acp" "--self" "--replay-turns" "30")))))

(defconst scooter-test--dir (file-name-directory (or load-file-name buffer-file-name))
  "This file's directory, captured at load time.")

(defmacro scooter-test-with-fake-server (url-var &rest body)
  "Run BODY with URL-VAR bound to a fake Scooter's base URL."
  (declare (indent 1))
  `(let* ((proc (start-process "fake-scooter" (generate-new-buffer " *fake*") "emacs" "-Q" "--batch" "-l"
                               (expand-file-name "fake-server.el" scooter-test--dir)))
          (port nil))
     (unwind-protect
         (progn
           (with-current-buffer (process-buffer proc)
             (with-timeout (10 (error "Fake server didn't start"))
               (while (not (string-match "^\\([0-9]+\\)$" (buffer-string)))
                 (accept-process-output proc 0.1)))
             (setq port (match-string 1 (buffer-string))))
           (let ((,url-var (format "http://127.0.0.1:%s" port)))
             ,@body))
       (delete-process proc))))

(ert-deftest scooter-test-request-retries-after-auth-wall ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url :auth cookie)))
          (scooter-auth--cache (make-hash-table :test #'eq))
          (asked 0))
      (scooter-auth-set-cookie 'home "stale")
      (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                ((symbol-function 'read-passwd) (lambda (&rest _) (cl-incf asked) "good"))
                ((symbol-function 'y-or-n-p) #'ignore))
        (should (equal (scooter-request 'home "GET" "/whoami") '((id . "me"))))
        (should (= asked 1))
        ;; The fresh cookie is reused.
        (should (equal (scooter-request 'home "GET" "/whoami") '((id . "me"))))
        (should (= asked 1))))))

(ert-deftest scooter-test-request-gives-up-after-one-retry ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url :auth cookie)))
          (scooter-auth--cache (make-hash-table :test #'eq)))
      (scooter-auth-set-cookie 'home "stale")
      (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                ((symbol-function 'read-passwd) (lambda (&rest _) "still-bad"))
                ((symbol-function 'y-or-n-p) #'ignore))
        (should-error (scooter-request 'home "GET" "/whoami") :type 'scooter-auth-wall)))))

(ert-deftest scooter-test-nested-sign-in-does-not-prompt-again ()
  ;; While one shell's cookie prompt is open, other shells' bridges run
  ;; emacsclient too; their evals run nested inside the open prompt.  They
  ;; get "null" (ask again shortly), not a second prompt or an error, and
  ;; the next ask after the prompt closes gets the new cookie.
  (let ((scooter-servers '((home :url "https://s.example" :auth cookie)))
        (scooter-auth--cache (make-hash-table :test #'eq))
        (asked 0)
        nested)
    (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
              ((symbol-function 'scooter-auth--save-secret) #'ignore)
              ((symbol-function 'y-or-n-p) #'ignore)
              ((symbol-function 'read-passwd)
               (lambda (&rest _)
                 (cl-incf asked)
                 (when (= asked 1)
                   (setq nested (list (scooter-auth-headers-json "home" t)
                                      (scooter-auth-headers-json "home" t)
                                      (scooter-auth-headers-json "home"))))
                 "fresh")))
      (scooter-auth-set-cookie 'home "stale")
      (should (equal (scooter-auth-headers 'home t) '(("Cookie" . "_oauth2_proxy=fresh"))))
      (should (= asked 1))
      (should (equal nested '("null" "null" "null")))
      (should (equal (scooter-auth-headers-json "home") "{\"Cookie\":\"_oauth2_proxy=fresh\"}"))
      (should (= asked 1)))))

(ert-deftest scooter-test-nested-elisp-request-during-sign-in-errors ()
  ;; Emacs's own requests (a list refresh timer) nested in the prompt get a
  ;; user-error, not a second prompt.
  (let ((scooter-servers '((home :url "https://s.example" :auth cookie)))
        (scooter-auth--cache (make-hash-table :test #'eq))
        (asked 0)
        nested)
    (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
              ((symbol-function 'scooter-auth--save-secret) #'ignore)
              ((symbol-function 'y-or-n-p) #'ignore)
              ((symbol-function 'read-passwd)
               (lambda (&rest _)
                 (cl-incf asked)
                 (setq nested (condition-case err (scooter-auth-headers 'home)
                                (user-error (error-message-string err))))
                 "fresh")))
      (scooter-auth-headers 'home t)
      (should (= asked 1))
      (should (string-match-p "already signing in" nested)))))

(ert-deftest scooter-test-api-key-goes-to-the-api-key-endpoint ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url :auth api-key)))
          (scooter-auth--cache (make-hash-table :test #'eq))
          (asked 0))
      (scooter-auth-set-api-key 'home "sct_revoked")
      (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                ((symbol-function 'scooter-auth--save-secret) #'ignore)
                ((symbol-function 'read-passwd) (lambda (&rest _) (cl-incf asked) "sct_good"))
                ((symbol-function 'y-or-n-p) #'ignore))
        ;; A refused key is asked for again, once.
        (should (equal (scooter-request 'home "GET" "/whoami") '((id . "me"))))
        (should (equal (scooter-request 'home "GET" "/whoami") '((id . "me"))))
        (should (= asked 1))))))

(ert-deftest scooter-test-api-key-must-look-like-one ()
  (let ((scooter-servers '((home :url "https://s.example" :auth api-key)))
        (scooter-auth--cache (make-hash-table :test #'eq)))
    (should-error (scooter-auth-set-api-key 'home "_oauth2_proxy=abc") :type 'user-error)))

(ert-deftest scooter-test-api-key-servers-have-no-tramp ()
  (let ((scooter-servers '((home :url "https://s.example" :auth api-key))))
    (should-error (scooter-tramp-spec-json 'home "c1") :type 'user-error)))

(ert-deftest scooter-test-json-403-is-an-error-not-a-wall ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url))))
      (let ((err (should-error (scooter-request 'home "POST" "/forbidden") :type 'scooter-http-error)))
        (should (string-match-p "not your conversation" (format "%s" err)))))))




(ert-deftest scooter-test-agent-shell-config-runs-the-bridge ()
  (let ((scooter-servers '((home :url "https://s.example")))
        (scooter-acp-command '("scooter" "acp")))
    (cl-letf (((symbol-function 'scooter-agent-shell--headers-args) (lambda (_) '("--headers-file" "f")))
              ((symbol-function 'scooter-install-program) #'identity))
      (let* ((config (scooter-agent-shell-config 'home :title "fix-login"))
             (client (with-temp-buffer (funcall (map-elt config :client-maker) (current-buffer)))))
        (should (equal (map-elt config :buffer-name) "Scooter fix-login@home"))
        (should (member "--server" (map-elt client :command-params)))
        (should (equal (cons (map-elt client :command) (map-elt client :command-params))
                       '("scooter" "acp" "--server" "https://s.example" "--headers-file" "f")))))))

(ert-deftest scooter-test-agent-shell-forms-are-buffer-local ()
  (let ((scooter-servers '((home :url "https://s.example"))))
    (cl-letf (((symbol-function 'scooter-agent-shell--headers-args) (lambda (_) nil))
              ((symbol-function 'scooter-install-program) #'identity))
      (dolist (on '(t nil))
        (let ((scooter-agent-shell-forms on)
              (config (scooter-agent-shell-config 'home)))
          (with-temp-buffer
            (funcall (map-elt config :client-maker) (current-buffer))
            (should (eq agent-shell-elicitation--experimental-feature-enabled on)))))
      (should-not (default-value 'agent-shell-elicitation--experimental-feature-enabled)))))

(ert-deftest scooter-test-checklist-form-reads-as-multi-selects ()
  ;; The bridge's ask_checklist form, verbatim from its wire format.
  (require 'agent-shell-elicitation)
  (let* ((schema (json-parse-string
                  (concat "{\"properties\":{"
                          "\"group_0\":{\"default\":[\"a\"],\"items\":{\"anyOf\":["
                          "{\"const\":\"a\",\"description\":\"entry point\",\"title\":\"scooter.el\"},"
                          "{\"const\":\"b\",\"title\":\"scooter-list.el\"}]},"
                          "\"title\":\"Lisp\",\"type\":\"array\"},"
                          "\"group_1\":{\"default\":[],\"items\":{\"anyOf\":["
                          "{\"const\":\"c\",\"title\":\"README.md\"}]},"
                          "\"title\":\"More items\",\"type\":\"array\"},"
                          "\"note\":{\"title\":\"A note for the agent\",\"type\":\"string\"}},"
                          "\"required\":[],\"type\":\"object\"}")
                  :object-type 'alist :null-object nil :false-object nil))
         (fields (agent-shell-elicitation--parse-schema :requested-schema schema)))
    (should (equal (mapcar (lambda (f) (map-elt f :key)) fields) '("group_0" "group_1" "note")))
    (should (equal (mapcar (lambda (f) (map-elt f :type)) fields) '(multi-select multi-select string)))
    (should (equal (map-elt (car fields) :default) '("a")))
    (should-not (map-elt (cadr fields) :default))
    (should (equal (map-elt (cadr fields) :title) "More items"))
    (should (equal (mapcar (lambda (o) (map-elt o :title)) (map-elt (car fields) :options))
                   '("scooter.el" "scooter-list.el")))
    (should-not (seq-some (lambda (f) (map-elt f :required)) fields))))

(ert-deftest scooter-test-install-verifies-and-writes ()
  (let* ((bin (unibyte-string 0 127 128 255 10 13))
         (asset (concat "scooter-" (scooter-install--platform)))
         (user-emacs-directory (make-temp-file "scooter-ued" t))
         (sums (format "%s  %s\n" (secure-hash 'sha256 bin) asset)))
    (cl-letf (((symbol-function 'scooter-install--fetch)
               (lambda (url) (if (string-suffix-p "SHA256SUMS" url) sums bin))))
      (let ((path (scooter-install "9.9.9")))
        (should (file-executable-p path))
        (should (equal (with-temp-buffer
                         (set-buffer-multibyte nil)
                         (insert-file-contents-literally path)
                         (buffer-string))
                       bin))))))

(ert-deftest scooter-test-install-rejects-bad-checksum ()
  (let ((user-emacs-directory (make-temp-file "scooter-ued" t))
        (asset (concat "scooter-" (scooter-install--platform))))
    (cl-letf (((symbol-function 'scooter-install--fetch)
               (lambda (url) (if (string-suffix-p "SHA256SUMS" url)
                                 (format "%s  %s\n" (make-string 64 ?0) asset)
                               "tampered"))))
      (should-error (scooter-install "9.9.9"))
      (should-not (file-exists-p (scooter-install-path "9.9.9"))))))

(ert-deftest scooter-test-install-program-prefers-path ()
  (let ((scooter-install-binary nil))
    (should (equal (scooter-install-program "sh") (executable-find "sh")))
    (should-error (scooter-install-program "no-such-scooter-binary") :type 'user-error)))

(defun scooter-test--lisp-dir ()
  "The package's lisp/ directory."
  (file-name-directory (locate-library "scooter")))

(ert-deftest scooter-test-list-from-autoloads-in-fresh-emacs ()
  ;; One process with everything loaded hides missing requires; start cold.
  (scooter-test-with-fake-server url
    (let* ((dir (make-temp-file "scooter-autoloads" t))
           (defs (expand-file-name "scooter-autoloads.el" dir))
           (form `(progn
                    (setq load-path ',load-path)
                    (load ,defs nil t)
                    (setq scooter-servers '((home :url ,url)))
                    (scooter-list 'home)
                    (princ (with-current-buffer "*scooter: home*" (buffer-string))))))
      (loaddefs-generate (scooter-test--lisp-dir) defs)
      (with-temp-buffer
        (let ((rc (call-process "emacs" nil t nil "-Q" "--batch" "--eval" (prin1-to-string form))))
          (should (= rc 0))
          (should (string-match-p "^★ Starred (1)\n● Fix login +m1 .* [0-9]+d$" (buffer-string)))
          (should (string-match-p "^Recent (1)\n○ 01234567 " (buffer-string)))
          (should-not (string-match-p "void" (buffer-string))))))))

(defvar scooter-test--folders nil
  "The folders `scooter-test-with-list' serves.")

(defmacro scooter-test-with-list (convs &rest body)
  "Run BODY in a list buffer showing CONVS on server home."
  (declare (indent 1))
  `(let ((scooter-servers '((home :url "https://s.example")))
         (scooter-list--folds-loaded t)
         (scooter-list--saved-folds nil)
         (scooter-whoami--cache (make-hash-table :test #'eq)))
     (cl-letf (((symbol-function 'scooter-list--fetch) (lambda (_) ,convs))
               ((symbol-function 'scooter-list--fetch-default) #'ignore)
               ((symbol-function 'scooter-list--fetch-folders) (lambda (_) scooter-test--folders))
               ((symbol-function 'scooter-list--start-streams) #'ignore))
       (save-window-excursion
         (scooter-list 'home)
         (unwind-protect (progn ,@body)
           (kill-buffer "*scooter: home*"))))))

(ert-deftest scooter-test-list-rows-align ()
  (let ((now (* 1000 (float-time))))
    (scooter-test-with-list
        (list `((id . "a") (title . "Short") (starred . t) (runStartedAt . 1) (lastActivityAt . ,(- now 540000)))
              `((id . "b") (title . "A much longer conversation title") (model . "m2") (runStartedAt . 1)
                (lastActivityAt . ,(- now 7200000))))
      (should (string-match-p "^● Short +.* 9m$" (buffer-string)))
      (let ((cols (mapcar (lambda (re) (goto-char (point-min)) (re-search-forward re) (current-column))
                          '(" 9m" " 2h"))))
        (should (apply #'= cols))))))

(ert-deftest scooter-test-list-header-matches-columns ()
  (scooter-test-with-list (list '((id . "a") (title . "T") (model . "m1") (owner . "me@x")))
    (should (string-match-p "\\`home  https://s.example  1 conversation\n +Title +Model +Links +Owner +Active\n"
                            (buffer-string)))
    (cl-flet ((col (re) (goto-char (point-min)) (re-search-forward re) (goto-char (match-beginning 0)) (current-column)))
      (should (= (col "Model") (col "m1"))))))

;;;; Link labels

(defconst scooter-test--link-kinds
  ;; Every (source . resourceType) chadac-me/scooter links, with its full
  ;; and short label.  A kind added to `scooter-link-kinds' must be added
  ;; here too, or `scooter-test-link-kinds-are-all-labelled' fails.
  '((("github" . "pr") "GitHub PR #12: Fix login" "#12")
    (("github" . "pull_request") "GitHub (ghe.corp.com) PR: o/r #7" "#7")
    (("github" . "issue") "GitHub issue #3: Crash" "#3")
    (("gitlab" . "mr") "GitLab MR !4: Bump" "!4")
    (("gitlab" . "merge_request") "GitLab MR !5" "!5")
    (("gitlab" . "issue") "GitLab issue #6: Flaky" "#6")
    (("jira" . "issue") "Jira issue ABC-1" "ABC-1")
    (("slack" . "thread") "Slack thread: #ops thread" "Slack")
    (("atlassian-confluence" . "page") "Confluence page: Runbook" "Confluence"))
  "Each link kind the server makes, its full label and its short one.")

(defun scooter-test--fake-links ()
  "The links test/fake-server.el serves, one of every kind."
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url))))
      (append (alist-get 'links (scooter-request 'home "GET" "/conversations/c1/links")) nil))))

(ert-deftest scooter-test-link-kinds-are-all-labelled ()
  (should (equal (mapcar #'car scooter-link-kinds) (mapcar #'car scooter-test--link-kinds)))
  (let ((scooter-link-icons nil)
        (links (scooter-test--fake-links)))
    (pcase-dolist (`(,kind ,full ,short) scooter-test--link-kinds)
      (let ((link (seq-find (lambda (l) (equal (cons (alist-get 'source l) (alist-get 'resourceType l)) kind))
                            links)))
        (should link)
        (should (assoc (car kind) scooter-link-sources))
        (should (equal (scooter-link-label link) full))
        (should (equal (scooter-link-label link t) short))))))

(ert-deftest scooter-test-link-label-fallback ()
  (let ((scooter-link-icons nil))
    (should (equal (scooter-link-label '((source . "jenkins") (resourceType . "build_run")
                                         (url . "https://ci.example/job/app/42/")))
                   "Jenkins build run"))
    (should (equal (scooter-link-label '((source . "spinnaker") (resourceType . "pipeline") (title . "deploy")) t)
                   "Spinnaker"))
    ;; The list's bare sources, from rows with no links.
    (should (equal (scooter-link-label '((source . "jira"))) "Jira"))
    (should (equal (scooter-link-label '((source . "github") (resourceType . "pr")
                                         (url . "https://www.github.com/o/r/pull/1")))
                   "GitHub PR #1"))))

(ert-deftest scooter-test-link-icons ()
  (let ((link '((source . "gitlab") (resourceType . "mr") (url . "https://gitlab.com/g/p/-/merge_requests/4"))))
    (let ((scooter-link-icons nil))
      (should-not (scooter-link-source-icon link)))
    (if (locate-library "nerd-icons")
        (should (string-suffix-p " !4" (scooter-link-label link t)))
      (let* ((label (scooter-link-label link t 'scooter-list-link)))
        (should (equal label "● !4"))
        (should (equal (get-text-property 0 'font-lock-face label) '(:foreground "#FC6D26")))
        (should (eq (get-text-property 2 'font-lock-face label) 'scooter-list-link))
        (should (equal (get-text-property 2 'help-echo label) (alist-get 'url link))))
      (should (eq (get-text-property 0 'font-lock-face (scooter-link-source-icon '((source . "jenkins")))) 'shadow)))))

(ert-deftest scooter-test-list-pad-to-keeps-a-gap ()
  (let ((short (scooter-list--pad-to "Jira" 10))
        (long (scooter-list--pad-to "GitHub (ghe.corp.com)" 10)))
    (should (equal (get-text-property 4 'display short) '(space :align-to 10)))
    ;; Past the stop, a real space: :align-to would draw it zero-wide.
    (should (equal long "GitHub (ghe.corp.com) "))
    (should-not (get-text-property 21 'display long))))

(ert-deftest scooter-test-list-link-labels ()
  (let ((scooter-link-icons nil))
    (should (equal (scooter-list--col-links
                    '((links . [((source . "github") (url . "https://github.com/o/r/pull/12"))
                                ((source . "slack"))])))
                   "#12 Slack"))
    (should (equal (scooter-list--col-links '((sources "jira"))) "Jira"))))

;;;; PR and MR states on links

(defun scooter-test--pr (state)
  "A PR link in STATE."
  `((source . "github") (resourceType . "pull_request") (url . "https://github.com/o/r/pull/12")
    (title . "Fix login") (state . ,state)))

(ert-deftest scooter-test-link-state-faces-and-tooltips ()
  (let ((scooter-link-icons nil))
    (pcase-dolist (`(,state ,face ,tip) '(("open" scooter-link-open "Open: Fix login")
                                          ("draft" scooter-link-draft "Draft: Fix login")
                                          ("merged" scooter-link-merged "Merged: Fix login")
                                          ("closed" scooter-link-closed "Closed: Fix login")))
      (let ((s (scooter-link-decorate (scooter-test--pr state) "#12" 'scooter-list-link)))
        (should (equal s "#12"))
        (should (eq (get-text-property 0 'font-lock-face s) face))
        (should (equal (get-text-property 0 'help-echo s) tip))))
    ;; No state, or one this client doesn't know: drawn as before.
    (dolist (state '(nil "queued"))
      (let ((s (scooter-link-decorate (scooter-test--pr state) "#12" 'scooter-list-link)))
        (should (eq (get-text-property 0 'font-lock-face s) 'scooter-list-link))
        (should-not (get-text-property 0 'help-echo s))))))

(ert-deftest scooter-test-link-state-icons ()
  (let ((installed (featurep 'nerd-icons))
        (asked nil))
    (unwind-protect
        (cl-letf (((symbol-function 'nerd-icons-octicon)
                   (lambda (name &rest args) (push (cons name (plist-get args :face)) asked) "G")))
          (provide 'nerd-icons)
          (let ((scooter-link-icons t))
            (let ((s (scooter-link-decorate (scooter-test--pr "merged") "#12")))
              (should (equal s "G #12"))
              (should (equal (get-text-property 0 'help-echo s) "Merged: Fix login")))
            (should (equal asked '(("nf-oct-git_merge" . scooter-link-merged))))
            (should-not (scooter-link-icon "queued")))
          (let ((scooter-link-icons nil))
            (should (equal (scooter-link-decorate (scooter-test--pr "merged") "#12") "#12"))))
      (unless installed (setq features (delq 'nerd-icons features))))))

(ert-deftest scooter-test-list-shows-link-states ()
  (let ((scooter-link-icons nil))
    (let ((cell (scooter-list--col-links `((links . [,(scooter-test--pr "merged") ((source . "slack"))])))))
      (should (equal cell "#12 Slack"))
      (should (eq (get-text-property 0 'font-lock-face cell) 'scooter-link-merged))
      (should (eq (get-text-property 4 'font-lock-face cell) 'scooter-list-link)))
    (scooter-test-with-list (list `((id . "a") (title . "T") (links . [,(scooter-test--pr "closed")])))
      (goto-char (point-min))
      (search-forward "● T")
      (magit-section-show (magit-current-section))
      (should (string-match-p "links +GitHub +PR +#12 Closed: Fix login"
                              (buffer-substring-no-properties (point-min) (point-max)))))))

(ert-deftest scooter-test-link-icons-key ()
  (require 'scooter-kanban)
  (should (eq (keymap-lookup scooter-list-mode-map "I") #'scooter-toggle-link-icons))
  (should (eq (keymap-lookup scooter-kanban-mode-map "I") #'scooter-toggle-link-icons))
  (let ((scooter-link-icons t))
    (with-temp-buffer
      (scooter-toggle-link-icons)
      (should-not scooter-link-icons))))

(ert-deftest scooter-test-link-label-with-a-state ()
  (let ((scooter-link-icons nil)
        (pr (scooter-test--pr "merged")))
    ;; The state's colour and tooltip win over the label's face and URL.
    (let ((s (scooter-link-label pr t 'scooter-list-link)))
      (should (equal s "#12"))
      (should (eq (get-text-property 0 'font-lock-face s) 'scooter-link-merged))
      (should (equal (get-text-property 0 'help-echo s) "Merged: Fix login")))
    (should (equal (scooter-link-label pr) "Merged: GitHub PR #12: Fix login")))
  ;; A broker auto-link says pr or mr, a webhook pull_request: all reviews.
  (should (scooter-link-review-p '((source . "github") (resourceType . "pr"))))
  (should (scooter-link-review-p '((source . "gitlab") (resourceType . "merge_request"))))
  (should-not (scooter-link-review-p '((source . "github") (resourceType . "issue")))))

(ert-deftest scooter-test-list-redraws-when-a-pr-state-changes ()
  ;; The fake server's PR is open, then merged, and its event stream
  ;; sends the upsert that change makes.
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url)))
          (scooter-link-icons nil))
      (save-window-excursion
        (scooter-list 'home)
        (with-current-buffer "*scooter: home*"
          (unwind-protect
              (cl-flet ((face () (save-excursion
                                   (goto-char (point-min))
                                   (search-forward "#12")
                                   (get-text-property (match-beginning 0) 'font-lock-face))))
                (should (eq (face) 'scooter-link-open))
                (with-timeout (10 (ert-fail "no redraw"))
                  (while (not (eq (face) 'scooter-link-merged))
                    (accept-process-output nil 0.1))))
            (kill-buffer)))))))

(ert-deftest scooter-test-list-details-fold-and-persist ()
  (scooter-test-with-list (list '((id . "conv-1") (title . "Topic") (owner . "me@x")))
    (goto-char (point-min))
    (search-forward "Topic")
    (should (oref (magit-current-section) hidden))
    (magit-section-show (magit-current-section))
    (should (string-match-p "^ +id +conv-1$" (buffer-string)))
    (should (string-match-p "^ +url +https://s.example/chat/conv-1$" (buffer-string)))
    (scooter-list-refresh)
    (should (string-match-p "^ +id +conv-1$" (buffer-string)))))

(ert-deftest scooter-test-list-status-icons ()
  (scooter-test-with-list
      (list '((id . "a") (title . "Wait") (awaitingInputAt . 1) (model . "m1"))
            '((id . "b") (title . "Run") (runStartedAt . 1))
            '((id . "c") (title . "Boom") (status . "failed") (starred . t)))
    (cl-flet ((icon (title) (goto-char (point-min)) (search-forward title) (char-after (pos-bol))))
      (should (equal (string (icon "Wait")) "!"))
      (should (eq (get-text-property (pos-bol) 'font-lock-face) 'scooter-list-awaiting))
      (should (string-prefix-p "Waiting on you for " (get-text-property (pos-bol) 'help-echo)))
      (icon "Run")
      (should (eq (get-text-property (pos-bol) 'font-lock-face) 'scooter-list-running))
      (should (string-match-p "\\`Agent working.*\nA turn is in progress\\.\\'"
                              (get-text-property (pos-bol) 'help-echo)))
      (icon "m1")
      (should (eq (get-text-property (1- (point)) 'font-lock-face) 'scooter-list-model)))))

(ert-deftest scooter-test-list-starred-first ()
  (scooter-test-with-list
      (list '((id . "a") (title . "Newest"))
            '((id . "b") (title . "Older") (starred . t)))
    (cl-flet ((pos (text) (string-search text (buffer-string))))
      (should (< (pos "★ Starred (1)\n● Older") (pos "Recent (1)\n● Newest"))))))

(ert-deftest scooter-test-list-shows-fetch-errors ()
  (scooter-test-with-list "Scooter[home]: login required"
    (should (string-match-p "^  Scooter\\[home\\]: login required$" (buffer-string)))))

;;; Folders

(defmacro scooter-test-with-folders (&rest body)
  "Run BODY in the list buffer of a fake server with folders, folds kept in a temp file."
  (declare (indent 0))
  `(scooter-test-with-fake-server url
     (let* ((scooter-servers `((home :url ,url)))
            (scooter-list-view 'folders)
            (scooter-list-folds-file (make-temp-file "scooter-folds"))
            (scooter-list--folds-loaded nil)
            (scooter-list--saved-folds nil))
       (delete-file scooter-list-folds-file)
       (cl-letf (((symbol-function 'scooter-list--start-streams) #'ignore))
         (save-window-excursion
           (scooter-list 'home)
           (unwind-protect (progn ,@body)
             (when (get-buffer "*scooter: home*") (kill-buffer "*scooter: home*"))
             (ignore-errors (delete-file scooter-list-folds-file))))))))

(defun scooter-test--goto (text)
  "Move to the start of the line holding TEXT."
  (goto-char (point-min))
  (search-forward text)
  (goto-char (pos-bol)))

(ert-deftest scooter-test-list-folders-as-the-web-sidebar ()
  (scooter-test-with-folders
    (let ((text (buffer-string)))
      ;; Starred, then the user's folders with the board last, then Recent.
      (should (string-match-p (concat "^★ Starred (1)\n● Fix login .*\n"
                                      "Folders (2)\n"
                                      "  Work (0)\n"
                                      "    Sub (0)\n"
                                      "  ▦ Roadmap (0)  board, RET opens it\n"
                                      "Recent (1)\n○ 01234567 ")
                              text))
      ;; A board's stages are the kanban buffer's business.
      (should-not (string-match-p "Doing" text)))))

(ert-deftest scooter-test-list-move-files-and-unfiles ()
  (scooter-test-with-folders
    (scooter-test--goto "01234567")
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_p table &rest _)
                 ;; Only the user's folders, by path, and Recent.
                 (should (equal (mapcar #'car table) '("Recent" "Work" "Work / Sub")))
                 "Work / Sub")))
      (scooter-list-move))
    (should (string-match-p "^    Sub (1)\n○ 01234567 " (buffer-string)))
    (should-not (string-match-p "^Recent" (buffer-string)))
    (scooter-test--goto "01234567")
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Recent")))
      (scooter-list-move))
    (should (string-match-p "^Recent (1)\n○ 01234567 " (buffer-string)))))

(ert-deftest scooter-test-list-folder-new-rename-delete ()
  (scooter-test-with-folders
    (scooter-test--goto "  Work")
    (scooter-list-new-folder "Notes")
    (should (string-match-p "^    Sub (0)\n    Notes (0)\n" (buffer-string)))
    (scooter-test--goto "Notes")
    (scooter-list-rename-folder (scooter-list--folder-at-point) "Ideas")
    (should (string-match-p "^    Ideas (0)\n" (buffer-string)))
    (scooter-test--goto "  Work")
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (scooter-list-delete-folder))
    ;; Its subfolders move up a level.
    (should (string-match-p "^Folders (3)\n  Sub (0)\n  Ideas (0)\n  ▦ Roadmap" (buffer-string)))
    ;; A board is kanban's: no nesting in it from here.
    (scooter-test--goto "Roadmap")
    (scooter-list-new-folder "Top")
    (should (string-match-p "^  Top (0)\n" (buffer-string)))
    (scooter-test--goto "Sub (0)")
    (should-error (scooter-list-new-folder "") :type 'user-error)))

(ert-deftest scooter-test-list-new-in-a-folder-files-before-the-first-send ()
  (scooter-test-with-folders
    (let (opened)
      (cl-letf (((symbol-function 'scooter-open) (lambda (server id) (setq opened (list server id)))))
        (scooter-test--goto "  Work")
        (call-interactively #'scooter-list-new))
      ;; Filed, then opened with no message sent: a draft in Work.
      (should (equal opened '(home "n1")))
      (should (string-match-p "^  Work (1)\n● New conversation (draft)" (buffer-string)))
      (scooter-test--goto "(draft)")
      (should (eq (get-text-property (+ 2 (point)) 'font-lock-face) 'scooter-list-draft)))))

(ert-deftest scooter-test-list-c-on-a-board-points-at-kanban ()
  (scooter-test-with-folders
    (scooter-test--goto "Roadmap")
    (should-error (call-interactively #'scooter-list-new) :type 'user-error)))

(ert-deftest scooter-test-list-ret-on-a-board-opens-kanban ()
  (scooter-test-with-folders
    (let (shown)
      (cl-letf (((symbol-function 'scooter-kanban-goto-board) (lambda (&rest args) (setq shown args))))
        (scooter-test--goto "Roadmap")
        (scooter-list-open))
      (should (equal shown '(home "b1"))))))

(ert-deftest scooter-test-list-folds-are-remembered ()
  (scooter-test-with-folders
    (scooter-test--goto "  Work")
    (magit-section-hide (magit-current-section))
    (kill-buffer "*scooter: home*")
    (should (equal (with-temp-buffer (insert-file-contents scooter-list-folds-file)
                                     (read (current-buffer)))
                   '((home . "f1"))))
    ;; A new Emacs: the fold comes back from the file.
    (setq scooter-list--folds-loaded nil scooter-list--saved-folds nil)
    (scooter-list 'home)
    (scooter-test--goto "  Work")
    (should (oref (magit-current-section) hidden))
    (scooter-test--goto "    Sub")
    (should (invisible-p (point)))))

;;; Retention

(ert-deftest scooter-test-retention-labels-and-limits ()
  (should (equal (mapcar #'scooter-retention-label '(0 1 12 24 72 168 336 720))
                 '("never" "1 hour" "12 hours" "1 day" "3 days" "1 week" "2 weeks" "30 days")))
  (should (= (scooter-retention-parse " 2 " "weeks") 336))
  (should (= (scooter-retention-parse "87600" "hours") 87600))
  (dolist (bad '(("0" "days") ("1.5" "days") ("" "hours") ("-1" "hours") ("522" "weeks")))
    (should-error (apply #'scooter-retention-parse bad) :type 'user-error))
  ;; A custom value sorts among the presets, after Never.
  (should (equal (mapcar #'car (scooter-retention-choices 72 "Default (30 days)"))
                 '("Default (30 days)" "Never" "1 day" "3 days" "1 week" "30 days" "Custom…"))))

(ert-deftest scooter-test-retention-warns-in-the-last-tenth-or-day ()
  (let ((hour 3600000))
    ;; 30 days: warned from 3 days out.
    (should-not (scooter-retention-left `(:hours 720 :at ,(* 73 hour)) 0))
    (should (equal (scooter-retention-left `(:hours 720 :at ,(* 71 hour)) 0) "2d"))
    ;; 1 day: warned all day, in hours, then "<1h" until the sweep.
    (should (equal (scooter-retention-left `(:hours 24 :at ,(* 23.5 hour)) 0) "23h"))
    (should (equal (scooter-retention-left `(:hours 24 :at ,(* 0.5 hour)) 0) "<1h"))
    (should (equal (scooter-retention-left `(:hours 24 :at ,(- hour)) 0) "<1h"))
    (should-not (scooter-retention-left '(:hours 24) 0))))

(ert-deftest scooter-test-list-shows-when-conversations-are-deleted ()
  (let* ((now (* 1000 (float-time)))
         (scooter-link-icons nil)
         (scooter-test--folders
          (list :folders '(((id . "starred") (name . "Starred") (kind . "starred") (locked . t)
                            (conversationLifetimeHours . 0))
                           ((id . "f1") (name . "Work") (kind . "user") (position . 1)
                            (conversationLifetimeHours . 24))
                           ((id . "f2") (name . "Sub") (kind . "user") (parentId . "f1") (position . 1))
                           ((id . "f3") (name . "Keep") (kind . "user") (position . 2)
                            (conversationLifetimeHours . 0)))
                :placements '((a . "f2") (c . "f3") (s . "starred"))
                :placed t)))
    (scooter-test-with-list
        (list `((id . "a") (title . "Soon") (lastActivityAt . ,(- now (* 2.5 3600000))))
              `((id . "b") (title . "Later") (lastActivityAt . ,(- now 86400000)))
              `((id . "c") (title . "Kept") (lastActivityAt . ,(- now 86400000)))
              `((id . "s") (title . "Starred one") (starred . t) (lastActivityAt . 1)))
      (puthash 'home '((id . "me") (retention (defaultLifetimeHours . 720))) scooter-whoami--cache)
      (scooter-list-refresh)
      (let ((text (buffer-string)))
        ;; Folder headings name their own policy; Sub inherits Work's.
        (should (string-match-p "^  Work (0)  ⧗ 1 day\n    Sub (1)\n" text))
        (should (string-match-p "^  Keep (1)  ∞\n" text))
        ;; Inside the warning window the Active cell counts down.
        (should (string-match-p "^● Soon .* ⧗21h$" text))
        (should (string-match-p "^● Later .* 1d$" text)))
      (scooter-test--goto "⧗21h")
      (search-forward "⧗")
      (should (eq (get-text-property (point) 'font-lock-face) 'scooter-list-expiring))
      (cl-flet ((cleanup (id) (scooter-list--cleanup 'home (seq-find (lambda (c) (equal (alist-get 'id c) id))
                                                                       (cdar scooter-list--data)))))
        (should (string-match-p "\\`[-0-9]+ [0-9:]+ (in 21h), after 1 day idle, Work's policy\\'" (cleanup "a")))
        (should (eq (get-text-property 0 'font-lock-face (cleanup "a")) 'scooter-list-expiring))
        (should (string-match-p "\\`[-0-9]+ [0-9:]+, after 30 days idle, the default\\'" (cleanup "b")))
        (should (equal (cleanup "c") "never, Keep's policy"))
        (should (equal (cleanup "s") "never, starred")))
      ;; The expanded row says it too.
      (scooter-test--goto "Soon")
      (magit-section-show (magit-current-section))
      (should (string-match-p "^     cleanup +[-0-9]+ [0-9:]+ (in 21h), after 1 day idle" (buffer-string))))))

(defmacro scooter-test-with-retention (&rest body)
  "Run BODY in the folder list of the fake server, signed in as a member."
  (declare (indent 0))
  `(scooter-test-as "member" url
     (let ((scooter-list-view 'folders)
           (scooter-link-icons nil)
           (scooter-list-folds-file (make-temp-file "scooter-folds"))
           (scooter-list--folds-loaded t)
           (scooter-list--saved-folds nil))
       (cl-letf (((symbol-function 'scooter-list--start-streams) #'ignore))
         (save-window-excursion
           (scooter-list 'home)
           (unwind-protect (progn ,@body)
             (when (get-buffer "*scooter: home*") (kill-buffer "*scooter: home*"))
             (ignore-errors (delete-file scooter-list-folds-file))))))))

(defun scooter-test--set-retention (heading &rest answers)
  "Run `scooter-list-retention' on HEADING, giving ANSWERS to its prompts.
Return the choices the first prompt offered."
  (let (offered)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_p table &rest _)
                 (unless offered (setq offered (all-completions "" table)))
                 (pop answers)))
              ((symbol-function 'read-string) (lambda (&rest _) (pop answers))))
      (scooter-test--goto heading)
      (call-interactively #'scooter-list-retention))
    offered))

(ert-deftest scooter-test-list-retention-round-trips-the-server ()
  (scooter-test-with-retention
    ;; The default comes from /whoami, as the web's "Default (30 days)".
    (should (equal (scooter-test--set-retention "  Work" "1 week")
                   '("Default (30 days)" "Never" "1 day" "1 week" "30 days" "Custom…")))
    (should (string-match-p "^  Work (0)  ⧗ 1 week\n" (buffer-string)))
    ;; A subfolder falls back to its parent; Custom… takes a number and a unit.
    (should (equal (car (scooter-test--set-retention "    Sub" "Custom…" "days" "3"))
                   "Same as Work (1 week)"))
    (should (string-match-p "^    Sub (0)  ⧗ 3 days\n" (buffer-string)))
    (should (equal (scooter-test--set-retention "    Sub" "Never")
                   '("Same as Work (1 week)" "Never" "1 day" "3 days" "1 week" "30 days" "Custom…")))
    (should (string-match-p "^    Sub (0)  ∞\n" (buffer-string)))
    ;; Back to the default: the server is sent null and forgets it.
    (scooter-test--set-retention "  Work" "Default (30 days)")
    (should (string-match-p "^  Work (0)\n" (buffer-string)))
    (should-not (alist-get 'conversationLifetimeHours
                           (scooter-list--folder (plist-get (scooter-list--info 'home) :folders) "f1")))
    (should-error (scooter-test--set-retention "    Sub" "Custom…" "hours" "0") :type 'user-error)
    ;; A board is a locked folder: only its service sets its policy.
    (should-error (scooter-test--set-retention "Roadmap") :type 'user-error)))

(ert-deftest scooter-test-list-toggle-view ()
  (scooter-test-with-folders
    (scooter-list-toggle-view)
    (should-not (string-match-p "^Folders" (buffer-string)))
    (should (string-match-p "^★ Starred (1)\n● Fix login .*\nRecent (1)\n" (buffer-string)))
    (scooter-list-toggle-view)
    (should (string-match-p "^Folders (2)" (buffer-string)))))

(ert-deftest scooter-test-list-without-placements-shows-the-table ()
  ;; An API key gets folders but not what is in them.
  (let ((scooter-test--folders '(:folders (((id . "f1") (name . "Work") (kind . "user"))) :placed nil)))
    (scooter-test-with-list (list '((id . "a") (title . "T")))
      (should (string-match-p "can't see which folder holds what" (buffer-string)))
      (should (string-match-p "^Recent (1)\n● T" (buffer-string)))
      (should-error (scooter-list-new-folder "x") :type 'user-error))))

(ert-deftest scooter-test-list-drafts ()
  (should (scooter-list-draft-p '((id . "a") (title . "New chat"))))
  (should (scooter-list-draft-p '((id . "a"))))
  (should-not (scooter-list-draft-p '((id . "a") (title . "New chat") (lastReplyAt . 1))))
  (should-not (scooter-list-draft-p '((id . "a") (title . "New chat") (runStartedAt . 1))))
  (should-not (scooter-list-draft-p '((id . "a") (title . "New chat") (userTitled . t))))
  (should-not (scooter-list-draft-p '((id . "a") (title . "Fix it"))))
  (should (equal (substring-no-properties (scooter-list--col-title '((id . "a"))))
                 "New conversation (draft)")))

(ert-deftest scooter-test-list-help-key ()
  (with-temp-buffer
    (scooter-list-mode)
    (should (eq (key-binding "?") #'scooter-list-dispatch))))

(defun scooter-test--fresh-emacs (&rest forms)
  "Run FORMS in a fresh Emacs with this `load-path'; return (EXIT . OUTPUT)."
  (with-temp-buffer
    (let ((rc (call-process (expand-file-name invocation-name invocation-directory)
                            nil t nil "-Q" "--batch" "--eval"
                            (prin1-to-string `(progn (setq load-path ',load-path) ,@forms)))))
      (cons rc (buffer-string)))))

(defmacro scooter-test--skip-unless-installed (feature)
  "Skip unless FEATURE is installed; Cask installs it from MELPA."
  `(skip-unless (locate-library ,(symbol-name feature))))

(ert-deftest scooter-test-projectile-binds-s ()
  ;; Real MELPA Projectile, loaded before and after scooter-project.
  (scooter-test--skip-unless-installed projectile)
  (dolist (order '((projectile scooter-project) (scooter-project projectile)))
    (let ((res (scooter-test--fresh-emacs
                `(mapc #'require ',order)
                '(princ (keymap-lookup projectile-command-map "S")))))
      (should (equal res '(0 . "scooter-new-from-project"))))))

(ert-deftest scooter-test-list-under-real-evil ()
  ;; Real MELPA evil: the list opens in Emacs state so its keys work.
  (scooter-test--skip-unless-installed evil)
  (scooter-test-with-fake-server url
    (let ((res (scooter-test--fresh-emacs
                '(require 'evil) '(evil-mode 1) '(require 'scooter-list)
                `(setq scooter-servers '((home :url ,url)))
                '(scooter-list 'home)
                '(princ (list evil-state (key-binding "?") (key-binding "g"))))))
      (should (equal res '(0 . "(emacs scooter-list-dispatch scooter-list-refresh)"))))))

;;; Tramp

(require 'scooter-tramp)

(ert-deftest scooter-test-tramp-file-name-prefers-a-unique-slug ()
  (cl-letf (((symbol-function 'scooter--title-of) (lambda (_s id) (if (equal id "old") "dup" "fix")))
            ((symbol-function 'scooter-tramp-resolve) (lambda (_s slug) (if (equal slug "dup") "new" "c1"))))
    (should (equal (scooter-tramp-file-name 'home "c1") "/scooter:fix@home:/workspace/"))
    (should (equal (scooter-tramp-file-name 'home "old" "/tmp/") "/scooter:old@home:/tmp/"))))

(ert-deftest scooter-test-tramp-resolves-slugs-and-id-prefixes ()
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url))))
      (should (equal (scooter-tramp-resolve 'home "fix-login") "c1"))
      (should (equal (scooter-tramp-resolve 'home "0123") "0123456789"))
      (should-error (scooter-tramp-resolve 'home "nope") :type 'user-error)
      (should (equal (scooter-tramp-completions "") '(("fix-login" "home") ("01234567" "home")))))))

(ert-deftest scooter-test-tramp-writes-a-private-spec ()
  (scooter-test-with-fake-server url
    (let* ((scooter-servers `((home :url ,url)))
           (scooter-tramp-directory (file-name-as-directory (make-temp-file "scooter-tramp" t)))
           (file (scooter-tramp--file "fix-login.home.json")))
      (unwind-protect
          (progn
            (scooter-tramp--write-spec "home" "fix-login")
            (should (= (file-modes file) #o600))
            (should (equal (json-read-file file)
                           `((url . ,url) (conversation . "c1") (headers)))))
        (delete-directory scooter-tramp-directory t)))))

(ert-deftest scooter-test-tramp-login-args-survive-the-shell ()
  ;; Tramp joins the args with spaces and hands them to a shell.
  (cl-letf (((symbol-function 'scooter-install-program) #'identity))
    (let* ((scooter-tramp-directory "/tmp/a dir/")
           (scooter-acp-command '("/opt/my scooter" "acp"))
           (words (split-string-shell-command
                   (string-join (flatten-tree (scooter-tramp-login-args)) " ")))
           (proxy (seq-find (lambda (w) (string-prefix-p "ProxyCommand=" w)) words)))
      ;; ssh runs the ProxyCommand through a second shell.
      (should (equal (split-string-shell-command (string-remove-prefix "ProxyCommand=" proxy))
                     '("/opt/my scooter" "tunnel" "--spec-file" "/tmp/a dir/%u.%h.json")))
      (should (member "/tmp/a dir/id_ed25519" words))
      (should (equal (last words) '("%h"))))))

(ert-deftest scooter-test-shell-find-file-starts-in-the-sandbox ()
  (let ((scooter-servers '((home :url "https://s.example") (me :url "https://m.example" :self t)))
        (calls 0))
    (cl-letf (((symbol-function 'scooter-tramp-file-name)
               (lambda (server id) (cl-incf calls) (format "/scooter:%s@%s:/workspace/" id server))))
      (with-temp-buffer
        (setq-local agent-shell--state '((:agent-config (:identifier . scooter-home))
                                         (:session (:id . "abc"))))
        (scooter-agent-shell--enable-files)
        (should scooter-agent-shell-files-mode)
        (should (eq (key-binding [remap find-file]) #'scooter-agent-shell-find-file))
        (should (equal (scooter-agent-shell-directory) "/scooter:abc@home:/workspace/"))
        (scooter-agent-shell-directory)
        (should (= calls 1))
        (cl-letf (((symbol-function 'find-file) #'identity))
          (should (equal (call-interactively #'scooter-find-file) "/scooter:abc@home:/workspace/"))))
      (with-temp-buffer
        (setq-local agent-shell--state '((:agent-config (:identifier . scooter-home))))
        (should-not (scooter-agent-shell-directory)))
      (with-temp-buffer
        (setq-local agent-shell--state '((:agent-config (:identifier . scooter-me))
                                         (:session (:id . "abc"))))
        (should-not (scooter-agent-shell-directory)))
      (with-temp-buffer
        (setq-local agent-shell--state '((:agent-config (:identifier . claude-code))))
        (scooter-agent-shell--enable-files)
        (should-not scooter-agent-shell-files-mode)))))

(defmacro scooter-test--in-shell (&rest body)
  "Run BODY in a Scooter shell for conversation abc on server home."
  (declare (indent 0))
  `(let ((scooter-servers '((home :url "https://s.example"))))
     (cl-letf (((symbol-function 'scooter-tramp-file-name)
                (lambda (server id) (format "/scooter:%s@%s:/workspace/" id server))))
       (with-temp-buffer
         (setq-local agent-shell--state '((:agent-config (:identifier . scooter-home))
                                          (:session (:id . "abc"))))
         (scooter-agent-shell--enable-files)
         ,@body))))

(defun scooter-test--links ()
  "Return this buffer's sandbox links as (TEXT PATH LINE COLUMN)."
  (mapcar (lambda (ov) (cons (buffer-substring-no-properties (overlay-start ov) (overlay-end ov))
                             (overlay-get ov 'scooter-path)))
          (sort (seq-filter (lambda (ov) (overlay-get ov 'scooter-path))
                            (overlays-in (point-min) (point-max)))
                (lambda (a b) (< (overlay-start a) (overlay-start b))))))

(ert-deftest scooter-test-shell-links-sandbox-paths ()
  (scooter-test--in-shell
    ;; Text present when the mode starts, then text streamed in later.
    (insert "See /workspace/foo.mjs:42 and `/workspace/a/b.txt`.\n")
    (scooter-agent-shell-files-mode 1)
    (goto-char (point-max))
    (insert "wrote /workspace/x.go:3:7, /workspace/y.el#L9; not /home/workspace/z or /workspacefoo.\n")
    (insert "cd /workspace\n")
    (should (equal (scooter-test--links)
                   '(("/workspace/foo.mjs:42" "/workspace/foo.mjs" 42 nil)
                     ("/workspace/a/b.txt" "/workspace/a/b.txt" nil nil)
                     ("/workspace/x.go:3:7" "/workspace/x.go" 3 7)
                     ("/workspace/y.el#L9" "/workspace/y.el" 9 nil)
                     ("/workspace" "/workspace" nil nil))))))

(ert-deftest scooter-test-shell-link-grows-as-it-streams ()
  (scooter-test--in-shell
    (scooter-agent-shell-files-mode 1)
    (insert "at /workspace/foo.mjs:4")
    (insert "2 now")
    (should (equal (scooter-test--links) '(("/workspace/foo.mjs:42" "/workspace/foo.mjs" 42 nil))))
    (scooter-agent-shell-files-mode -1)
    (should-not (scooter-test--links))))

(ert-deftest scooter-test-shell-link-opens-the-sandbox-file ()
  (scooter-test--in-shell
    (scooter-agent-shell-files-mode 1)
    (insert "edited /workspace/foo.mjs:42:5 just now")
    (goto-char (point-min))
    (search-forward "foo")
    (should (eq (key-binding (kbd "RET")) #'scooter-agent-shell-open-path-at-point))
    (let (visited)
      (cl-letf (((symbol-function 'agent-shell-markdown-visit-file)
                 (lambda (&rest args) (setq visited args))))
        (scooter-agent-shell-open-path-at-point))
      (should (equal visited '(:file "/scooter:abc@home:/workspace/foo.mjs" :line-start 42 :column 5))))
    (goto-char (point-min))
    (should-error (scooter-agent-shell-open-path-at-point) :type 'user-error)))

(ert-deftest scooter-test-shell-file-keys ()
  (scooter-test--in-shell
    (should (eq (key-binding (kbd "C-c C-f")) #'scooter-agent-shell-find-file))
    (should (eq (key-binding (kbd "C-c C-j")) #'scooter-agent-shell-dired))
    (cl-letf (((symbol-function 'dired) #'identity))
      (should (equal (call-interactively #'scooter-agent-shell-dired) "/scooter:abc@home:/workspace/")))
    ;; The keymap is the user's to rebind.
    (keymap-set scooter-agent-shell-files-mode-map "C-c d" #'scooter-agent-shell-dired)
    (unwind-protect
        (should (eq (key-binding (kbd "C-c d")) #'scooter-agent-shell-dired))
      (keymap-unset scooter-agent-shell-files-mode-map "C-c d" t)))
  (with-temp-buffer
    (setq-local agent-shell--state '((:agent-config (:identifier . scooter-home))))
    (let ((scooter-servers '((home :url "https://s.example"))))
      (should-error (scooter-agent-shell-dired) :type 'user-error))))

(ert-deftest scooter-test-shell-renamed-after-title ()
  (let ((scooter-servers '((home :url "https://s.example")))
        (title nil))
    (cl-letf (((symbol-function 'scooter-request)
               (lambda (_server _method path)
                 (should (equal path "/conversations/abcdef123456"))
                 `((id . "abcdef123456") (title . ,title))))
              ((symbol-function 'agent-shell--project-name) (lambda () "proj"))
              ((symbol-function 'agent-shell--format-buffer-name)
               (lambda (name project) (format "%s Agent @ %s" name project))))
      (with-temp-buffer
        (rename-buffer "Scooter abcdef12@home Agent @ proj" t)
        (setq-local agent-shell--state
                    '((:agent-config (:identifier . scooter-home) (:buffer-name . "Scooter abcdef12@home"))
                      (:session (:id . "abcdef123456"))))
        (scooter-agent-shell-retitle)
        (should (equal (buffer-name) "Scooter abcdef12@home Agent @ proj"))
        (setq title "Fix the Login redirect")
        (scooter-agent-shell-retitle)
        (should (equal (buffer-name) "Scooter fix-the-login-redirect@home Agent @ proj"))
        (should (equal (map-nested-elt agent-shell--state '(:agent-config :buffer-name))
                       "Scooter fix-the-login-redirect@home"))
        (rename-buffer "mine" t)
        (setq title "Something else")
        (scooter-agent-shell-retitle)
        (should (equal (buffer-name) "mine"))))))

(provide 'scooter-test)
;;; scooter-test.el ends here

;;;; Conversation commands

(defmacro scooter-test-with-requests (replies &rest body)
  "Run BODY with `scooter-request' answering from REPLIES, an alist of
\"METHOD PATH\" to reply; bind `calls' to the requests made, oldest first."
  (declare (indent 1))
  `(let ((calls nil))
     (cl-letf (((symbol-function 'scooter-request)
                (lambda (_server method path &optional body)
                  (setq calls (append calls (list (list method path body))))
                  (cdr (assoc (concat method " " path) ,replies)))))
       ,@body)))

(ert-deftest scooter-test-sandbox-actions ()
  (require 'scooter-conversation)
  (let ((conv '((id . "c1") (title . "Fix") (status . "running") (visibility . "private")))
        (sizes '((sizes (small . t) (large . t)) (default . "small"))))
    (should (equal (scooter-conversation--actions conv sizes)
                   '("resize" "suspend" "restart" "compact" "rename" "star" "make shared" "browse" "files")))
    (should (equal (scooter-conversation--describe conv '((resources (limits (cpu . "2") (memory . "4Gi")))) '((ready . t)))
                   "Fix: running (ready), private, 2 CPU, 4Gi"))
    (scooter-test-with-requests nil
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "large"))
                ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
        (scooter-conversation--run 'home "c1" "resize" conv sizes)
        (scooter-conversation--run 'home "c1" "unstar" conv sizes)
        (scooter-conversation--run 'home "c1" "make shared" conv sizes))
      (should (equal calls '(("PATCH" "/conversations/c1/size" ((size . "large")))
                             ("PATCH" "/conversations/c1/starred" ((starred . :json-false)))
                             ("PATCH" "/conversations/c1/visibility" ((visibility . "shared") (confirm . t)))))))))

(ert-deftest scooter-test-sandbox-refuses-while-a-run-goes ()
  (require 'scooter-conversation)
  (scooter-test-with-requests nil
    (dolist (action '("suspend" "restart" "compact"))
      (should-error (scooter-conversation--run 'home "c1" action '((runStartedAt . 5)) nil) :type 'user-error))
    (should-not calls)))

(ert-deftest scooter-test-web-services-start-with-absolute-urls ()
  (require 'scooter-conversation)
  (let ((scooter-servers '((home :url "https://s.example"))))
    (scooter-test-with-requests
        '(("GET /conversations/c1/web-services?refresh=1"
           (services ((name . "app") (displayName . "App") (running . :false) (url . "/s/c1/app/")))))
      (cl-letf (((symbol-function 'completing-read) (lambda (_p table &rest _) (caar table)))
                ((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?s "start"))))
        (should (equal (alist-get 'url (car (scooter-conversation--services 'home "c1")))
                       "https://s.example/s/c1/app/"))
        (scooter-web-services 'home "c1"))
      (should (equal (car (last calls)) '("POST" "/conversations/c1/web-services/app/start" nil))))))

(ert-deftest scooter-test-links-copy ()
  (require 'scooter-conversation)
  (scooter-test-with-requests
      '(("GET /conversations/c1/links"
         (links ((source . "github") (resourceType . "pull_request") (url . "https://gh/pr/1"))
                ((source . "slack") (title . "no url")))))
    (let ((kill-ring nil)
          (scooter-link-icons nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p table &rest _)
                   (should (equal (mapcar #'car table) '("GitHub (gh) PR")))
                   (caar table))))
        (scooter-links 'home "c1" t))
      (should (equal (car kill-ring) "https://gh/pr/1")))))

(ert-deftest scooter-test-links-completion-shows-states ()
  (require 'scooter-conversation)
  (scooter-test-with-requests
      `(("GET /conversations/c1/links" (links ,(scooter-test--pr "merged"))))
    (let ((kill-ring nil) (scooter-link-icons nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p table &rest _)
                   (should (equal (mapcar #'car table) '("Merged: GitHub PR #12: Fix login")))
                   (should (eq (get-text-property 0 'font-lock-face (caar table)) 'scooter-link-merged))
                   (caar table))))
        (scooter-links 'home "c1" t))
      (should (equal (car kill-ring) "https://github.com/o/r/pull/12")))))

(ert-deftest scooter-test-links-offers-every-kind ()
  (require 'scooter-conversation)
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url)))
          (scooter-link-icons nil)
          (offered nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p table &rest _)
                   (setq offered (mapcar #'car table))
                   "Confluence page: Runbook"))
                ((symbol-function 'browse-url) (lambda (u &rest _) (push u offered))))
        (scooter-links 'home "c1"))
      (should (equal (car offered) "https://x.atlassian.net/wiki/spaces/S/pages/9"))
      (should (equal (cdr offered)
                     (append (mapcar #'cadr scooter-test--link-kinds) '("Jenkins build run")))))))

(ert-deftest scooter-test-conversation-target-in-the-list ()
  (require 'scooter-conversation)
  (cl-letf (((symbol-function 'scooter-agent-shell-conversation) #'ignore)
            ((symbol-function 'scooter-list--at-point) (lambda () '(home (id . "c9")))))
    (with-temp-buffer
      (scooter-list-mode)
      (should (equal (scooter-conversation-target) '(home "c9"))))))

;;;; Browser sign-in through the Firefox profile

(defun scooter-test--add-cookie (db host name value)
  "Insert cookie NAME=VALUE for HOST into the moz_cookies DB."
  (sqlite-execute db "INSERT OR REPLACE INTO moz_cookies
 (originAttributes, name, value, host, path, expiry, lastAccessed, creationTime, isSecure, isHttpOnly)
 VALUES ('', ?, ?, ?, '/', 4102444800, 1, 1, 1, 1)"
                  (list name value host)))

(defmacro scooter-test-with-firefox (db-var &rest body)
  "Run BODY in a fake Firefox profile; DB-VAR is its open cookies.sqlite.
`scooter-auth-browsers' holds just this Firefox, as `firefox'; `root'
and `profile' name the directories.  The database stays open in WAL
mode, as a running Firefox keeps it, so fresh rows live in
cookies.sqlite-wal until a checkpoint."
  (declare (indent 1))
  `(let* ((root (make-temp-file "scooter-firefox" t))
          (profile (expand-file-name "abc123.default-release" root))
          (scooter-auth-browsers `((firefox :jar mozilla :directories (,root)
                                            :program browse-url-firefox-program)))
          (scooter-auth-browser-profile nil)
          (,db-var nil))
     (unwind-protect
         (progn
           (make-directory profile)
           (with-temp-file (expand-file-name "profiles.ini" root)
             (insert "[Profile1]\nName=old\nIsRelative=1\nPath=zzz.old\nDefault=1\n\n"
                     "[Profile0]\nName=default-release\nIsRelative=1\nPath=abc123.default-release\n\n"
                     "[Install4F96D1932A9F858E]\nDefault=abc123.default-release\nLocked=1\n"))
           (setq ,db-var (sqlite-open (expand-file-name "cookies.sqlite" profile)))
           (sqlite-pragma ,db-var "journal_mode=WAL")
           (sqlite-execute ,db-var "CREATE TABLE moz_cookies (id INTEGER PRIMARY KEY,
 originAttributes TEXT NOT NULL DEFAULT '', name TEXT, value TEXT, host TEXT, path TEXT,
 expiry INTEGER, lastAccessed INTEGER, creationTime INTEGER, isSecure INTEGER, isHttpOnly INTEGER,
 inBrowserElement INTEGER DEFAULT 0, sameSite INTEGER DEFAULT 0, rawSameSite INTEGER DEFAULT 0,
 schemeMap INTEGER DEFAULT 0, isPartitionedAttributeSet INTEGER DEFAULT 0,
 CONSTRAINT moz_uniqueid UNIQUE (name, host, path, originAttributes))")
           ,@body)
       (when ,db-var (sqlite-close ,db-var))
       (delete-directory root t))))

(defun scooter-test--firefox-jar (profile)
  "PROFILE's cookies.sqlite."
  (expand-file-name "cookies.sqlite" profile))

(ert-deftest scooter-test-firefox-default-profile ()
  (scooter-test-with-firefox _db
    ;; The [Install…] default wins over a Profile's Default=1.
    (should (equal (scooter-auth--mozilla-default-profile (list root))
                   (expand-file-name "abc123.default-release" root)))
    (with-temp-file (expand-file-name "profiles.ini" root)
      (insert "[Profile0]\nIsRelative=1\nPath=one\n\n[Profile1]\nIsRelative=0\nPath=/abs/two\nDefault=1\n"))
    (should (equal (scooter-auth--mozilla-default-profile (list root)) "/abs/two"))
    (should-not (scooter-auth--mozilla-default-profile (list (expand-file-name "missing" root))))))

(ert-deftest scooter-test-firefox-cookies-match-host-and-parents ()
  (scooter-test-with-firefox db
    (scooter-test--add-cookie db "other.example" "_oauth2_proxy" "other")
    (scooter-test--add-cookie db "xs.example" "_oauth2_proxy" "lookalike")
    (scooter-test--add-cookie db ".example" "_oauth2_proxy" "parent")
    (scooter-test--add-cookie db "s.example" "theme" "dark")
    (scooter-test--add-cookie db "s.example" "_oauth2_proxy" "exact")
    ;; Still in the WAL: only a copy that brings the -wal along sees them.
    (should (file-exists-p (expand-file-name "abc123.default-release/cookies.sqlite-wal" root)))
    (should (equal (scooter-auth--mozilla-cookies (scooter-test--firefox-jar profile) "s.example")
                   '("exact" "parent")))
    (should (equal (scooter-auth--mozilla-cookies (scooter-test--firefox-jar profile) "a.s.example")
                   '("parent")))
    (should-not (scooter-auth--mozilla-cookies (scooter-test--firefox-jar profile) "example.org"))))

(ert-deftest scooter-test-firefox-cookies-join-split-ones ()
  (scooter-test-with-firefox db
    ;; Inserted out of order; joined by index.
    (scooter-test--add-cookie db "s.example" "_oauth2_proxy_1" "b")
    (scooter-test--add-cookie db "s.example" "_oauth2_proxy_0" "a")
    (scooter-test--add-cookie db "s.example" "_oauth2_proxy_2" "c")
    (should (equal (scooter-auth--mozilla-cookies (scooter-test--firefox-jar profile) "s.example") '("abc")))
    ;; A whole cookie beside split parts wins.
    (scooter-test--add-cookie db "s.example" "_oauth2_proxy" "whole")
    (should (equal (scooter-auth--mozilla-cookies (scooter-test--firefox-jar profile) "s.example") '("whole")))))

(ert-deftest scooter-test-firefox-cookies-by-name ()
  ;; A --cookie-name server: only cookies of that name count, split ones
  ;; included; the default name's cookie belongs to some other server.
  (scooter-test-with-firefox db
    (scooter-test--add-cookie db "s.example" "_oauth2_proxy" "default")
    (scooter-test--add-cookie db "s.example" "__Host-scooter_oauth2" "whole")
    (scooter-test--add-cookie db ".example" "__Host-scooter_oauth2_1" "b")
    (scooter-test--add-cookie db ".example" "__Host-scooter_oauth2_0" "a")
    (should (equal (scooter-auth--mozilla-cookies (scooter-test--firefox-jar profile) "s.example"
                                                  "__Host-scooter_oauth2")
                   '("whole" "ab")))
    (should (equal (scooter-auth--mozilla-cookies (scooter-test--firefox-jar profile) "s.example")
                   '("default")))))

(ert-deftest scooter-test-firefox-profiles-default-first-then-the-rest ()
  (scooter-test-with-firefox _db
    (let ((other (expand-file-name "zzz.old" root))
          (stray (expand-file-name "stray" root))
          (firefox (car scooter-auth-browsers)))
      (make-directory other)
      (make-directory stray)
      (with-temp-file (expand-file-name "cookies.sqlite" other))
      (with-temp-file (expand-file-name "cookies.sqlite" stray))
      ;; Not profiles: no cookies.sqlite, or not in profiles.ini at all.
      (make-directory (expand-file-name "Crash Reports" root))
      (should (equal (scooter-auth--browser-profiles firefox)
                     (list (expand-file-name "abc123.default-release" root) other stray)))
      (let ((scooter-auth-browser-profile other))
        (should (equal (scooter-auth--browser-profiles firefox) (list other))))
      (let ((scooter-auth-browser-profile (expand-file-name "Crash Reports" root)))
        (should-not (scooter-auth--browser-profiles firefox))))))

;;;; Chromium's jar

(defconst scooter-test--chromium-schema
  "CREATE TABLE cookies (creation_utc INTEGER NOT NULL, host_key TEXT NOT NULL,
 top_frame_site_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL,
 encrypted_value BLOB NOT NULL, path TEXT NOT NULL, expires_utc INTEGER NOT NULL,
 is_secure INTEGER NOT NULL, is_httponly INTEGER NOT NULL, last_access_utc INTEGER NOT NULL,
 has_expires INTEGER NOT NULL, is_persistent INTEGER NOT NULL, priority INTEGER NOT NULL,
 samesite INTEGER NOT NULL, source_scheme INTEGER NOT NULL, source_port INTEGER NOT NULL,
 last_update_utc INTEGER NOT NULL, source_type INTEGER NOT NULL,
 has_cross_site_ancestor INTEGER NOT NULL)"
  "Chromium 156's cookies table.")

(defun scooter-test--unhex (hex)
  "The bytes HEX spells, as a unibyte string."
  (apply #'unibyte-string
         (mapcar (lambda (i) (string-to-number (substring hex i (+ i 2)) 16))
                 (number-sequence 0 (- (length hex) 2) 2))))

(defun scooter-test--hex (bytes)
  "BYTES as hex."
  (mapconcat (lambda (b) (format "%02x" b)) bytes ""))

(defconst scooter-test--chromium-blob
  (scooter-test--unhex
   "7631302BB01EEBE40CCFF8B9D3B700273158B01EEE6BEDEECAB4DE6DBA0816A56B00385BC1E91200EA0A6319B9346027DAAE06")
  "What Chromium 156 (schema 24, basic password store) wrote for a cookie
on 127.0.0.1 whose value is \"part-a\".")

(defun scooter-test--chromium-encrypt (host value &optional version password)
  "Encrypt VALUE for HOST as a schema-24 Chromium would, VERSION v10 by default."
  (let* ((key (scooter-auth--chromium-key (or password "peanuts")))
         (text (concat (secure-hash 'sha256 host nil nil t) (encode-coding-string value 'utf-8)))
         (pad (- 16 (% (length text) 16))))
    (concat (or version "v10")
            (car (gnutls-symmetric-encrypt 'AES-128-CBC key (make-string 16 ?\s)
                                           (concat text (make-string pad pad)))))))

(defmacro scooter-test-with-chromium (db-var &rest body)
  "Run BODY in a fake Chromium user data directory, `root'.
DB-VAR is the Default profile's open Network/Cookies; `profile' is that
profile.  `scooter-auth-browsers' holds just this Chromium."
  (declare (indent 1))
  `(let* ((root (make-temp-file "scooter-chromium" t))
          (profile (expand-file-name "Default" root))
          (scooter-auth-browsers `((chromium :jar chromium :directories (,root)
                                             :program "chromium" :secret "Chromium Safe Storage")))
          (scooter-auth-browser-profile nil)
          (scooter-auth--safe-storage nil)
          (,db-var nil))
     (unwind-protect
         (progn
           (make-directory (expand-file-name "Network" profile) t)
           (with-temp-file (expand-file-name "Local State" root)
             (insert "{\"profile\":{\"info_cache\":{\"Default\":{\"active_time\":1.0,\"name\":\"Me\"}},"
                     "\"last_used\":\"Default\"}}"))
           (setq ,db-var (sqlite-open (expand-file-name "Network/Cookies" profile)))
           (sqlite-execute ,db-var "CREATE TABLE meta (key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR)")
           (sqlite-execute ,db-var "INSERT INTO meta VALUES ('version', '24')")
           (sqlite-execute ,db-var scooter-test--chromium-schema)
           ,@body)
       (when ,db-var (sqlite-close ,db-var))
       (delete-directory root t))))

(defun scooter-test--add-chromium-cookie (db host name value &optional plain version)
  "Insert NAME=VALUE for HOST into the Chromium DB, encrypted (as VERSION) unless PLAIN."
  (sqlite-execute
   db (format "INSERT INTO cookies (creation_utc, host_key, top_frame_site_key, name, value,
 encrypted_value, path, expires_utc, is_secure, is_httponly, last_access_utc, has_expires,
 is_persistent, priority, samesite, source_scheme, source_port, last_update_utc, source_type,
 has_cross_site_ancestor) VALUES (1, ?, '', ?, ?, X'%s', '/', 99999999999999999, 1, 1, 1, 1, 1, 1, 0, 2, 443, 1, 0, 0)"
              (if plain "" (scooter-test--hex (scooter-test--chromium-encrypt host value version))))
   (list host name (if plain value ""))))

(defun scooter-test--chromium-jar (profile)
  "PROFILE's cookie database."
  (expand-file-name "Network/Cookies" profile))

(ert-deftest scooter-test-chromium-decrypts-what-chromium-wrote ()
  (let ((blob scooter-test--chromium-blob))
    (should (equal (scooter-auth--chromium-decrypt blob "127.0.0.1" 24 nil) "part-a"))
    ;; Schema 24 binds the value to its host: another host's hash doesn't match.
    (should-not (scooter-auth--chromium-decrypt blob "evil.example" 24 nil))
    ;; Our encryption round-trips the same way.
    (should (equal (scooter-auth--chromium-decrypt (scooter-test--chromium-encrypt "s.example" "héllo")
                                                   "s.example" 24 nil)
                   "héllo"))
    ;; Keyring-encrypted: readable through the browser's Safe Storage item only.
    (let ((v11 (concat "v11" (substring blob 3)))
          (scooter-auth--safe-storage nil))
      (cl-letf (((symbol-function 'scooter-auth--safe-storage-password)
                 (lambda (label) (and (equal label "Chromium Safe Storage") "peanuts"))))
        (should (equal (scooter-auth--chromium-decrypt v11 "127.0.0.1" 24 "Chromium Safe Storage")
                       "part-a"))
        (should-not (scooter-auth--chromium-decrypt v11 "127.0.0.1" 24 "Brave Safe Storage"))))
    ;; Not a blob at all.
    (should-not (scooter-auth--chromium-decrypt "" "127.0.0.1" 24 nil))
    (should-not (scooter-auth--chromium-decrypt "v10abc" "127.0.0.1" 24 nil))))

(ert-deftest scooter-test-chromium-cookies-by-host-and-name ()
  (scooter-test-with-chromium db
    (scooter-test--add-chromium-cookie db "s.example" "_oauth2_proxy" "exact")
    (scooter-test--add-chromium-cookie db ".example" "_oauth2_proxy" "parent")
    (scooter-test--add-chromium-cookie db "xs.example" "_oauth2_proxy" "lookalike")
    (scooter-test--add-chromium-cookie db "s.example" "__Host-x" "whole")
    (scooter-test--add-chromium-cookie db "s.example" "__Host-y_1" "b")
    (scooter-test--add-chromium-cookie db "s.example" "__Host-y_0" "a")
    (scooter-test--add-chromium-cookie db "s.example" "plain" "clear" t)
    (scooter-test--add-chromium-cookie db "s.example" "__Host-z" "keyring" nil "v11")
    (let ((jar (scooter-test--chromium-jar profile)))
      (should (equal (scooter-auth--chromium-cookies jar "s.example") '("exact" "parent")))
      (should (equal (scooter-auth--chromium-cookies jar "s.example" "__Host-x") '("whole")))
      (should (equal (scooter-auth--chromium-cookies jar "s.example" "__Host-y") '("ab")))
      (should (equal (scooter-auth--chromium-cookies jar "s.example" "plain") '("clear")))
      (should-not (scooter-auth--chromium-cookies jar "example.org"))
      ;; v11 without the keyring: counted, not returned; with it, read.
      (setq scooter-auth--undecryptable 0)
      (cl-letf (((symbol-function 'scooter-auth--safe-storage-password) #'ignore))
        (should-not (scooter-auth--chromium-cookies jar "s.example" "__Host-z" "Chromium Safe Storage"))
        (should (= scooter-auth--undecryptable 1)))
      (cl-letf (((symbol-function 'scooter-auth--safe-storage-password)
                 (lambda (label) (and (equal label "Chromium Safe Storage") "peanuts"))))
        (should (equal (scooter-auth--chromium-cookies jar "s.example" "__Host-z" "Chromium Safe Storage")
                       '("keyring")))))))

(ert-deftest scooter-test-chromium-profiles-last-used-first ()
  (scooter-test-with-chromium _db
    (let ((chromium (car scooter-auth-browsers))
          (p1 (expand-file-name "Profile 1" root))
          (stray (expand-file-name "Guest" root))
          (state (expand-file-name "Local State" root)))
      (make-directory (expand-file-name "Network" p1) t)
      (with-temp-file (expand-file-name "Network/Cookies" p1))
      (make-directory stray)
      (with-temp-file (expand-file-name "Cookies" stray))
      ;; No jar: not a profile.
      (make-directory (expand-file-name "Crashpad" root))
      (with-temp-file state
        (insert "{\"profile\":{\"info_cache\":{\"Default\":{\"active_time\":1.0},"
                "\"Profile 1\":{\"active_time\":5.0}},\"last_used\":\"Default\"}}"))
      (should (equal (scooter-auth--browser-profiles chromium) (list profile p1 stray)))
      ;; Without last_used, the most recently active profile leads.
      (with-temp-file state
        (insert "{\"profile\":{\"info_cache\":{\"Default\":{\"active_time\":1.0},"
                "\"Profile 1\":{\"active_time\":5.0}}}}"))
      (should (equal (scooter-auth--browser-profiles chromium) (list p1 profile stray)))
      ;; No Local State at all: whatever holds a jar.
      (delete-file state)
      (should (equal (sort (scooter-auth--browser-profiles chromium) #'string<)
                     (sort (list profile p1 stray) #'string<)))
      (let ((scooter-auth-browser-profile p1))
        (should (equal (scooter-auth--browser-profiles chromium) (list p1)))))))

;;;; Signing in through a browser

(ert-deftest scooter-test-browser-login-reads-the-named-cookie ()
  ;; Firefox has a good cookie under the default name, but the server's is
  ;; __Host-scooter_oauth2: the sign-in waits for that one and sends it.
  (scooter-test-with-fake-server url
    (scooter-test-with-firefox db
      (let ((scooter-servers `((home :url ,url :auth (cookie :browser firefox
                                                             :cookie-name "__Host-scooter_oauth2"))))
            (scooter-auth--cache (make-hash-table :test #'eq))
            (scooter-auth-browser-poll-interval 0.1)
            saved opened)
        (scooter-test--add-cookie db "127.0.0.1" "_oauth2_proxy" "good")
        (scooter-test--add-cookie db "127.0.0.1" "__Host-scooter_oauth2" "expired")
        (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                  ((symbol-function 'scooter-auth--save-secret)
                   (lambda (_host user secret) (push (cons user secret) saved)))
                  ((symbol-function 'read-passwd) (lambda (&rest _) (error "Asked to paste")))
                  ((symbol-function 'scooter-auth--browse)
                   (lambda (_browsers u)
                     (push u opened)
                     (run-at-time 0.3 nil (lambda () (scooter-test--add-cookie
                                                      db "127.0.0.1" "__Host-scooter_oauth2" "good"))))))
          (should (equal (scooter-auth-headers 'home t)
                         '(("Cookie" . "__Host-scooter_oauth2=good"))))
          (should (equal opened (list (concat url "/oauth2/start?rd=%2F"))))
          (should (equal saved '(("__Host-scooter_oauth2" . "good")))))))))

(ert-deftest scooter-test-browser-login-reuses-the-firefox-session ()
  (scooter-test-with-fake-server url
    (scooter-test-with-firefox db
      (let ((scooter-servers `((home :url ,url :auth (cookie :browser firefox))))
            (scooter-auth--cache (make-hash-table :test #'eq))
            saved opened)
        (scooter-test--add-cookie db "127.0.0.1" "_oauth2_proxy" "good")
        (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                  ((symbol-function 'scooter-auth--save-secret)
                   (lambda (_host user secret) (push (cons user secret) saved)))
                  ((symbol-function 'scooter-auth--browse) (lambda (_b u) (push u opened)))
                  ((symbol-function 'read-passwd) (lambda (&rest _) (error "Asked to paste"))))
          (should (equal (scooter-auth-headers 'home) '(("Cookie" . "_oauth2_proxy=good"))))
          (should-not opened)
          (should (equal saved '(("_oauth2_proxy" . "good")))))))))

(ert-deftest scooter-test-browser-login-opens-the-sign-in-page-and-polls ()
  (scooter-test-with-fake-server url
    (scooter-test-with-firefox db
      (let ((scooter-servers `((home :url ,url :auth (cookie :browser firefox))))
            (scooter-auth--cache (make-hash-table :test #'eq))
            (scooter-auth-browser-poll-interval 0.1)
            opened nested)
        (scooter-test--add-cookie db "127.0.0.1" "_oauth2_proxy" "expired")
        (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                  ((symbol-function 'scooter-auth--save-secret) #'ignore)
                  ((symbol-function 'read-passwd) (lambda (&rest _) (error "Asked to paste")))
                  ((symbol-function 'scooter-auth--browse)
                   (lambda (_browsers u)
                     (push u opened)
                     ;; The user signs in a little later.
                     (run-at-time 0.3 nil (lambda () (scooter-test--add-cookie
                                                      db "127.0.0.1" "_oauth2_proxy" "good")))
                     ;; Another shell's bridge asks meanwhile: told to wait.
                     (run-at-time 0.1 nil (lambda () (push (scooter-auth-headers-json "home" t) nested))))))
          (should (equal (scooter-auth-headers 'home t) '(("Cookie" . "_oauth2_proxy=good"))))
          (should (equal opened (list (concat url "/oauth2/start?rd=%2F"))))
          (should (equal nested '("null")))
          (should-not (scooter-auth--get 'home :signing-in))
          (should (equal (scooter-auth-headers-json "home") "{\"Cookie\":\"_oauth2_proxy=good\"}")))))))

(ert-deftest scooter-test-browser-login-times-out ()
  (scooter-test-with-fake-server url
    (scooter-test-with-firefox _db
      (let ((scooter-servers `((home :url ,url :auth (cookie :browser firefox))))
            (scooter-auth--cache (make-hash-table :test #'eq))
            (scooter-auth-login-timeout 1)
            (scooter-auth-browser-poll-interval 0.1))
        (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                  ((symbol-function 'scooter-auth--browse) #'ignore))
          (should (string-match-p "not finished"
                                  (cadr (should-error (scooter-auth-headers 'home t) :type 'user-error))))
          (should-not (scooter-auth--get 'home :signing-in))
          (scooter-auth--forget-failures))))))

(ert-deftest scooter-test-failed-sign-in-waits-once-per-command ()
  ;; One command fetching twice (boards, then user skills) gets one wait;
  ;; the next command tries again.  Background work never waits.
  (scooter-test-with-fake-server url
    (scooter-test-with-firefox _db
      (let ((scooter-servers `((home :url ,url :auth (cookie :browser firefox))))
            (scooter-auth--cache (make-hash-table :test #'eq))
            (scooter-auth-login-timeout 0.3)
            (scooter-auth-browser-poll-interval 0.1)
            (opened 0))
        (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                  ((symbol-function 'scooter-auth--browse) (lambda (&rest _) (cl-incf opened))))
          (unwind-protect
              (progn
                (should (string-match-p "not finished"
                                        (cadr (should-error (scooter-auth-headers 'home) :type 'user-error))))
                (should (string-match-p "not finished.*tries again"
                                        (cadr (should-error (scooter-auth-headers 'home) :type 'user-error))))
                (should (= opened 1))
                (let ((scooter-auth-quiet t))
                  (should-error (scooter-auth-headers 'home) :type 'scooter-auth-needed))
                (should (= opened 1))
                ;; The next command starts afresh.
                (run-hooks 'pre-command-hook)
                (should-not (memq #'scooter-auth--forget-failures pre-command-hook))
                (should-error (scooter-auth-headers 'home) :type 'user-error)
                (should (= opened 2))
                ;; C-g during the wait counts the same way.
                (run-hooks 'pre-command-hook)
                (cl-letf (((symbol-function 'accept-process-output)
                           (lambda (&rest _) (signal 'quit nil))))
                  ;; `should-error' handles `error' only; `quit' isn't one.
                  (should (eq (condition-case nil (progn (scooter-auth-headers 'home) 'returned)
                                (quit 'quit))
                              'quit)))
                (should (= opened 3))
                (should (equal (scooter-auth--get 'home :sign-in-failed) "sign-in cancelled"))
                (should-not (scooter-auth--get 'home :signing-in))
                (should (string-match-p "cancelled"
                                        (cadr (should-error (scooter-auth-headers 'home) :type 'user-error))))
                (should (= opened 3))
                ;; The explicit command always tries.
                (cl-letf (((symbol-function 'scooter-current-server) (lambda (&rest _) 'home)))
                  (should-error (call-interactively #'scooter-auth-browser-login) :type 'user-error))
                (should (= opened 4)))
            (scooter-auth--forget-failures)))))))

(ert-deftest scooter-test-quiet-auth-uses-only-what-it-has ()
  ;; A cached or stored cookie serves quietly; nothing else does.
  (let ((scooter-servers '((home :url "https://s.example" :auth cookie)))
        (scooter-auth--cache (make-hash-table :test #'eq))
        (scooter-auth-quiet t))
    (cl-letf (((symbol-function 'scooter-auth--secret) (lambda (&rest _) "stored"))
              ((symbol-function 'read-passwd) (lambda (&rest _) (error "Asked to paste")))
              ((symbol-function 'y-or-n-p) (lambda (&rest _) (error "Asked to browse"))))
      (should (equal (scooter-auth-headers 'home) '(("Cookie" . "_oauth2_proxy=stored"))))
      (should-error (scooter-auth-headers 'home t) :type 'scooter-auth-needed))))

(ert-deftest scooter-test-browser-login-without-firefox-never-asks-to-paste ()
  (let ((scooter-servers '((home :url "https://s.example" :auth (cookie :browser firefox))))
        (scooter-auth--cache (make-hash-table :test #'eq))
        (scooter-auth-browsers '((firefox :jar mozilla :directories ("/nonexistent/firefox"))))
        (scooter-auth-browser-profile nil))
    (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
              ((symbol-function 'scooter-auth--save-secret) #'ignore)
              ((symbol-function 'y-or-n-p) (lambda (&rest _) (error "Asked to open a browser")))
              ((symbol-function 'read-passwd) (lambda (&rest _) (error "Asked to paste"))))
      (should (string-match-p "no Firefox profile"
                              (cadr (should-error (scooter-auth-headers 'home t) :type 'user-error))))
      (should-not (scooter-auth--get 'home :signing-in))
      (let ((scooter-servers '((home :url "https://s.example" :auth (cookie :browser lynx)))))
        (should (string-match-p "unknown :browser lynx"
                                (cadr (should-error (scooter-auth-headers 'home t) :type 'user-error))))))))

(ert-deftest scooter-test-browser-login-finds-the-cookie-in-another-profile ()
  ;; Signed in in a profile other than the default: still no prompt.
  (scooter-test-with-fake-server url
    (scooter-test-with-firefox _db
      (let* ((scooter-servers `((home :url ,url :auth (cookie :browser firefox))))
             (scooter-auth--cache (make-hash-table :test #'eq))
             (other (expand-file-name "zzz.old" root))
             (db2 nil)
             opened)
        (make-directory other)
        (unwind-protect
            (progn
              (setq db2 (sqlite-open (expand-file-name "cookies.sqlite" other)))
              (sqlite-execute db2 "CREATE TABLE moz_cookies (id INTEGER PRIMARY KEY,
 originAttributes TEXT NOT NULL DEFAULT '', name TEXT, value TEXT, host TEXT, path TEXT,
 expiry INTEGER, lastAccessed INTEGER, creationTime INTEGER, isSecure INTEGER, isHttpOnly INTEGER,
 CONSTRAINT moz_uniqueid UNIQUE (name, host, path, originAttributes))")
              (scooter-test--add-cookie db2 "127.0.0.1" "_oauth2_proxy" "good")
              (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                        ((symbol-function 'scooter-auth--save-secret) #'ignore)
                        ((symbol-function 'scooter-auth--browse) (lambda (_b u) (push u opened)))
                        ((symbol-function 'read-passwd) (lambda (&rest _) (error "Asked to paste"))))
                (should (equal (scooter-auth-headers 'home t) '(("Cookie" . "_oauth2_proxy=good"))))
                (should-not opened)))
          (when db2 (sqlite-close db2)))))))

(ert-deftest scooter-test-any-browser-reads-every-jar ()
  ;; :browser t: the sign-in page opens with `browse-url', and whichever
  ;; browser gets the session serves, Chromium here while Firefox's is stale.
  (scooter-test-with-fake-server url
    (scooter-test-with-firefox fdb
      (let ((firefox (car scooter-auth-browsers)))
        (scooter-test-with-chromium cdb
          (let ((scooter-auth-browsers (cons firefox scooter-auth-browsers))
                (scooter-servers `((home :url ,url :auth (cookie :browser t))))
                (scooter-auth--cache (make-hash-table :test #'eq))
                (scooter-auth-browser-poll-interval 0.1)
                opened)
            (scooter-test--add-cookie fdb "127.0.0.1" "_oauth2_proxy" "expired")
            (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore)
                      ((symbol-function 'scooter-auth--save-secret) #'ignore)
                      ((symbol-function 'read-passwd) (lambda (&rest _) (error "Asked to paste")))
                      ((symbol-function 'browse-url-generic) (lambda (&rest _) (push 'generic opened)))
                      ((symbol-function 'browse-url)
                       (lambda (u &rest _)
                         (push u opened)
                         (run-at-time 0.3 nil (lambda () (scooter-test--add-chromium-cookie
                                                          cdb "127.0.0.1" "_oauth2_proxy" "good"))))))
              (should (equal (scooter-auth-headers 'home t) '(("Cookie" . "_oauth2_proxy=good"))))
              (should (equal opened (list (concat url "/oauth2/start?rd=%2F"))))
              ;; Firefox alone: Chromium's session doesn't count, and the
              ;; page opens in Firefox itself.
              (let ((scooter-servers `((home :url ,url :auth (cookie :browser firefox))))
                    (scooter-auth--cache (make-hash-table :test #'eq))
                    (scooter-auth-login-timeout 0.3))
                (setq opened nil)
                (cl-letf (((symbol-function 'executable-find)
                           (lambda (program &rest _) (equal program "firefox"))))
                  (should-error (scooter-auth-headers 'home t) :type 'user-error))
                (should (equal opened '(generic)))
                (scooter-auth--forget-failures))
              ;; Chromium alone, Firefox's cookie meanwhile good: Chromium's wins anyway.
              (let ((scooter-servers `((home :url ,url :auth (cookie :browser chromium))))
                    (scooter-auth--cache (make-hash-table :test #'eq)))
                (setq opened nil)
                (should (equal (scooter-auth-headers 'home t) '(("Cookie" . "_oauth2_proxy=good"))))
                (should-not opened)))))))))


;;;; Roles and the Admin Area

(defmacro scooter-test-as (cookie url-var &rest body)
  "Run BODY signed in to server home on a fake server with COOKIE."
  (declare (indent 2))
  `(scooter-test-with-fake-server ,url-var
     (let ((scooter-servers `((home :url ,,url-var :auth cookie)))
           (scooter-default-server nil)
           (scooter-auth--cache (make-hash-table :test #'eq))
           (scooter-whoami--cache (make-hash-table :test #'eq)))
       (cl-letf (((symbol-function 'scooter-auth--secret) #'ignore))
         (scooter-auth-set-cookie 'home ,cookie)
         ,@body))))

(ert-deftest scooter-test-whoami-label ()
  (let ((scooter-whoami--cache (make-hash-table :test #'eq)))
    (should (equal (scooter-whoami-label 'home) ""))
    (puthash 'home '((id . "u1") (email . "me@x.com") (roles "admin" "reviewers")) scooter-whoami--cache)
    (should (equal (scooter-whoami-label 'home) "  me@x.com · admin, reviewers"))
    (should (scooter-admin-p 'home))
    (puthash 'home '((id . "u2") (roles)) scooter-whoami--cache)
    (should (equal (scooter-whoami-label 'home) "  u2"))
    (should-not (scooter-admin-p 'home))
    (puthash 'home '((id . "anonymous") (anonymous . t) (roles)) scooter-whoami--cache)
    (should (equal (scooter-whoami-label 'home) ""))
    ;; A failed read is remembered, so the dispatch doesn't ask again.
    (puthash 'home 'failed scooter-whoami--cache)
    (should-not (scooter-whoami-cached 'home))))

(ert-deftest scooter-test-list-heading-names-the-user ()
  (scooter-test-with-list (list '((id . "a") (title . "T")))
    (puthash 'home '((email . "me@x.com") (roles "admin")) scooter-whoami--cache)
    (scooter-list-refresh)
    (should (string-match-p "\\`home  https://s.example  me@x.com · admin  1 conversation\n"
                            (buffer-string)))))

(ert-deftest scooter-test-admin-commands-only-for-admins ()
  (scooter-test-as "member" url
    (should (equal (scooter-whoami-roles (scooter-whoami 'home)) '("reviewers")))
    (should-not (scooter-admin-available-p)))
  (scooter-test-as "admin" url
    (should (scooter-admin-available-p))
    (should (equal (scooter-whoami-label 'home) "  root@x.com · admin, reviewers"))))

(ert-deftest scooter-test-admin-refused-for-members ()
  (scooter-test-as "member" url
    (save-window-excursion
      (scooter-admin 'home)
      (unwind-protect
          (should (string-match-p "^  Admins only: you are not in this server's admin role\\.$"
                                  (buffer-string)))
        (kill-buffer "*scooter-admin: home*")))))

(ert-deftest scooter-test-admin-fetch-explains-errors ()
  (cl-letf ((scooter-servers '((home :url "http://127.0.0.1:1" :auth cookie)))
            ((symbol-function 'scooter-whoami) #'ignore)
            ((symbol-function 'scooter-request)
             (lambda (&rest _) (signal 'scooter-http-error (list "GET /roles: 501 {}")))))
    (should (equal (scooter-admin--fetch 'home) "Roles are not configured on this server."))))

(ert-deftest scooter-test-admin-lists-adds-and-removes-members ()
  (scooter-test-as "admin" url
    (save-window-excursion
      (scooter-admin 'home)
      (unwind-protect
          (let ((text (lambda () (buffer-substring-no-properties (point-min) (point-max)))))
            (should (string-match-p "^home  http://127.0.0.1:[0-9]+  root@x.com · admin, reviewers$" (funcall text)))
            (should (string-match-p "^  admin  1 member\n    Sees the Admin Area\\.\n    root@x\\.com +locked, from config$"
                                    (funcall text)))
            (should (string-match-p "^    alice@x\\.com +added by u1 · 2025-12-0[56]$" (funcall text)))
            (should (string-match-p "^    gone: old@x\\.com +added by u1$" (funcall text)))
            ;; Adding from the role heading, with the server's users offered.
            (goto-char (point-min))
            (search-forward "  reviewers")
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt coll &rest _)
                         (should (equal coll '("bob@x.com" "user:u4")))
                         "bob@x.com")))
              (call-interactively #'scooter-admin-add-member))
            (should (string-match-p "^    bob@x\\.com +added by u1" (funcall text)))
            ;; A member from config can't be removed.
            (goto-char (point-min))
            (search-forward "root@x.com")
            (should-error (call-interactively #'scooter-admin-remove-member) :type 'user-error)
            (goto-char (point-min))
            (search-forward "    bob@x.com")
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
              (call-interactively #'scooter-admin-remove-member))
            (should-not (string-match-p "bob@x\\.com" (funcall text)))
            (should (string-match-p "alice@x\\.com" (funcall text))))
        (kill-buffer "*scooter-admin: home*")))))

(ert-deftest scooter-test-mcp-servers-against-fake-server ()
  ;; Through curl: a contrib that's off says so, and a 400 shows mcpservers' detail.
  (require 'scooter-mcp)
  (scooter-test-with-fake-server url
    (let ((scooter-servers `((home :url ,url))))
      (should (equal (scooter-mcp--get 'home "servers") (scooter-mcp-off-message 'home)))
      (should (equal (alist-get 'spec (car (scooter-mcp--get 'home "catalog"))) "mcp-server-fetch"))
      (let ((err (should-error (scooter-mcp-request 'home "POST" "servers" '((kind . "cargo")))
                               :type 'user-error)))
        (should (equal (cadr err) "kind must be one of npm, pypi, nixpkgs"))))))
