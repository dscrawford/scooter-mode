;;; fake-server.el --- A tiny Scooter stand-in for tests  -*- lexical-binding: t; -*-

;; Run with emacs --batch -l fake-server.el; prints its port, then serves:
;; /whoami: JSON when the cookie is "good", else a 302 to the login page.
;; /forbidden: Scooter's own JSON 403.
;; /oauth2/auth: oauth2-proxy's check, 202 for the "good" cookie, else 401.
;; The cookie's name doesn't matter: a --cookie-name server is the same fake.
;; /conversations: two conversations; /conversations/events: an empty stream.
;; /conversations/c1/{grants,tail,approvals}: see `fake--grants-route'.

(defun fake--reply (conn status ctype body)
  (process-send-string
   conn (format "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                status ctype (string-bytes body) body))
  (process-send-eof conn))

;; /conversations/c1/grants and its verbs, /tail and can-approve: a
;; conversation's grants and waiting cards.  Revoking g1 sticks.
(require 'json)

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

(defun fake--grants-route (conn text)
  "Answer TEXT on CONN when it is a grants, tail or can-approve request; nil otherwise."
  (cond
   ((string-match-p "\\`GET /conversations/c1/grants " text)
    (fake--reply conn "200 OK" "application/json" (fake--grants)) t)
   ((string-match-p "\\`POST /conversations/c1/grants/k8s/g1/revoke " text)
    (setq fake--revoked t)
    (fake--reply conn "200 OK" "application/json" "{\"grant\":{}}") t)
   ((string-match-p "\\`POST /conversations/c1/grants/" text)
    (fake--reply conn "403 Forbidden" "application/json" "{\"error\":\"me may not do that\"}") t)
   ((string-match-p "\\`GET /conversations/c1/tail\\?limit=[0-9]+ " text)
    (fake--reply conn "200 OK" "application/json" (fake--tail)) t)
   ((string-match-p "\\`GET /conversations/c1/approvals/aws/r1/can-approve " text)
    (fake--reply conn "200 OK" "application/json" "{\"canApprove\":false,\"pending\":true,\"reason\":\"not_eligible\"}") t)
   ((string-match-p "\\`GET /conversations/c1/approvals/k8s/r3/can-approve " text)
    (fake--reply conn "200 OK" "application/json" "{\"canApprove\":false,\"pending\":false,\"reason\":\"not_pending\"}") t)))

(let ((proc (make-network-process
             :name "fake" :server t :host "127.0.0.1" :service t :family 'ipv4
             :filter (lambda (conn text)
                       (when (string-match "\r\n\r\n" text)
                         (cond
                          ((fake--grants-route conn text))
                          ((string-match-p "\\`GET /conversations " text)
                           (fake--reply conn "200 OK" "application/json"
                                        "[{\"id\":\"c1\",\"title\":\"Fix login\",\"model\":\"m1\",\"starred\":true,\"runStartedAt\":1,\"lastActivityAt\":1},{\"id\":\"0123456789\",\"status\":\"suspended\"}]"))
                          ((string-match-p "\\`GET /conversations/events" text)
                           (fake--reply conn "200 OK" "text/event-stream" ""))
                          ((string-match-p "\\`[A-Z]+ /forbidden" text)
                           (fake--reply conn "403 Forbidden" "application/json" "{\"error\":\"not your conversation\"}"))
                          ((string-match-p "\\`GET /oauth2/auth " text)
                           (fake--reply conn (if (string-match-p "^Cookie: [^=\r\n]+=good\r" text)
                                                 "202 Accepted" "401 Unauthorized")
                                        "text/plain" ""))
                          ((string-match-p "^Cookie: [^=\r\n]+=good\r" text)
                           (fake--reply conn "200 OK" "application/json" "{\"id\":\"me\"}"))
                          (t (process-send-string
                              conn "HTTP/1.1 302 Found\r\nLocation: /oauth2/start\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                             (process-send-eof conn))))))))
  (princ (format "%d\n" (process-contact proc :service)))
  (while t (accept-process-output nil 1)))
