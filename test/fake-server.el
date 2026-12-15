;;; fake-server.el --- A tiny Scooter stand-in for tests  -*- lexical-binding: t; -*-

;; Run with emacs --batch -l fake-server.el; prints its port, then serves:
;; /whoami: JSON when the cookie is "good", else a 302 to the login page.
;; /forbidden: Scooter's own JSON 403.
;; /webhooks/agent-api/v1/whoami: JSON for the key sct_good, else a 401.
;; /webhooks/agent-api/v1/conversations[/c1]: the list and c1, for sct_good;
;; PATCH .../c1/title: the 403 a read-only key gets.
;; /contrib-api/apikeys/keys: one key k1 to list and revoke; POST makes the
;; key sct_good.  Each needs the "good" cookie.
;; /contrib-api/mcpservers/catalog: one entry; POST .../servers: a 400 with
;; mcpservers' detail; any other mcpservers route: the 404 of a contrib that's off.
;; /oauth2/auth: oauth2-proxy's check, 202 for the "good" cookie, else 401.
;; The cookie's name doesn't matter: a --cookie-name server is the same fake.
;; /conversations: two conversations, and POST adds an empty one, a
;; one-shot when asked; c1's PR #12 is open, then merged on later reads.
;; POST /conversations/ID/messages ends a one-shot's run: it is deleted.
;; /conversations/events: one upsert.
;; /conversations/c1/links: one link of every kind the server makes.
;; /conversations/c1/{grants,tail,approvals}: see `fake--grants-route'.
;; /models: m2 the default under goose, b1 BYO Claude's, m3 Copilot's; BYO
;; Claude is offline.  PATCH /conversations/ID/model saves the pick, but
;; the conversation "old" answers as a server without that route.
;; /folders, /conversations/ID/folder: Starred, a folder Work holding
;; Sub, and a kanban board Roadmap (/contrib-api/kanban/boards) with a
;; stage Doing, kept in memory as the web UI's routes change them,
;; conversationLifetimeHours too; the member's /whoami has a 30-day default.
;; Cookie "admin" is an admin and "member" is not: /whoami names their
;; roles, and /roles, /users and the role member routes answer the admin
;; (adding and removing members for real) and 403 the member.
;; /version.json: $FAKE_SCOOTER_VERSION (default 1.6.0; empty: none).
;; /contrib-api/{github,github/work,gitlab}/...: linked accounts, see
;; `fake--accounts-route'.
;; /conversations/c1/history: a run waiting on two requests, one answered.
;; POST /conversations/c1/permission/ID: 204 for the open request, else 409.

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'url-util)

(defvar fake--convs
  (list '((id . "c1") (title . "Fix login") (model . "m1") (starred . t) (runStartedAt . 1) (lastActivityAt . 1)
          (links . [((source . "github") (resourceType . "pull_request") (url . "https://github.com/o/r/pull/12")
                     (title . "Fix login") (state . "open"))]))
        '((id . "0123456789") (status . "suspended") (lastReplyAt . 1))))

(defconst fake--links
  ;; As chadac-me/scooter makes them: broker auto-links (pr, mr, the
  ;; Confluence page, Jira on the token path) and webhooks (the rest).
  '(((source . "github") (resourceType . "pr") (url . "https://github.com/o/r/pull/12") (title . "Fix login"))
    ((source . "github") (resourceType . "pull_request") (url . "https://ghe.corp.com/o/r/pull/7") (title . "o/r #7"))
    ((source . "github") (resourceType . "issue") (url . "https://github.com/o/r/issues/3") (title . "Crash"))
    ((source . "gitlab") (resourceType . "mr") (url . "https://gitlab.com/g/p/-/merge_requests/4") (title . "Bump"))
    ((source . "gitlab") (resourceType . "merge_request") (url . "https://gitlab.com/g/p/-/merge_requests/5"))
    ((source . "gitlab") (resourceType . "issue") (url . "https://gitlab.com/g/p/-/issues/6") (title . "Flaky"))
    ((source . "jira") (resourceType . "issue") (url . "https://x.atlassian.net/browse/ABC-1") (title . "ABC-1"))
    ((source . "slack") (resourceType . "thread") (url . "https://x.slack.com/archives/C1/p1") (title . "#ops thread"))
    ((source . "atlassian-confluence") (resourceType . "page") (url . "https://x.atlassian.net/wiki/spaces/S/pages/9") (title . "Runbook"))
    ((source . "jenkins") (resourceType . "build_run") (url . "https://ci.example/job/app/42/"))))

(defvar fake--folders
  (list '((id . "starred") (name . "Starred") (kind . "starred") (locked . t) (position . 0))
        '((id . "f1") (name . "Work") (kind . "user") (position . 1))
        '((id . "f2") (name . "Sub") (kind . "user") (parentId . "f1") (position . 1))
        '((id . "b1") (name . "Roadmap") (kind . "user") (locked . t) (position . 2))
        '((id . "s1") (name . "Doing") (kind . "user") (locked . t) (parentId . "b1") (position . 1))))

(defvar fake--placements '(("c1" . "starred")))

(defvar fake--next 0)

(defvar fake--catalog
  '((default . "m2") (defaultProvider . "goose")
    (available . ["m1" "m2" "m3" "b1"])
    (providers . ((m1 . ["goose"]) (m2 . ["goose" "byoc"]) (m3 . ["copilot"]) (b1 . ["byoc"])))
    (hints . ((m3 . "fast")))))

(defvar fake--model-picks nil "PATCH .../model bodies, newest first.")

(defvar fake--list-reads 0 "How many times /conversations was read.")

(defun fake--json (value)
  "Encode VALUE, an alist or list, as JSON."
  (let ((json-encoding-pretty-print nil)) (json-encode value)))

(defvar fake--added '(("reviewers" "alice@x.com" "u1" 1765000000000))
  "Role members added at run time, as (ROLE MEMBER ADDED-BY ADDED-AT).")

(defun fake--added-to (role)
  "ROLE's added members as /roles shows them."
  (vconcat (mapcar (lambda (row) `((member . ,(nth 1 row)) (addedBy . ,(nth 2 row)) (addedAt . ,(nth 3 row))))
                   (seq-filter (lambda (row) (equal (car row) role)) fake--added))))

(defun fake--roles ()
  "The /roles reply."
  `((configurable . t)
    (roles . [((name . "admin") (description . "Sees the Admin Area.")
               (locked . ["root@x.com"])
               (added . ,(fake--added-to "admin")))
              ((name . "reviewers") (description . "")
               (locked . [])
               (added . ,(fake--added-to "reviewers")))])
    (stale . [((role . "gone") (member . "old@x.com") (addedBy . "u1") (addedAt . 1))])))

(defun fake--roles-route (conn head json)
  "Answer the admin's role request HEAD, its body JSON, on CONN."
  (cond
   ((string-match-p "\\`GET /roles " head)
    (fake--ok conn (fake--roles)))
   ((string-match-p "\\`GET /users" head)
    (fake--ok conn '((configured . t) (users . [((id . "u3") (email . "bob@x.com")) ((id . "u4"))]))))
   ((string-match "\\`POST /roles/\\([^/ ]+\\)/members " head)
    (let ((role (url-unhex-string (match-string 1 head)))
          (member (alist-get 'member json)))
      (push (list role member "u1" 1765000000000) fake--added)
      (fake--reply conn "201 Created" "application/json" (fake--json `((role . ,role) (member . ,member))))))
   ((string-match "\\`DELETE /roles/\\([^/ ]+\\)/members/\\([^/ ]+\\) " head)
    (let ((row (list (url-unhex-string (match-string 1 head)) (url-unhex-string (match-string 2 head)))))
      (if (not (seq-find (lambda (r) (equal (seq-take r 2) row)) fake--added))
          (fake--reply conn "404 Not Found" "application/json" "{\"error\":\"no such member\"}")
        (setq fake--added (seq-remove (lambda (r) (equal (seq-take r 2) row)) fake--added))
        (fake--reply conn "204 No Content" "application/json" ""))))
   (t (fake--reply conn "404 Not Found" "application/json" "{\"error\":\"not found\"}"))))

(defun fake--reply (conn status ctype body)
  (process-send-string
   conn (format "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                status ctype (string-bytes body) body))
  (process-send-eof conn))

(defun fake--ok (conn value)
  (fake--reply conn "200 OK" "application/json" (fake--json value)))

(defun fake--folder-list ()
  `((folders . ,(vconcat fake--folders))
    (placements . ,(mapcar (lambda (p) (cons (intern (car p)) (cdr p))) fake--placements))))

(defun fake--delete-folder (id subtree)
  "Delete folder ID; lift its contents to its parent unless SUBTREE."
  (let* ((folder (seq-find (lambda (f) (equal (alist-get 'id f) id)) fake--folders))
         (parent (alist-get 'parentId folder))
         (gone (list id)))
    (when subtree
      (let ((grew t))
        (while grew
          (setq grew nil)
          (dolist (f fake--folders)
            (when (and (member (alist-get 'parentId f) gone) (not (member (alist-get 'id f) gone)))
              (push (alist-get 'id f) gone)
              (setq grew t))))))
    (setq fake--folders
          (mapcar (lambda (f) (if (equal (alist-get 'parentId f) id)
                                  (cons (cons 'parentId parent) (assq-delete-all 'parentId (copy-alist f)))
                                f))
                  (seq-remove (lambda (f) (member (alist-get 'id f) gone)) fake--folders)))
    (setq fake--placements
          (delq nil (mapcar (lambda (p) (cond ((not (member (cdr p) gone)) p)
                                              ((and parent (not subtree)) (cons (car p) parent))))
                            fake--placements)))))

;; /conversations/c1/grants and its verbs, /tail and can-approve: a
;; conversation's grants and waiting cards.  Revoking g1 sticks.
(defvar fake--revoked nil "Non-nil once grant g1 was revoked.")

(defun fake--grants ()
  "The fake conversation's grants as JSON."
  (let ((now (truncate (* 1000 (float-time)))))
    (json-encode
     `((grants
        . [((contrib . "k8s") (id . "g1") (title . "Write to namespace web")
            (scope . ["cluster home" "namespace web"])
            (status . ,(if fake--revoked "revoked" "active"))
            (granted_by . "alice@example.com") (granted_at . ,(- now 3600000))
            (expires_at . ,(+ now (* 3 3600000) (* 5 60000)))
            (ended_at . ,(and fake--revoked now)) (ended_by . ,(and fake--revoked "me"))
            (verbs . ,(if fake--revoked
                          [((verb . "revive") (label . "Revive") (presets_minutes . [30 60]) (allowed . t))]
                        [((verb . "extend") (label . "Extend") (presets_minutes . [30 60 1440]) (allowed . t))
                         ((verb . "pin") (label . "Indefinite") (presets_minutes . []) (allowed . t))
                         ((verb . "revoke") (label . "Revoke") (presets_minutes . []) (allowed . t))])))
           ((contrib . "aws") (id . "g2") (title . "Role ReadOnly in 1234")
            (scope . ["account 1234"]) (status . "active")
            (granted_by . "bob@example.com") (granted_at . ,(- now 7200000)) (expires_at . nil)
            (verbs . [((verb . "revoke") (label . "Revoke") (presets_minutes . []) (allowed . :json-false))]))
           ((contrib . "databricks") (id . "g3") (title . "Read workspace dbc-1")
            (scope . ["read"]) (status . "expired")
            (granted_by . "alice@example.com") (granted_at . ,(- now 86400000))
            (expires_at . ,(- now 600000))
            (verbs . [((verb . "revive") (label . "Revive") (presets_minutes . [60]) (allowed . t))]))])))))

(defun fake--tail ()
  "The fake conversation's last events: three cards, one answered, and a tool permission."
  (let ((card (lambda (id contrib)
                `((type . "RUN_FINISHED") (runId . ,(concat "ext-" id))
                  (outcome . ((type . "interrupt")
                              (interrupts . [((id . ,id) (message . ,(format "%s wants access\nmore" contrib))
                                              (metadata . ((contrib . ,contrib) (requestId . ,id)
                                                           (options . [((optionId . "approve") (name . "Approve") (kind . "allow_once"))]))))])))))))
    (json-encode
     `((events . [,(funcall card "r1" "aws")
                  ,(funcall card "r2" "k8s")
                  ((type . "PERMISSION_RESOLVED") (toolCallId . "r2") (optionId . "approve"))
                  ,(funcall card "r3" "k8s")
                  ((type . "RUN_FINISHED") (runId . "run-1")
                   (outcome . ((type . "interrupt")
                               (interrupts . [((id . "t1") (toolCallId . "t1") (message . "Run rm?")
                                               (metadata . ((options . []))))]))))])))))

(defun fake--grants-route (conn head)
  "Answer HEAD on CONN when it is a grants, tail or can-approve request; nil otherwise."
  (cond
   ((string-match-p "\\`GET /conversations/c1/grants " head)
    (fake--reply conn "200 OK" "application/json" (fake--grants)) t)
   ((string-match-p "\\`POST /conversations/c1/grants/k8s/g1/revoke " head)
    (setq fake--revoked t)
    (fake--reply conn "200 OK" "application/json" "{\"grant\":{}}") t)
   ((string-match-p "\\`POST /conversations/c1/grants/" head)
    (fake--reply conn "403 Forbidden" "application/json" "{\"error\":\"me may not do that\"}") t)
   ((string-match-p "\\`GET /conversations/c1/tail\\?limit=[0-9]+ " head)
    (fake--reply conn "200 OK" "application/json" (fake--tail)) t)
   ((string-match-p "\\`GET /conversations/c1/approvals/aws/r1/can-approve " head)
    (fake--reply conn "200 OK" "application/json" "{\"canApprove\":false,\"pending\":true,\"reason\":\"not_eligible\"}") t)
   ((string-match-p "\\`GET /conversations/c1/approvals/k8s/r3/can-approve " head)
    (fake--reply conn "200 OK" "application/json" "{\"canApprove\":false,\"pending\":false,\"reason\":\"not_pending\"}") t)))

(defvar fake--accounts
  (list (cons "github/" '((connected . t) (kind . "oauth") (login . "octo") (name . "Octo Cat")
                          (email . "o@x.com") (broken . :json-false) (oauth . t)))
        (cons "github/work/" '((connected . :json-false) (oauth . :json-false)))
        (cons "gitlab/" '((connected . t) (kind . "oauth") (login . "gl") (name . "gl")
                          (email . "g@x.com") (broken . t) (oauth . t))))
  "Linked accounts by contrib-api prefix, as each /account answers.")

(defun fake--accounts-route (conn head json)
  "Answer a linked-account request HEAD, its body JSON, on CONN.
Only for the \"good\" cookie.  POST connect returns a sign-in URL and
counts as finished on the next read; POST pat takes ghp_good."
  (when (and (string-match-p "^Cookie: [^=\r\n]+=good\r" head)
             (string-match "\\`\\([A-Z]+\\) /contrib-api/\\(\\(?:github\\|gitlab\\)/\\(?:work/\\)?\\)\\([a-z]+\\) "
                           head))
    (let* ((method (match-string 1 head)) (prefix (match-string 2 head)) (tail (match-string 3 head))
           (cell (assoc prefix fake--accounts)))
      (pcase (list method tail)
        ('("GET" "connections")
         (fake--ok conn [((name . "") (label . "GitHub") (oauth . t))
                         ((name . "work") (label . "GitHub (ghe.x.com)") (oauth . :json-false))]))
        ('("GET" "account") (fake--ok conn (cdr cell)))
        ('("POST" "connect")
         (setcdr cell `((connected . t) (kind . "oauth") (login . "gl2") (name . "GL Two")
                        (email . "g@x.com") (broken . :json-false) (oauth . t)))
         (fake--ok conn `((url . ,(concat "https://forge.example/authorize?for=" prefix)))))
        ('("POST" "pat")
         (if (equal (alist-get 'token json) "ghp_good")
             (progn (setcdr cell `((connected . t) (kind . "pat") (login . "octo-work") (name . "")
                                   (email . "") (broken . :json-false) (oauth . :json-false)))
                    (fake--ok conn (cdr cell)))
           (fake--reply conn "400 Bad Request" "application/json"
                        "{\"detail\":\"GitHub (ghe.x.com) refused the token: Bad credentials\"}")))
        ('("DELETE" "account")
         (setcdr cell `((connected . :json-false) (oauth . ,(alist-get 'oauth (cdr cell)))))
         (fake--ok conn (cdr cell)))
        (_ (fake--reply conn "404 Not Found" "application/json" "{\"detail\":\"Not Found\"}")))
      t)))

(defun fake--route (conn head body)
  "Answer the request HEAD, its BODY parsed, on CONN."
  (let ((json (and (not (string-empty-p body)) (json-read-from-string body))))
    (cond
     ((fake--grants-route conn head))
     ((fake--accounts-route conn head json))
     ((string-match-p "\\`GET /conversations " head)
      (when (= (cl-incf fake--list-reads) 2)
        (setf (alist-get 'state (aref (alist-get 'links (car fake--convs)) 0)) "merged"))
      (fake--ok conn (vconcat fake--convs)))
     ((string-match-p "\\`GET /conversations/c1/links " head)
      (fake--ok conn `((links . ,(vconcat fake--links)))))
     ((string-match-p "\\`GET /models[? ]" head)
      (fake--ok conn fake--catalog))
     ((string-match-p "\\`GET /remote-agent/status " head)
      (fake--ok conn '((connected . :json-false))))
     ((string-match "\\`PATCH /conversations/\\([^/ ]+\\)/model " head)
      (let* ((id (match-string 1 head))
             (value (alist-get 'model json))
             (model (car (last (split-string value ":"))))
             (conv (seq-find (lambda (c) (equal (alist-get 'id c) id)) fake--convs)))
        (cond
         ((equal id "old") (fake--reply conn "404 Not Found" "text/plain" "Not Found"))
         ((not conv) (fake--reply conn "404 Not Found" "application/json" "{\"error\":\"not found\"}"))
         ((not (seq-contains-p (alist-get 'available fake--catalog) model))
          (fake--reply conn "400 Bad Request" "application/json" (fake--json `((error . ,(concat "unknown model: " model))))))
         (t (setf (alist-get 'model conv) model)
            (push value fake--model-picks)
            (fake--ok conn `((model . ,model) (deferred . :json-false)))))))
     ((string-match "\\`GET /model-picks " head)
      (fake--ok conn (vconcat (reverse fake--model-picks))))
     ((and (string-match "\\`GET /conversations/\\([^/ ?]+\\) " head)
           (not (equal (match-string 1 head) "events")))
      (if-let* ((conv (seq-find (lambda (c) (equal (alist-get 'id c) (match-string 1 head))) fake--convs)))
          (fake--ok conn conv)
        (fake--reply conn "404 Not Found" "application/json" "{\"error\":\"not found\"}")))
     ((string-match-p "\\`POST /conversations " head)
      (let ((conv `((id . ,(format "n%d" (cl-incf fake--next))) (title . "New chat") (lastActivityAt . 1)
                    ,@(and (alist-get 'model json) `((model . ,(alist-get 'model json))))
                    ,@(and (eq (alist-get 'oneshot json) t) '((oneshot . t))))))
        (setq fake--convs (append fake--convs (list conv)))
        (fake--reply conn "201 Created" "application/json" (fake--json conv))))
     ((string-match "\\`POST /conversations/\\([^/ ]+\\)/messages " head)
      (let ((id (match-string 1 head)))
        (setq fake--convs (seq-remove (lambda (c) (and (equal (alist-get 'id c) id)
                                                       (eq (alist-get 'oneshot c) t)))
                                      fake--convs))
        (fake--reply conn "202 Accepted" "application/json" "{\"ok\":true}")))
     ((string-match "\\`PUT /conversations/\\([^/ ]+\\)/folder " head)
      (let ((id (match-string 1 head)) (folder (alist-get 'folderId json)))
        (setq fake--placements (assoc-delete-all id fake--placements))
        (when folder (push (cons id folder) fake--placements))
        (fake--ok conn `((folderId . ,folder)))))
     ((string-match-p "\\`GET /conversations/c1/history " head)
      (fake--reply conn "200 OK" "application/json"
                   (concat "{\"events\":[{\"type\":\"RUN_FINISHED\",\"outcome\":{\"type\":\"interrupt\",\"interrupts\":["
                           "{\"id\":\"i1\",\"message\":\"Run kubectl?\",\"metadata\":{\"options\":[{\"optionId\":\"allow\",\"name\":\"Allow\",\"kind\":\"allow_once\"},{\"optionId\":\"deny\",\"name\":\"Deny\",\"kind\":\"reject_once\"}]}},"
                           "{\"id\":\"i2\",\"message\":\"Push?\"}]}},"
                           "{\"type\":\"PERMISSION_RESOLVED\",\"toolCallId\":\"i2\",\"optionId\":\"allow\"},"
                           "{\"type\":\"CONTEXT_USAGE\",\"usedTokens\":50000,\"contextWindow\":200000}]}")))
     ((string-match-p "\\`POST /conversations/c1/permission/i1 " head)
      (fake--reply conn "204 No Content" "application/json" ""))
     ((string-match-p "\\`POST /conversations/c1/permission/" head)
      (fake--reply conn "409 Conflict" "application/json" "{\"error\":\"no longer awaiting an answer\"}"))
     ((string-match-p "\\`GET /conversations/events" head)
      (fake--reply conn "200 OK" "text/event-stream"
                   "data: {\"kind\":\"upsert\",\"conversation\":{\"id\":\"c1\"}}\n\n"))
     ((string-match-p "\\`GET /folders " head)
      (fake--ok conn (fake--folder-list)))
     ((string-match-p "\\`POST /folders " head)
      (let ((folder `((id . ,(format "f%d" (+ 10 (cl-incf fake--next)))) (name . ,(alist-get 'name json))
                      (kind . "user") (position . 9)
                      ,@(and (alist-get 'parentId json) `((parentId . ,(alist-get 'parentId json)))))))
        (setq fake--folders (append fake--folders (list folder)))
        (fake--reply conn "201 Created" "application/json" (fake--json folder))))
     ((string-match "\\`PATCH /folders/\\([^/ ]+\\) " head)
      (let ((id (match-string 1 head)))
        (setq fake--folders (mapcar (lambda (f) (if (equal (alist-get 'id f) id)
                                                    (append json (seq-remove (lambda (kv) (assq (car kv) json)) f))
                                                  f))
                                    fake--folders))
        (fake--ok conn '((ok . t)))))
     ((string-match "\\`DELETE /folders/\\([^/ ?]+\\)\\(\\?subfolders=delete\\)? " head)
      (fake--delete-folder (match-string 1 head) (match-beginning 2))
      (fake--reply conn "204 No Content" "application/json" ""))
     ((string-match-p "\\`GET /contrib-api/kanban/boards " head)
      (fake--ok conn '((boards . [((folder . "b1") (stages . [((id . "s1") (name . "Doing"))]))]))))
     ((string-match-p "\\`GET /webhooks/agent-api/v1/whoami " head)
      (if (string-match-p "^Authorization: Bearer sct_good\r$" head)
          (fake--ok conn '((id . "me")))
        (fake--reply conn "401 Unauthorized" "application/json" "{\"detail\":\"invalid API key\"}")))
     ((string-match-p "\\`[A-Z]+ /webhooks/agent-api/v1/conversations" head)
      (cond
       ((not (string-match-p "^Authorization: Bearer sct_good\r$" head))
        (fake--reply conn "401 Unauthorized" "application/json" "{\"detail\":\"invalid API key\"}"))
       ((string-match-p "\\`PATCH /webhooks/agent-api/v1/conversations/c1/title " head)
        (fake--reply conn "403 Forbidden" "application/json" "{\"detail\":\"this key lacks the write scope\"}"))
       ((string-match-p "\\`GET /webhooks/agent-api/v1/conversations/c1 " head)
        (fake--ok conn '((id . "c1") (title . "Fix login") (status . "running") (starred . t))))
       ((string-match-p "\\`GET /webhooks/agent-api/v1/conversations " head)
        (fake--ok conn [((id . "c1") (title . "Fix login"))]))
       (t (fake--reply conn "404 Not Found" "application/json" "{\"detail\":\"Not Found\"}"))))
     ((string-match-p "\\`[A-Z]+ /contrib-api/apikeys/keys" head)
      (cond
       ((not (string-match-p "^Cookie: [^=\r\n]+=good\r" head))
        (process-send-string
         conn "HTTP/1.1 302 Found\r\nLocation: /oauth2/start\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        (process-send-eof conn))
       ((string-match-p "\\`GET /contrib-api/apikeys/keys " head)
        (fake--reply conn "200 OK" "application/json"
                     (concat "{\"keys\":[{\"key_id\":\"k1\",\"name\":\"laptop\",\"scopes\":[\"read\"],"
                             "\"created_at\":\"2026-12-01T10:00:00+00:00\",\"expires_at\":\"2027-03-01T10:00:00+00:00\","
                             "\"last_used_at\":\"2026-12-10T08:30:00+00:00\",\"last_used_ip\":\"10.0.0.2\"}],"
                             "\"limit\":10,\"max_days\":365}")))
       ((string-match-p "\\`POST /contrib-api/apikeys/keys " head)
        (if (equal (alist-get 'name json) "ci")
            (fake--reply conn "200 OK" "application/json"
                         (concat "{\"key_id\":\"k2\",\"name\":\"ci\",\"scopes\":[\"read\",\"write\"],"
                                 "\"created_at\":\"2026-12-11T10:00:00+00:00\",\"expires_at\":\"2027-01-10T10:00:00+00:00\","
                                 "\"last_used_at\":null,\"last_used_ip\":null,\"key\":\"sct_good\"}"))
          (fake--reply conn "400 Bad Request" "application/json" "{\"detail\":\"unexpected body\"}")))
       ((string-match-p "\\`DELETE /contrib-api/apikeys/keys/k1 " head)
        (fake--ok conn '((revoked . "k1"))))
       (t (fake--reply conn "404 Not Found" "application/json" "{\"detail\":\"no such key\"}"))))
     ((and (string-match-p "\\`GET /version\\.json " head)
           (string-match-p "^Cookie: [^=\r\n]+=\\(?:good\\|admin\\|member\\)\r" head))
      (let ((v (or (getenv "FAKE_SCOOTER_VERSION") "1.6.0")))
        (fake--ok conn (if (string-empty-p v) '((build . "b1")) `((build . "b1") (version . ,v))))))
     ((string-match-p "\\`GET /contrib-api/mcpservers/catalog " head)
      (fake--ok conn '((servers . [((name . "fetch") (kind . "pypi") (spec . "mcp-server-fetch") (description . "Fetch a URL"))]))))
     ((string-match-p "\\`POST /contrib-api/mcpservers/servers " head)
      (fake--reply conn "400 Bad Request" "application/json" "{\"detail\":\"kind must be one of npm, pypi, nixpkgs\"}"))
     ((string-match-p "\\`[A-Z]+ /contrib-api/mcpservers/" head)
      (fake--reply conn "404 Not Found" "application/json" "{\"error\":\"no settings API for contrib 'mcpservers'\"}"))
     ((string-match-p "\\`[A-Z]+ /forbidden" head)
      (fake--reply conn "403 Forbidden" "application/json" "{\"error\":\"not your conversation\"}"))
     ((string-match-p "^Cookie: [^=\r\n]+=admin\r" head)
      (if (string-match-p "\\`GET /whoami " head)
          (fake--ok conn '((id . "u1") (email . "root@x.com") (anonymous . :json-false) (roles . ["admin" "reviewers"])))
        (fake--roles-route conn head json)))
     ((string-match-p "^Cookie: [^=\r\n]+=member\r" head)
      (if (string-match-p "\\`GET /whoami " head)
          (fake--ok conn '((id . "u2") (email . "dev@x.com") (anonymous . :json-false) (roles . ["reviewers"])
                           (retention (defaultLifetimeHours . 720))))
        (fake--reply conn "403 Forbidden" "application/json" "{\"error\":\"admins only\"}")))
     ((string-match-p "\\`GET /oauth2/auth " head)
      (fake--reply conn (if (string-match-p "^Cookie: [^=\r\n]+=good\r" head)
                            "202 Accepted" "401 Unauthorized")
                   "text/plain" ""))
     ((string-match-p "^Cookie: [^=\r\n]+=good\r" head)
      (fake--reply conn "200 OK" "application/json" "{\"id\":\"me\"}"))
     (t (process-send-string
         conn "HTTP/1.1 302 Found\r\nLocation: /oauth2/start\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        (process-send-eof conn)))))

(let ((proc (make-network-process
             :name "fake" :server t :host "127.0.0.1" :service t :family 'ipv4 :coding 'binary
             :filter (lambda (conn text)
                       ;; A request may arrive in pieces: wait for its whole body.
                       (let ((all (concat (or (process-get conn :pending) "") text)))
                         (process-put conn :pending all)
                         (when (string-match "\r\n\r\n" all)
                           (let* ((head (substring all 0 (match-end 0)))
                                  (body (substring all (match-end 0)))
                                  (len (if (string-match "^Content-Length: *\\([0-9]+\\)" head)
                                           (string-to-number (match-string 1 head))
                                         0)))
                             (when (>= (string-bytes body) len)
                               (process-put conn :pending "")
                               (fake--route conn head (decode-coding-string body 'utf-8))))))))))
  (princ (format "%d\n" (process-contact proc :service)))
  (while t (accept-process-output nil 1)))
