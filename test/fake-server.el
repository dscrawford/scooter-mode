;;; fake-server.el --- A tiny Scooter stand-in for tests  -*- lexical-binding: t; -*-

;; Run with emacs --batch -l fake-server.el; prints its port, then serves:
;; /whoami: JSON when the cookie is "good", else a 302 to the login page.
;; /forbidden: Scooter's own JSON 403.
;; /webhooks/agent-api/v1/whoami: JSON for the key sct_good, else a 401.
;; /webhooks/agent-api/v1/conversations[/c1]: the list and c1, for sct_good;
;; PATCH .../c1/title: the 403 a read-only key gets.
;; /contrib-api/apikeys/keys: one key k1 to list and revoke; POST makes the
;; key sct_good.  Each needs the "good" cookie.
;; /oauth2/auth: oauth2-proxy's check, 202 for the "good" cookie, else 401.
;; The cookie's name doesn't matter: a --cookie-name server is the same fake.
;; /conversations: two conversations; /conversations/events: an empty stream.

(defun fake--reply (conn status ctype body)
  (process-send-string
   conn (format "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                status ctype (string-bytes body) body))
  (process-send-eof conn))

(let ((proc (make-network-process
             :name "fake" :server t :host "127.0.0.1" :service t :family 'ipv4
             :filter (lambda (conn text)
                       (when (string-match "\r\n\r\n" text)
                         (cond
                          ((string-match-p "\\`GET /conversations " text)
                           (fake--reply conn "200 OK" "application/json"
                                        "[{\"id\":\"c1\",\"title\":\"Fix login\",\"model\":\"m1\",\"starred\":true,\"runStartedAt\":1,\"lastActivityAt\":1},{\"id\":\"0123456789\",\"status\":\"suspended\"}]"))
                          ((string-match-p "\\`GET /conversations/events" text)
                           (fake--reply conn "200 OK" "text/event-stream" ""))
                          ((string-match-p "\\`GET /webhooks/agent-api/v1/whoami " text)
                           (if (string-match-p "^Authorization: Bearer sct_good\r$" text)
                               (fake--reply conn "200 OK" "application/json" "{\"id\":\"me\"}")
                             (fake--reply conn "401 Unauthorized" "application/json" "{\"detail\":\"invalid API key\"}")))
                          ((string-match-p "\\`[A-Z]+ /webhooks/agent-api/v1/conversations" text)
                           (cond
                            ((not (string-match-p "^Authorization: Bearer sct_good\r$" text))
                             (fake--reply conn "401 Unauthorized" "application/json" "{\"detail\":\"invalid API key\"}"))
                            ((string-match-p "\\`PATCH /webhooks/agent-api/v1/conversations/c1/title " text)
                             (fake--reply conn "403 Forbidden" "application/json" "{\"detail\":\"this key lacks the write scope\"}"))
                            ((string-match-p "\\`GET /webhooks/agent-api/v1/conversations/c1 " text)
                             (fake--reply conn "200 OK" "application/json"
                                          "{\"id\":\"c1\",\"title\":\"Fix login\",\"status\":\"running\",\"starred\":true}"))
                            ((string-match-p "\\`GET /webhooks/agent-api/v1/conversations " text)
                             (fake--reply conn "200 OK" "application/json" "[{\"id\":\"c1\",\"title\":\"Fix login\"}]"))
                            (t (fake--reply conn "404 Not Found" "application/json" "{\"detail\":\"Not Found\"}"))))
                          ((string-match-p "\\`[A-Z]+ /contrib-api/apikeys/keys" text)
                           (cond
                            ((not (string-match-p "^Cookie: [^=\r\n]+=good\r" text))
                             (process-send-string
                              conn "HTTP/1.1 302 Found\r\nLocation: /oauth2/start\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                             (process-send-eof conn))
                            ((string-match-p "\\`GET /contrib-api/apikeys/keys " text)
                             (fake--reply conn "200 OK" "application/json"
                                          (concat "{\"keys\":[{\"key_id\":\"k1\",\"name\":\"laptop\",\"scopes\":[\"read\"],"
                                                  "\"created_at\":\"2026-12-01T10:00:00+00:00\",\"expires_at\":\"2027-03-01T10:00:00+00:00\","
                                                  "\"last_used_at\":\"2026-12-10T08:30:00+00:00\",\"last_used_ip\":\"10.0.0.2\"}],"
                                                  "\"limit\":10,\"max_days\":365}")))
                            ((string-match-p "\\`POST /contrib-api/apikeys/keys " text)
                             (if (string-match-p "\"name\":\"ci\"" text)
                                 (fake--reply conn "200 OK" "application/json"
                                              (concat "{\"key_id\":\"k2\",\"name\":\"ci\",\"scopes\":[\"read\",\"write\"],"
                                                      "\"created_at\":\"2026-12-11T10:00:00+00:00\",\"expires_at\":\"2027-01-10T10:00:00+00:00\","
                                                      "\"last_used_at\":null,\"last_used_ip\":null,\"key\":\"sct_good\"}"))
                               (fake--reply conn "400 Bad Request" "application/json" "{\"detail\":\"unexpected body\"}")))
                            ((string-match-p "\\`DELETE /contrib-api/apikeys/keys/k1 " text)
                             (fake--reply conn "200 OK" "application/json" "{\"revoked\":\"k1\"}"))
                            (t (fake--reply conn "404 Not Found" "application/json" "{\"detail\":\"no such key\"}"))))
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
