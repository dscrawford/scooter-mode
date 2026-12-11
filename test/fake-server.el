;;; fake-server.el --- A tiny Scooter stand-in for tests  -*- lexical-binding: t; -*-

;; Run with emacs --batch -l fake-server.el; prints its port, then serves:
;; /whoami: JSON when the cookie is "good", else a 302 to the login page.
;; /forbidden: Scooter's own JSON 403.
;; /oauth2/auth: oauth2-proxy's check, 202 for the "good" cookie, else 401.
;; The cookie's name doesn't matter: a --cookie-name server is the same fake.
;; /conversations: two conversations; /conversations/events: an empty stream.
;; Cookie "admin" is an admin and "member" is not: /whoami names their
;; roles, and /roles, /users and the role member routes answer the admin
;; (adding and removing members for real) and 403 the member.

(require 'json)
(require 'url-util)

(defvar fake--added '(("reviewers" "alice@x.com" "u1" 1765000000000))
  "Role members added at run time, as (ROLE MEMBER ADDED-BY ADDED-AT).")

(defun fake--roles ()
  "The /roles reply."
  (json-encode
   `((configurable . t)
     (roles . [((name . "admin") (description . "Sees the Admin Area.")
                (locked . ["root@x.com"])
                (added . ,(fake--added-to "admin")))
               ((name . "reviewers") (description . "")
                (locked . [])
                (added . ,(fake--added-to "reviewers")))])
     (stale . [((role . "gone") (member . "old@x.com") (addedBy . "u1") (addedAt . 1))]))))

(defun fake--added-to (role)
  "ROLE's added members as /roles shows them."
  (vconcat (mapcar (lambda (row) `((member . ,(nth 1 row)) (addedBy . ,(nth 2 row)) (addedAt . ,(nth 3 row))))
                   (seq-filter (lambda (row) (equal (car row) role)) fake--added))))

(defun fake--roles-route (conn text)
  "Answer the admin's role routes in TEXT on CONN."
  (cond
   ((string-match-p "\\`GET /roles " text)
    (fake--reply conn "200 OK" "application/json" (fake--roles)))
   ((string-match-p "\\`GET /users" text)
    (fake--reply conn "200 OK" "application/json"
                 "{\"configured\":true,\"users\":[{\"id\":\"u3\",\"email\":\"bob@x.com\"},{\"id\":\"u4\"}]}"))
   ((string-match "\\`POST /roles/\\([^/ ]+\\)/members " text)
    (let ((role (url-unhex-string (match-string 1 text)))
          (member (alist-get 'member (json-read-from-string (substring text (string-match "\r\n\r\n" text))))))
      (push (list role member "u1" 1765000000000) fake--added)
      (fake--reply conn "201 Created" "application/json" (json-encode `((role . ,role) (member . ,member))))))
   ((string-match "\\`DELETE /roles/\\([^/ ]+\\)/members/\\([^/ ]+\\) " text)
    (let ((row (list (url-unhex-string (match-string 1 text)) (url-unhex-string (match-string 2 text)))))
      (if (not (seq-find (lambda (r) (equal (seq-take r 2) row)) fake--added))
          (fake--reply conn "404 Not Found" "application/json" "{\"error\":\"no such member\"}")
        (setq fake--added (seq-remove (lambda (r) (equal (seq-take r 2) row)) fake--added))
        (fake--reply conn "204 No Content" "application/json" ""))))
   (t (fake--reply conn "404 Not Found" "application/json" "{\"error\":\"not found\"}"))))

(defun fake--complete-p (text)
  "Non-nil once TEXT holds a whole request, its body included."
  (when-let* ((end (string-search "\r\n\r\n" text)))
    (>= (- (string-bytes text) end 4)
        (if (string-match "^Content-Length: \\([0-9]+\\)" text)
            (string-to-number (match-string 1 text))
          0))))

(defun fake--reply (conn status ctype body)
  (process-send-string
   conn (format "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                status ctype (string-bytes body) body))
  (process-send-eof conn))

(let ((proc (make-network-process
             :name "fake" :server t :host "127.0.0.1" :service t :family 'ipv4
             :filter (lambda (conn chunk)
                       (let ((text (concat (or (process-get conn :text) "") chunk)))
                         (process-put conn :text text)
			 (when (fake--complete-p text)
                           (cond
                            ((string-match-p "\\`GET /conversations " text)
                             (fake--reply conn "200 OK" "application/json"
                                          "[{\"id\":\"c1\",\"title\":\"Fix login\",\"model\":\"m1\",\"starred\":true,\"runStartedAt\":1,\"lastActivityAt\":1},{\"id\":\"0123456789\",\"status\":\"suspended\"}]"))
                            ((string-match-p "\\`GET /conversations/events" text)
                             (fake--reply conn "200 OK" "text/event-stream" ""))
                            ((string-match-p "\\`[A-Z]+ /forbidden" text)
                             (fake--reply conn "403 Forbidden" "application/json" "{\"error\":\"not your conversation\"}"))
                            ((string-match-p "^Cookie: [^=\r\n]+=admin\r" text)
                             (if (string-match-p "\\`GET /whoami " text)
				 (fake--reply conn "200 OK" "application/json"
                                              "{\"id\":\"u1\",\"email\":\"root@x.com\",\"anonymous\":false,\"roles\":[\"admin\",\"reviewers\"]}")
                               (fake--roles-route conn text)))
                            ((string-match-p "^Cookie: [^=\r\n]+=member\r" text)
                             (if (string-match-p "\\`GET /whoami " text)
				 (fake--reply conn "200 OK" "application/json"
                                              "{\"id\":\"u2\",\"email\":\"dev@x.com\",\"anonymous\":false,\"roles\":[\"reviewers\"]}")
                               (fake--reply conn "403 Forbidden" "application/json" "{\"error\":\"admins only\"}")))
                            ((string-match-p "\\`GET /oauth2/auth " text)
                             (fake--reply conn (if (string-match-p "^Cookie: [^=\r\n]+=good\r" text)
                                                   "202 Accepted" "401 Unauthorized")
                                          "text/plain" ""))
                            ((string-match-p "^Cookie: [^=\r\n]+=good\r" text)
                             (fake--reply conn "200 OK" "application/json" "{\"id\":\"me\"}"))
                            (t (process-send-string
				conn "HTTP/1.1 302 Found\r\nLocation: /oauth2/start\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                               (process-send-eof conn)))))))))
  (princ (format "%d\n" (process-contact proc :service)))
  (while t (accept-process-output nil 1)))
