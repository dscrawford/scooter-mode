;;; scooter-kanban-test.el --- Tests for the kanban boards  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter)
(require 'scooter-kanban)
(require 'scooter-kanban-edit)
(require 'scooter-conversation)

(setq auth-sources nil)

(defvar scooter-kanban-test--calls nil
  "Requests the fake server got, newest first, as (METHOD PATH BODY).")

(defun scooter-kanban-test--iso (minutes-ago)
  "An ISO 8601 time MINUTES-AGO minutes back."
  (format-time-string "%FT%T+00:00" (time-subtract nil (* 60 minutes-ago)) t))

(defun scooter-kanban-test--reply (method path _body)
  "The fake server's reply to METHOD PATH."
  (pcase (list method path)
    (`("GET" "/whoami") '((id . "u1") (email . "me@x.com") (anonymous . :false) (roles "admin")))
    (`("GET" "/contrib-api/kanban/boards")
     `((boards . (((folder . "b1")
                   (stages . (((id . "s1") (label . "Design") (position . 0))
                              ((id . "s2") (label . "In progress") (position . 1))
                              ((id . "s3") (label . "Done") (position . 2))))
                   (tags . (((id . "t1") (name . "dotfiles") (color . "blue") (position . 0))))
                   (skills . (((id . "k1") (name . "Repos") (body . "Use the fork.") (position . 0))))
                   (gates . (((id . "g1") (stage . "s2") (direction . "enter") (kind . "approval")
                              (name . "Sign-off") (prompt . "") (skill . "") (added_by . "user") (position . 1))
                             ((id . "g2") (stage . "s2") (direction . "leave") (kind . "prompt")
                              (name . "Unit tests") (prompt . "Run just ci.") (skill . "k1")
                              (added_by . "agent:c3") (position . 2)))))
                  ;; Its folder is gone from the sidebar, so it isn't shown.
                  ((folder . "gone") (stages . (((id . "g1") (label . "X") (position . 0))))
                   (tags) (skills))))))
    (`("GET" "/folders")
     '((folders . (((id . "b1") (name . "Work") (kind . "user"))
                   ((id . "s1") (name . "Design") (kind . "user") (parentId . "b1"))))
       (placements . ((c1 . "s1") (c2 . "s1") (c3 . "s2") (c4 . "b1") (c5 . "s3") (c6 . "elsewhere")))))
    (`("GET" "/conversations")
     `(((id . "c1") (title . "Fix login") (runStartedAt . 1) (lastActivityAt . 5))
       ((id . "c2") (title . "Write docs") (lastActivityAt . 4))
       ((id . "c3") (title . "Kanban in Emacs") (awaitingInputAt . 1) (lastActivityAt . 3))
       ((id . "c4") (title . "Root filed") (lastActivityAt . 2))
       ((id . "c5") (title . "Shipped") (lastActivityAt . 1))
       ((id . "c6") (title . "Unfiled") (lastActivityAt . 9))
       ((id . "c7") (title . "Subagent") (parentId . "c1"))))
    (`("POST" "/contrib-api/kanban/boards/b1/cards")
     `((cards . ((c1 . ((card . ((column . "s1") (position . 2) (note . "PR #4 open, CI green")
                                 (updated_by . "agent") (updated_at . ,(scooter-kanban-test--iso 5))))
                        (blockers . (((id . "c3") (title . "Kanban in Emacs") (stage . "In progress") (done . :false))))
                        (tags . ("t1")) (priority . "high") (awaiting . ("g1"))))
                 (c2 . ((card . ((column . "s1") (position . 1) (note . "")
                                 (updated_by . "user") (updated_at . ,(scooter-kanban-test--iso 120))))
                        (blockers . (((id . "c5") (title . "Shipped") (stage . "Done") (done . t))))
                        (tags) (priority . "none")))
                 (c3 . ((card . nil) (blockers) (tags) (priority . "urgent")))))))
    (`("GET" ,(rx "/conversations/" (+ alnum) "/contrib-api/kanban/details"))
     `((description . "Make the board work.\nIn Emacs.") (priority . "high")
       (blocked_by . (((id . "c3") (title . "Kanban in Emacs") (stage . "In progress") (done . :false))))
       (blocking)
       (gates . (((id . "g1") (name . "Sign-off") (kind . "approval") (prompt . "") (skill . "")
                  (stage . "s2") (direction . "enter") (state . "pending") (detail . "Ready for review.")
                  (updated_at . ,(scooter-kanban-test--iso 3)))
                 ((id . "g2") (name . "Unit tests") (kind . "prompt") (prompt . "Run just ci.") (skill . "k1")
                  (stage . "s2") (direction . "leave") (state . "failed") (detail . "2 tests fail.")
                  (updated_at . ,(scooter-kanban-test--iso 10)))))))
    (`("POST" ,(rx "/contrib-api/kanban/card/request"))
     '((requested . "s3")))
    (`("PUT" ,(rx "/contrib-api/kanban/gates/" (+ alnum)))
     nil)
    (`("GET" "/conversations/c3/history")
     '((events . (((type . "RUN_FINISHED")
                   (outcome (type . "interrupt")
                            (interrupts ((id . "i1") (message . "Run kubectl?"))
                                        ((id . "i2") (message . "Push?")))))))))
    (`("GET" "/user-skills")
     '((skills . (((id . "u1") (name . "acme-conventions") (description . "Use in acme/app.\nAnd its PRs.")
                   (body . "Run `just ci` before a PR.") (enabled . t))
                  ((id . "u2") (name . "github-workflow") (description . "Old notes.")
                   (body . "Push to main.") (enabled . :false))))
       (builtinNames . ("github-workflow" "kanban"))))
    (`("GET" "/user-hooks")
     '((configurable . t)
       (hooks . (((id . "finish-or-ask") (event . "Stop") (description . "Back to work instead of ending.")
                  (userCanDisable . :false) (enabled . t))
                 ((id . "lint") (event . "PostToolUse") (description . "Lint after edits.")
                  (userCanDisable . t) (enabled . t))))))
    (_ nil)))

(defvar scooter-kanban-test--fold-boards nil
  "Whether the board under test starts with its boards folded.")

(defmacro scooter-kanban-test-with-board (&rest body)
  "Run BODY in a kanban buffer on the fake server, requests in `scooter-kanban-test--calls'."
  (declare (indent 0))
  `(let ((scooter-servers '((home :url "https://s.example")))
         (scooter-kanban-test--calls nil)
         (scooter-whoami--cache (make-hash-table :test #'eq))
         (scooter-version--cache (let ((h (make-hash-table :test #'eq))) (puthash 'home "1.6.0" h) h))
         (scooter-kanban-fold-boards scooter-kanban-test--fold-boards)
         (scooter-kanban-fold-last-stage nil))
     (cl-letf (((symbol-function 'scooter-request)
                (lambda (_server method path &optional body)
                  (push (list method path body) scooter-kanban-test--calls)
                  (scooter-kanban-test--reply method path body)))
               ((symbol-function 'scooter-kanban--start-streams) #'ignore))
       (when (get-buffer "*scooter-kanban*") (kill-buffer "*scooter-kanban*"))
       (save-window-excursion
         (scooter-kanban)
         (unwind-protect (with-current-buffer "*scooter-kanban*" ,@body)
           (kill-buffer "*scooter-kanban*"))))))

(defun scooter-kanban-test--goto (text)
  "Put point at the start of the line holding TEXT."
  (goto-char (point-min))
  (search-forward text)
  (beginning-of-line))

(defun scooter-kanban-test--writes ()
  "The non-GET requests, oldest first, minus the refresh's card read."
  (seq-remove (lambda (c) (or (equal (car c) "GET") (string-suffix-p "/cards" (cadr c))))
              (reverse scooter-kanban-test--calls)))

(ert-deftest scooter-kanban-test-renders-stages-and-cards ()
  (scooter-kanban-test-with-board
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "^home  https://s.example  v1.6.0  me@x.com · admin  1 board$" text))
      ;; A card's status rolls up to its stage and board: one waiting, one working.
      (should (string-match-p "^Work  5 cards  ! ●$" text))
      (should-not (string-match-p "gone\\|Unfiled\\|Subagent" text))
      ;; Board order is by position; the board root's card, with no row yet,
      ;; sits at 0 in the first stage.
      (should (string-match-p
               "  Design (3) ●\n    .*Root filed\n.*No status yet · Gates 1\n    .*Write docs\n.*You · 2h ago · Gates 1\n    ● Fix login HIGH dotfiles\n.*PR #4 open, CI green · Agent · 5m ago · Blocked by 1 · Gates 1 · Approve: Sign-off\n"
               text))
      (should (string-match-p "  In progress (1) ◆2 !\n    ! Kanban in Emacs URGENT\n" text))
      (should (string-match-p "  Done (1)\n" text))
      (scooter-kanban-test--goto "In progress (1)")
      (search-forward "!")
      (should (equal (get-text-property (match-beginning 0) 'help-echo) "2 approvals waiting, 1 card"))
      (should (string-match-p "tag    dotfiles  blue" text))
      (should (string-match-p "skill  Repos  board-repos" text)))))

(defun scooter-kanban-test--with-prs (method path body)
  "The fake server's reply, with a merged PR on c1 (Design) and c5 (Done)."
  (let ((reply (scooter-kanban-test--reply method path body)))
    (if (equal (list method path) '("GET" "/conversations"))
        (mapcar (lambda (c)
                  (if (member (alist-get 'id c) '("c1" "c5"))
                      (cons `(links . [((source . "github") (resourceType . "pull_request")
                                        (url . ,(format "https://github.com/o/r/pull/%s" (substring (alist-get 'id c) 1)))
                                        (title . "PR") (state . "merged"))
                                       ((source . "slack") (resourceType . "thread"))])
                            c)
                    c))
                reply)
      reply)))

(ert-deftest scooter-kanban-test-pr-states-and-merged-not-done ()
  (let ((reply (symbol-function 'scooter-kanban-test--with-prs))
        (scooter-link-icons nil))
    (cl-letf (((symbol-function 'scooter-kanban-test--reply)
               (let ((orig (symbol-function 'scooter-kanban-test--reply)))
                 (lambda (m p b)
                   (cl-letf (((symbol-function 'scooter-kanban-test--reply) orig))
                     (funcall reply m p b))))))
      (scooter-kanban-test-with-board
        (let ((text (buffer-substring-no-properties (point-min) (point-max))))
          ;; A card row lists its PRs, not its other links.
          (should (string-match-p "PR #4 open, CI green · #1 · Agent · 5m ago" text))
          ;; Merged but short of Done: the stage and board say so; Done doesn't.
          (should (string-match-p "^Work  5 cards  ! ● merged$" text))
          (should (string-match-p "  Design (3) ● merged\n" text))
          (should (string-match-p "  Done (1)\n" text)))
        (scooter-kanban-test--goto "Fix login")
        (search-forward "#1")
        (should (eq (get-text-property (match-beginning 0) 'font-lock-face) 'scooter-link-merged))
        (goto-char (point-min))
        (search-forward "5 cards  ! ● merged")
        (should (equal (get-text-property (1- (point)) 'help-echo) "1 card with a merged PR, not in Done"))))))

(ert-deftest scooter-kanban-test-details-count-approvals ()
  (clrhash scooter-session--counts)
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Kanban in Emacs")
    (magit-section-show (magit-current-section))
    (should (string-match-p "approvals +2 approvals waiting"
                            (buffer-substring-no-properties (point-min) (point-max))))
    ;; Read once, until the card changes; idle cards aren't read at all.
    (should (= (seq-count (lambda (c) (string-suffix-p "/history" (cadr c))) scooter-kanban-test--calls) 1))))

(ert-deftest scooter-kanban-test-done-blockers-dont-block ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Write docs")
    (pcase-let ((`(,board . ,card) (scooter-kanban-at-point)))
      (should (equal (plist-get card :stage) "s1"))
      (should-not (scooter-kanban-waiting-on board card)))))

(ert-deftest scooter-kanban-test-details-fold-open ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Fix login")
    (magit-section-show (magit-current-section))
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "blocked by +Kanban in Emacs (In progress)" text))
      (should (string-match-p "     description\n       Make the board work.\n       In Emacs.\n" text))
      (should (string-match-p "url +https://s.example/chat/c1" text)))
    ;; A display stretch where the folded text starts would still be drawn,
    ;; indenting the next stage's heading once the card folds closed.
    (let ((body (oref (magit-current-section) content)))
      (should-not (get-text-property body 'display)))))

(ert-deftest scooter-kanban-test-move-right-files-records-and-tells ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Fix login")
    (scooter-kanban-move-right)
    (should (equal (scooter-kanban-test--writes)
                   '(("PUT" "/conversations/c1/folder" ((folderId . "s2")))
                     ("PUT" "/conversations/c1/contrib-api/kanban/card" ((column . "s2") (position . 1)))
                     ("POST" "/conversations/c1/messages"
                      ((text . "I moved this card from **Design** to **In progress** on the \"Work\" board."))))))
    ;; Point stays on the moved card after the redraw.
    (should (equal (scooter-kanban-card-id (cdr (scooter-kanban-at-point))) "c1"))))

(ert-deftest scooter-kanban-test-quiet-moves ()
  (let ((scooter-kanban-announce-moves nil))
    (scooter-kanban-test-with-board
      (scooter-kanban-test--goto "Fix login")
      ;; Past In progress's prompt gate: move anyway.
      (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?m "move anyway"))))
        (scooter-kanban-move "s3"))
      (should-not (seq-find (lambda (c) (string-suffix-p "/messages" (cadr c))) scooter-kanban-test--calls)))))

(ert-deftest scooter-kanban-test-reorder-goes-between-neighbours ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Fix login")
    (scooter-kanban-move-up)
    ;; Above Write docs (1): no refile, no message.
    (should (equal (scooter-kanban-test--writes)
                   '(("PUT" "/conversations/c1/contrib-api/kanban/card" ((column . "s1") (position . 0.5))))))))

(ert-deftest scooter-kanban-test-tied-lane-renumbers ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Fix login")
    (pcase-let* ((`(,board . ,card) (scooter-kanban-at-point))
                 (docs (seq-find (lambda (c) (equal (scooter-kanban-card-id c) "c2")) (plist-get board :cards))))
      ;; Write docs and Root filed both at 0: nothing fits between them.
      (plist-put docs :card nil)
      (setq scooter-kanban-test--calls nil)
      (scooter-kanban-place board card "s1" 1)
      (should (equal (scooter-kanban-test--writes)
                     '(("PUT" "/conversations/c1/contrib-api/kanban/card" ((column . "s1") (position . 1)))
                       ("PUT" "/conversations/c4/contrib-api/kanban/card" ((column . "s1") (position . 2)))))))))

(ert-deftest scooter-kanban-test-tags-split-known-and-new ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Write docs")
    (scooter-kanban-set-tags '("Dotfiles" "emacs" " "))
    (should (equal (scooter-kanban-test--writes)
                   '(("PUT" "/conversations/c2/contrib-api/kanban/card/tags"
                      ((tags . ["t1"]) (board . "b1") (create . ["emacs"]))))))))

(ert-deftest scooter-kanban-test-blockers ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Fix login")
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_p table &rest _)
                 (should (equal (mapcar #'car table) '("Write docs  [Design]" "Root filed  [Design]" "Shipped  [Done]")))
                 "Shipped  [Done]")))
      (scooter-kanban-add-blocker))
    (should (equal (car (scooter-kanban-test--writes))
                   '("PUT" "/conversations/c1/contrib-api/kanban/card/blockers" ((blocked_by . ["c3" "c5"])))))))

(ert-deftest scooter-kanban-test-new-card-files-then-opens-empty ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "In progress (")
    (cl-letf* ((reply (symbol-function 'scooter-request))
               ((symbol-function 'scooter-request)
                (lambda (s method path &optional body)
                  (if (equal (list method path) '("POST" "/conversations"))
                      (progn (push (list method path body) scooter-kanban-test--calls) '((id . "new1")))
                    (funcall reply s method path body))))
               (opened nil)
               ((symbol-function 'scooter-kanban-show-conversation) (lambda (&rest args) (setq opened args))))
      (scooter-kanban-new)
      (should (equal opened '(home "new1" t "New conversation"))))
    (should (equal (scooter-kanban-test--writes)
                   '(("POST" "/conversations" nil)
                     ("PUT" "/conversations/new1/folder" ((folderId . "s2")))
                     ("PUT" "/conversations/new1/contrib-api/kanban/card" ((column . "s2") (position . 1))))))))

(ert-deftest scooter-kanban-test-add-stage-after-point ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Design (")
    (scooter-kanban-add-stage "Review")
    (should (equal (car (scooter-kanban-test--writes))
                   '("PUT" "/contrib-api/kanban/boards/b1"
                     ((stages . [((id . "s1") (name . "Design")) ((name . "Review"))
                                 ((id . "s2") (name . "In progress")) ((id . "s3") (name . "Done"))])
                      (tags . [((id . "t1") (name . "dotfiles") (color . "blue"))])
                      (skills . [((id . "k1") (name . "Repos") (body . "Use the fork."))])
                      (gates . [((id . "g1") (stage . "s2") (direction . "enter") (kind . "approval")
                                 (name . "Sign-off") (prompt . "") (skill . ""))
                                ((id . "g2") (stage . "s2") (direction . "leave") (kind . "prompt")
                                 (name . "Unit tests") (prompt . "Run just ci.") (skill . "k1"))])))))))

(ert-deftest scooter-kanban-test-stage-reorder-and-tag-color ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Done (")
    (scooter-kanban-stage-left)
    (should (equal (mapcar (lambda (s) (alist-get 'id s))
                           (alist-get 'stages (nth 2 (car (scooter-kanban-test--writes)))))
                   '("s1" "s3" "s2")))
    (setq scooter-kanban-test--calls nil)
    (scooter-kanban-test--goto "tag    dotfiles")
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "red")))
      (scooter-kanban-color-tag))
    (should (equal (alist-get 'tags (nth 2 (car (scooter-kanban-test--writes))))
                   [((color . "red") (id . "t1") (name . "dotfiles"))]))))

(ert-deftest scooter-kanban-test-conversation-commands-act-on-cards ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Fix login")
    (cl-letf (((symbol-function 'scooter-agent-shell-conversation) #'ignore))
      (should (equal (scooter-conversation-target) '(home "c1"))))
    ;; The list's star redraws this buffer, not a list.
    (scooter-list-star)
    (should (equal (car (scooter-kanban-test--writes))
                   '("PATCH" "/conversations/c1/starred" ((starred . t)))))
    (should (derived-mode-p 'scooter-kanban-mode))
    (should (string-match-p "^Work  5 cards  ! ●$" (buffer-string)))))

(ert-deftest scooter-kanban-test-goto-card-from-a-shell ()
  (scooter-kanban-test-with-board
    (scooter-kanban (list 'home "c3"))
    (should (equal (scooter-kanban-card-id (cdr (scooter-kanban-at-point))) "c3"))))

(ert-deftest scooter-kanban-test-open-uses-another-window ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Write docs")
    (let (shown)
      (cl-letf (((symbol-function 'scooter-open)
                 (lambda (server id)
                   (setq shown (list server id agent-shell-display-action))
                   (pop-to-buffer (get-buffer-create "*fake shell*") agent-shell-display-action))))
        (delete-other-windows)
        (scooter-kanban-visit)
        (should (equal (butlast shown) '(home "c2")))
        (should (equal (nth 2 shown) scooter-kanban-display-action))
        (should (equal (buffer-name) "*fake shell*"))
        (should (get-buffer-window "*scooter-kanban*"))
        (kill-buffer "*fake shell*")))))

(ert-deftest scooter-kanban-test-not-enabled ()
  (let ((scooter-servers '((home :url "https://s.example"))))
    (cl-letf (((symbol-function 'scooter-request)
               (lambda (&rest _) (signal 'scooter-http-error '("GET /contrib-api/kanban/boards: 404 {}")))))
      (should (equal (scooter-kanban--fetch 'home)
                     "The kanban board needs the `kanban' contrib, which home doesn't enable")))))

(ert-deftest scooter-kanban-test-hidden-buffer-refreshes-when-shown ()
  (scooter-kanban-test-with-board
    (setq scooter-kanban--stale t)
    (setq scooter-kanban-test--calls nil)
    (scooter-kanban--shown (selected-window))
    (should scooter-kanban-test--calls)
    (should-not scooter-kanban--stale)))

;;; scooter-kanban-test.el ends here

(defmacro scooter-kanban-test-with-tabs (&rest body)
  "Run BODY on the board with cards opening in tabs, `scooter-open' faked."
  (declare (indent 0))
  `(scooter-kanban-test-with-board
     (require 'agent-shell)
     (let ((scooter-kanban-open-in 'tab)
           (opened nil))
       (cl-letf (((symbol-function 'scooter-open)
                  (lambda (server id)
                    (push (list server id) opened)
                    (let ((buf (get-buffer-create (format "*fake shell %s*" id))))
                      (with-current-buffer buf
                        (setq-local scooter-kanban-test--conversation (list server id)))
                      (display-buffer buf agent-shell-display-action)
                      buf)))
                 ((symbol-function 'scooter-kanban--shell)
                  (lambda (server id) (get-buffer (format "*fake shell %s*" id))))
                 ((symbol-function 'scooter-kanban--shell-buffer-p)
                  (lambda (buf) (string-prefix-p "*fake shell" (buffer-name buf))))
                 ((symbol-function 'agent-shell-subscribe-to) #'ignore))
         (tab-bar-mode 1)
         (switch-to-buffer "*scooter-kanban*")
         (delete-other-windows)
         (unwind-protect (progn ,@body)
           (let ((scooter-kanban--closing t))
             (dolist (b (match-buffers "\\`\\*fake shell")) (kill-buffer b)))
           (while (cdr (funcall tab-bar-tabs-function)) (tab-bar-close-tab))
           (tab-bar-mode -1))))))

(defvar-local scooter-kanban-test--conversation nil)

(defun scooter-kanban-test--tab-names ()
  (mapcar (lambda (tab) (alist-get 'name tab)) (funcall tab-bar-tabs-function)))

(ert-deftest scooter-kanban-test-tabs-open-and-reuse ()
  (scooter-kanban-test-with-tabs
    (scooter-kanban-test--goto "Write docs")
    (scooter-kanban-visit)
    ;; Its own tab, named after the card, showing only the chat.
    (should (equal (buffer-name) "*fake shell c2*"))
    (should (one-window-p t))
    (should (equal (alist-get 'name (tab-bar--current-tab)) "Write docs"))
    (should (= (length (funcall tab-bar-tabs-function)) 2))
    ;; Opening it again from the board switches to that tab, no new one.
    (tab-bar-switch-to-recent-tab)
    (should (eq (window-buffer) (get-buffer "*scooter-kanban*")))
    (scooter-kanban-test--goto "Write docs")
    (scooter-kanban-visit)
    (should (equal (buffer-name) "*fake shell c2*"))
    (should (= (length (funcall tab-bar-tabs-function)) 2))
    (should (equal opened '((home "c2"))))))

(ert-deftest scooter-kanban-test-tabs-display-stays-on-board ()
  (scooter-kanban-test-with-tabs
    (scooter-kanban-test--goto "Fix login")
    (scooter-kanban-display)
    (should (eq (window-buffer) (get-buffer "*scooter-kanban*")))
    (should (member "Fix login" (scooter-kanban-test--tab-names)))))

(ert-deftest scooter-kanban-test-tabs-close-together ()
  (scooter-kanban-test-with-tabs
    ;; Closing the tab kills its shell.
    (scooter-kanban-test--goto "Write docs")
    (scooter-kanban-visit)
    (tab-bar-close-tab)
    (should-not (get-buffer "*fake shell c2*"))
    (should (equal (scooter-kanban-test--tab-names) (list (alist-get 'name (tab-bar--current-tab)))))
    ;; Killing the shell closes its tab, here and in the background.
    (scooter-kanban-test--goto "Fix login")
    (scooter-kanban-visit)
    (kill-buffer "*fake shell c1*")
    (should (= (length (funcall tab-bar-tabs-function)) 1))
    (should (eq (window-buffer) (get-buffer "*scooter-kanban*")))
    (set-buffer (window-buffer))
    (scooter-kanban-test--goto "Write docs")
    (scooter-kanban-display)
    (kill-buffer "*fake shell c2*")
    (should (= (length (funcall tab-bar-tabs-function)) 1))))

(ert-deftest scooter-kanban-test-tabs-board-from-shell ()
  (scooter-kanban-test-with-tabs
    (scooter-kanban-test--goto "Write docs")
    (scooter-kanban-visit)
    ;; From the chat, the board comes back in its tab with point on the card.
    (scooter-kanban (list 'home "c2"))
    (should (eq (window-buffer) (get-buffer "*scooter-kanban*")))
    (should (= (length (funcall tab-bar-tabs-function)) 2))
    (should (equal (scooter-kanban-card-id (cdr (scooter-kanban-at-point))) "c2"))
    ;; Stepping through cards peeks in a window, opening no tabs.
    (scooter-kanban-next-card)
    (should (= (length (funcall tab-bar-tabs-function)) 2))))

(ert-deftest scooter-kanban-test-fold-levels ()
  ;; Board, stage and card are levels 2, 3 and 4: each folds to show the next.
  (scooter-kanban-test-with-board
    (cl-flet ((shown (text) (progn (goto-char (point-min)) (search-forward text)
                                   (not (invisible-p (match-beginning 0))))))
      (magit-section-show-level-2-all)
      (should (shown "Work  5 cards"))
      (should-not (shown "  Design (3)"))
      (magit-section-show-level-3-all)
      (should (shown "  Design (3)"))
      (should-not (shown "Write docs"))
      (magit-section-show-level-4-all)
      (should (shown "Write docs"))
      (scooter-kanban-test--goto "Write docs")
      (should (oref (magit-current-section) hidden)))))

(ert-deftest scooter-kanban-test-folds-hide-rows-and-survive-refresh ()
  ;; Folding hides the rows, not just marks the section; a redraw keeps
  ;; each fold as the user left it; every foldable heading bears its mark.
  (let ((magit-section-visibility-indicators '((magit-fringe-bitmap> . magit-fringe-bitmapv) (?> . ?v))))
    (scooter-kanban-test-with-board
      (cl-flet ((hidden-p (text) (progn (goto-char (point-min)) (search-forward text)
                                        (invisible-p (match-beginning 0))))
                (marked-p (text) (progn (scooter-kanban-test--goto text)
                                        (seq-some (lambda (o) (overlay-get o 'magit-vis-indicator))
                                                  (overlays-in (point) (line-end-position))))))
        ;; Hooks start folded, and folded means out of sight.
        (should (hidden-p "finish-or-ask"))
        (should (marked-p "Hooks  2"))
        (should (marked-p "Design (3)"))
        (should (marked-p "Write docs"))
        (should-not (marked-p "E edits"))
        (scooter-kanban-test--goto "Design (3)")
        (magit-section-toggle (magit-current-section))
        (should (hidden-p "Write docs"))
        (scooter-kanban-refresh)
        (should (hidden-p "Write docs"))
        (should (marked-p "Design (3)"))
        (scooter-kanban-test--goto "Design (3)")
        (magit-section-toggle (magit-current-section))
        (should-not (hidden-p "Write docs"))
        (scooter-kanban-refresh)
        (should-not (hidden-p "Write docs"))))))

(ert-deftest scooter-kanban-test-boards-start-folded ()
  (let ((scooter-kanban-test--fold-boards t))
    (scooter-kanban-test-with-board
      (cl-flet ((hidden-p (text) (progn (goto-char (point-min)) (search-forward text)
                                        (invisible-p (match-beginning 0)))))
        (should-not (hidden-p "Work  5 cards"))
        (should (hidden-p "Design (3)"))
        ;; From a shell, the board opens on its card, unfolding what holds it.
        (scooter-kanban (list 'home "c2"))
        (should (equal (scooter-kanban-card-id (cdr (scooter-kanban-at-point))) "c2"))
        (should-not (hidden-p "Design (3)"))
        ;; Unfolded once, it stays so when the board redraws.
        (scooter-kanban-refresh)
        (should-not (hidden-p "Design (3)"))))))

;;;; Personal skills and hooks

(defun scooter-kanban-test--edit-buffer (name)
  "The edit buffer NAME, which the last command popped up."
  (or (get-buffer name) (ert-fail (format "no buffer %s" name))))

(ert-deftest scooter-kanban-test-renders-user-skills-and-hooks ()
  (scooter-kanban-test-with-board
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      ;; After the boards: each server's own skills, then its hooks.
      (should (string-match-p "E edits stages, tags, skills and gates\n\nSkills  2\n  ● acme-conventions\n    Use in acme/app.\n" text))
      (should (string-match-p "  ○ github-workflow  disabled  replaces a built-in\n    Old notes.\n" text))
      (should (string-match-p "Hooks  2\n  ● finish-or-ask  Stop  required\n    Back to work instead of ending.\n  ● lint  PostToolUse\n" text)))
    ;; Hooks start folded; skills don't.
    (scooter-kanban-test--goto "Hooks  2")
    (should (oref (magit-current-section) hidden))
    (scooter-kanban-test--goto "Skills  2")
    (should-not (oref (magit-current-section) hidden))))

(ert-deftest scooter-kanban-test-user-sections-follow-the-server ()
  (let ((replies (symbol-function 'scooter-kanban-test--reply)))
    (cl-letf (((symbol-function 'scooter-kanban-test--reply)
               (lambda (method path body)
                 (pcase path
                   ("/user-skills" (signal 'scooter-http-error '("GET /user-skills: 501 {}")))
                   ("/user-hooks" (signal 'scooter-http-error '("GET /user-hooks: 404 {}")))
                   (_ (funcall replies method path body))))))
      (scooter-kanban-test-with-board
        (let ((text (buffer-substring-no-properties (point-min) (point-max))))
          (should (string-match-p "Skills\n  Personal skills: not configured on this server\n" text))
          (should-not (string-match-p "Hooks" text)))))))

(ert-deftest scooter-kanban-test-new-user-skill-is-a-file ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "home  https")
    (scooter-kanban-new-user-skill (scooter-kanban-server-at-point))
    (with-current-buffer (scooter-kanban-test--edit-buffer "*scooter-skill: new@home*")
      (should (equal (buffer-string) "---\nname: \ndescription: \nenabled: true\n---\n\n"))
      (erase-buffer)
      (insert "---\nname: acme-release\ndescription: Shipping acme/app.\nenabled: true\n---\n\n# Release\n\nTag it.\n")
      (scooter-kanban-text-save))
    (should-not (get-buffer "*scooter-skill: new@home*"))
    (should (equal (scooter-kanban-test--writes)
                   '(("POST" "/user-skills"
                      ((name . "acme-release") (description . "Shipping acme/app.")
                       (body . "# Release\n\nTag it.") (enabled . t))))))))

(ert-deftest scooter-kanban-test-new-user-skill-needs-its-front-matter ()
  (scooter-kanban-test-with-board
    (scooter-kanban-new-user-skill 'home)
    (with-current-buffer (scooter-kanban-test--edit-buffer "*scooter-skill: new@home*")
      (unwind-protect
          (progn
            (erase-buffer)
            (insert "---\nname: \ndescription: Shipping.\n---\nBody")
            (should-error (scooter-kanban-text-save) :type 'user-error)
            (erase-buffer)
            (insert "Just a body")
            (should-error (scooter-kanban-text-save) :type 'user-error)
            ;; The buffer stays, with its text, for another try.
            (should (equal (buffer-string) "Just a body")))
        (kill-buffer)))
    (should-not (scooter-kanban-test--writes))))

(ert-deftest scooter-kanban-test-edit-user-skill-at-point ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "github-workflow")
    (scooter-kanban-edit-at-point)
    (with-current-buffer (scooter-kanban-test--edit-buffer "*scooter-skill: github-workflow@home*")
      (should (equal (buffer-string)
                     "---\nname: github-workflow\ndescription: Old notes.\nenabled: false\n---\n\nPush to main."))
      (goto-char (point-max))
      (insert " Never.")
      (scooter-kanban-text-save))
    (should (equal (scooter-kanban-test--writes)
                   '(("PATCH" "/user-skills/u2"
                      ((name . "github-workflow") (description . "Old notes.")
                       (body . "Push to main. Never.") (enabled . :json-false))))))))

(ert-deftest scooter-kanban-test-toggle-user-skill-and-hook ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "github-workflow")
    (scooter-kanban-toggle)
    (should (equal (scooter-kanban-test--writes)
                   '(("PATCH" "/user-skills/u2" ((enabled . t))))))
    (setq scooter-kanban-test--calls nil)
    (scooter-kanban-test--goto "lint  PostToolUse")
    (scooter-kanban-visit)
    (should (equal (scooter-kanban-test--writes)
                   '(("PATCH" "/user-hooks/lint" ((enabled . :json-false))))))
    (setq scooter-kanban-test--calls nil)
    (scooter-kanban-test--goto "finish-or-ask")
    (should-error (scooter-kanban-toggle) :type 'user-error)
    (should-not (scooter-kanban-test--writes))
    (scooter-kanban-test--goto "Write docs")
    (should-error (scooter-kanban-toggle) :type 'user-error)))

(ert-deftest scooter-kanban-test-delete-user-skill ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "acme-conventions")
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (scooter-kanban-delete-user-skill))
    (should (equal (scooter-kanban-test--writes) '(("DELETE" "/user-skills/u1" nil))))))

(ert-deftest scooter-kanban-test-board-skill-edits-as-a-file ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "skill  Repos")
    (scooter-kanban-edit-at-point)
    (with-current-buffer (scooter-kanban-test--edit-buffer "*scooter-skill: Repos (Work)*")
      (should (equal (buffer-string) "---\nname: Repos\n---\n\nUse the fork."))
      (erase-buffer)
      (insert "---\nname: Repositories\n---\nUse the fork, always.")
      (scooter-kanban-text-save))
    (should (equal (alist-get 'skills (nth 2 (car (scooter-kanban-test--writes))))
                   [((body . "Use the fork, always.") (name . "Repositories") (id . "k1"))]))
    (setq scooter-kanban-test--calls nil)
    (scooter-kanban-test--goto "Work  5 cards")
    (scooter-kanban-add-skill)
    (with-current-buffer (scooter-kanban-test--edit-buffer "*scooter-skill: new (Work)*")
      (erase-buffer)
      (insert "---\nname: Shipping\n---\nOpen a PR.")
      (scooter-kanban-text-save))
    (should (equal (alist-get 'skills (nth 2 (car (scooter-kanban-test--writes))))
                   [((id . "k1") (name . "Repos") (body . "Use the fork.")) ((name . "Shipping") (body . "Open a PR."))]))))

(ert-deftest scooter-kanban-test-front-matter-round-trips ()
  (should (equal (scooter-kanban-edit-parse "---\nname: a-b\ndescription: When x: y.\nenabled: false\n---\n\n# A\n\nBody.\n")
                 '((("name" . "a-b") ("description" . "When x: y.") ("enabled" . "false")) . "# A\n\nBody.")))
  (should (equal (scooter-kanban-edit-parse "---\n---\nBody") '(nil . "Body")))
  (should (equal (scooter-kanban-edit-parse "No front matter\n") '(nil . "No front matter")))
  (should (equal (scooter-kanban-edit-parse "---\nname: only\n---") '((("name" . "only")) . "")))
  (should (equal (scooter-kanban-edit-front-matter '(("name" . "x") ("enabled" . "true")))
                 "---\nname: x\nenabled: true\n---\n\n"))
  (should (scooter-kanban-edit-true-p nil))
  (should (scooter-kanban-edit-true-p "True"))

  (should-not (scooter-kanban-edit-true-p " false ")))

;;;; Opening while not signed in

(ert-deftest scooter-kanban-test-cancelled-first-open-starts-over ()
  ;; C-g during the first fetch (a sign-in wait): no empty board is left
  ;; behind, and the next open fetches again.
  (let ((scooter-servers '((home :url "https://s.example")))
        (calls 0))
    (cl-letf (((symbol-function 'scooter-request)
               (lambda (_server method path &optional body)
                 (cl-incf calls)
                 (if (= calls 1) (signal 'quit nil) (scooter-kanban-test--reply method path body))))
              ((symbol-function 'scooter-kanban--start-streams) #'ignore))
      (when (get-buffer "*scooter-kanban*") (kill-buffer "*scooter-kanban*"))
      (save-window-excursion
        ;; `should-error' handles `error' only; `quit' isn't one.
        (should (eq (condition-case nil (progn (scooter-kanban) 'returned) (quit 'quit)) 'quit))
        (should-not (get-buffer "*scooter-kanban*"))
        (scooter-kanban)
        (unwind-protect
            (with-current-buffer "*scooter-kanban*"
              (should (> calls 1))
              (should (save-excursion (goto-char (point-min)) (search-forward "Fix login" nil t))))
          (kill-buffer "*scooter-kanban*"))))))

(ert-deftest scooter-kanban-test-failed-open-retries-on-the-next-open ()
  ;; A sign-in that timed out shows its error; the next open fetches again.
  (let ((scooter-servers '((home :url "https://s.example")))
        (fail t))
    (cl-letf (((symbol-function 'scooter-request)
               (lambda (_server method path &optional body)
                 (if fail
                     (user-error "Scooter[home]: sign-in not finished after 300 seconds")
                   (scooter-kanban-test--reply method path body))))
              ((symbol-function 'scooter-kanban--start-streams) #'ignore))
      (when (get-buffer "*scooter-kanban*") (kill-buffer "*scooter-kanban*"))
      (save-window-excursion
        (scooter-kanban)
        (unwind-protect
            (progn
              (with-current-buffer "*scooter-kanban*"
                (should scooter-kanban--failed)
                (should (save-excursion (goto-char (point-min)) (search-forward "not finished" nil t))))
              (setq fail nil)
              (scooter-kanban)
              (with-current-buffer "*scooter-kanban*"
                (should-not scooter-kanban--failed)
                (should (save-excursion (goto-char (point-min)) (search-forward "Fix login" nil t)))))
          (kill-buffer "*scooter-kanban*"))))))

(ert-deftest scooter-kanban-test-streams-and-timers-never-sign-in ()
  ;; Change streams and the refreshes they trigger run with auth quiet:
  ;; not being signed in is no reason to open the sign-in page.
  (scooter-kanban-test-with-board
    (let (quiet)
      (unwind-protect
          (progn
            (cl-letf (((symbol-function 'scooter-http-stream)
                       (lambda (&rest _) (push scooter-auth-quiet quiet) (error "down"))))
              (scooter-kanban--follow (current-buffer) 'home)
              (should (equal quiet '(t)))
              ;; A stream that couldn't start is tried again later.
              (should (seq-some (lambda (timer) (eq (timer--function timer) #'scooter-kanban--follow))
                                timer-list)))
            (setq quiet nil)
            (cl-letf (((symbol-function 'scooter-kanban-refresh)
                       (lambda () (push scooter-auth-quiet quiet))))
              (setq scooter-kanban--stale t)
              (scooter-kanban--shown (selected-window))
              (should (equal quiet '(t)))))
        (cancel-function-timers #'scooter-kanban--follow)))))


;;;; Gates

(ert-deftest scooter-kanban-test-renders-gates ()
  (scooter-kanban-test-with-board
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "  Tags, skills and gates (1, 1, 2)\n" text))
      (should (string-match-p "    gate   Sign-off  entering In progress  approval  added by you\n" text))
      (should (string-match-p
               "    gate   Unit tests  leaving In progress  prompt  follows board-repos  added by an agent\n           Run just ci.\n"
               text)))
    ;; The stage's mark names its gates.
    (scooter-kanban-test--goto "In progress (1)")
    (search-forward "◆2")
    (should (equal (get-text-property (match-beginning 0) 'help-echo)
                   "entering: Sign-off\nleaving: Unit tests"))
    ;; A gate's prompt folds beneath it.
    (scooter-kanban-test--goto "gate   Unit tests")
    (should (oref (magit-current-section) hidden))
    (should (equal (oref (magit-current-section) value) "g2"))))

(ert-deftest scooter-kanban-test-card-details-show-gate-answers ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Fix login")
    (magit-section-show (magit-current-section))
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p
               (concat "     gates to move on\n"
                       "       Sign-off  Waiting for you · 3m ago  entering In progress; your approval\n"
                       "         Ready for review.\n"
                       "       Unit tests  Failed by agent · 10m ago  leaving In progress; follows board-repos\n"
                       "         2 tests fail.\n")
               text)))))

(ert-deftest scooter-kanban-test-gated-move-asks-the-agent ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Kanban in Emacs")
    (let (asked)
      (cl-letf (((symbol-function 'read-multiple-choice)
                 (lambda (prompt &rest _) (setq asked prompt) '(?a "ask the agent"))))
        (scooter-kanban-move-right))
      (should (string-match-p "must pass \"Unit tests\" to reach Done" asked)))
    ;; The agent makes the move: nothing filed, recorded or announced here.
    (should (equal (scooter-kanban-test--writes)
                   '(("POST" "/conversations/c3/contrib-api/kanban/card/request" ((column . "s3"))))))))

(ert-deftest scooter-kanban-test-gated-move-anyway-or-cancel ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Kanban in Emacs")
    (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?q "cancel"))))
      (should-error (scooter-kanban-move-right) :type 'user-error))
    (should-not (scooter-kanban-test--writes))
    (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?m "move anyway"))))
      (scooter-kanban-move-right))
    (should (equal (car (scooter-kanban-test--writes)) '("PUT" "/conversations/c3/folder" ((folderId . "s3")))))))

(ert-deftest scooter-kanban-test-ungated-move-doesnt-ask ()
  ;; Design to In progress passes only Sign-off, an approval: no prompt to run.
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Write docs")
    (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) (ert-fail "asked"))))
      (scooter-kanban-move-right))
    (should (equal (car (scooter-kanban-test--writes)) '("PUT" "/conversations/c2/folder" ((folderId . "s2")))))))

(ert-deftest scooter-kanban-test-refused-request-says-why ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Kanban in Emacs")
    (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?a "ask the agent")))
              ((symbol-function 'scooter-request)
               (lambda (_server method path &optional _body)
                 (signal 'scooter-http-error
                         (list (format "%s %s: 503 {\"detail\":\"kanban can't message this conversation's agent\"}"
                                       method path))))))
      (should (equal (cadr (should-error (scooter-kanban-move-right) :type 'user-error))
                     "Could not ask the agent: kanban can't message this conversation's agent")))))

(ert-deftest scooter-kanban-test-error-detail ()
  (should (equal (scooter-kanban-error-detail
                  '(scooter-http-error "PUT /x: 400 {\"detail\":\"the gate `A \\\"b\\\"` needs a prompt\"}"))
                 "the gate `A \"b\"` needs a prompt"))
  (should (equal (scooter-kanban-error-detail '(scooter-http-error "GET /x: 502 Bad gateway"))
                 "GET /x: 502 Bad gateway")))

(ert-deftest scooter-kanban-test-approve-and-reject-gates ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Fix login")
    (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?y "approve")))
              ((symbol-function 'read-string) (lambda (&rest _) "LGTM")))
      (call-interactively #'scooter-kanban-decide-gate))
    (should (equal (scooter-kanban-test--writes)
                   '(("PUT" "/conversations/c1/contrib-api/kanban/gates/g1"
                      ((decision . "approve") (comment . "LGTM"))))))
    (setq scooter-kanban-test--calls nil)
    (scooter-kanban-test--goto "Fix login")
    ;; A rejection says why, for the agent.
    (cl-letf (((symbol-function 'read-multiple-choice) (lambda (&rest _) '(?n "reject")))
              ((symbol-function 'read-string) (lambda (&rest _) " ")))
      (should-error (call-interactively #'scooter-kanban-decide-gate) :type 'user-error))
    (should-not (scooter-kanban-test--writes))
    ;; In progress's card owes no approval to move on.
    (scooter-kanban-test--goto "Kanban in Emacs")
    (should-error (call-interactively #'scooter-kanban-decide-gate) :type 'user-error)))

(defun scooter-kanban-test--saved-gates ()
  "The gates the last board save sent."
  (alist-get 'gates (nth 2 (car (last (scooter-kanban-test--writes))))))

(ert-deftest scooter-kanban-test-add-gate-as-a-file ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Design (3)")
    (scooter-kanban-add-gate)
    (with-current-buffer (scooter-kanban-test--edit-buffer "*scooter-gate: new (Work)*")
      (should (equal (buffer-string)
                     "---\nname: \nstage: Design\ndirection: leave\nkind: prompt\nskill: \n---\n\n"))
      (erase-buffer)
      (insert "---\nname: Design doc\nstage: design\ndirection: leave\nkind: prompt\nskill: \n---\nLink the doc.")
      (scooter-kanban-text-save))
    (should (equal (aref (scooter-kanban-test--saved-gates) 2)
                   '((stage . "s1") (direction . "leave") (kind . "prompt")
                     (name . "Design doc") (prompt . "Link the doc.") (skill . ""))))))

(ert-deftest scooter-kanban-test-gate-file-checks-its-fields ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "Design (3)")
    (scooter-kanban-add-gate)
    (with-current-buffer (scooter-kanban-test--edit-buffer "*scooter-gate: new (Work)*")
      (dolist (bad '("---\nname: X\nstage: Nowhere\ndirection: leave\nkind: prompt\nskill: \n---\nDo it."
                     "---\nname: X\nstage: Design\ndirection: sideways\nkind: prompt\nskill: \n---\nDo it."
                     "---\nname: X\nstage: Design\ndirection: leave\nkind: prompt\nskill: \n---\n"
                     "---\nname: X\nstage: Design\ndirection: leave\nkind: prompt\nskill: Nope\n---\nDo it."))
        (erase-buffer)
        (insert bad)
        (should-error (scooter-kanban-text-save) :type 'user-error))
      (set-buffer-modified-p nil)
      (kill-buffer))
    (should-not (scooter-kanban-test--writes))))

(ert-deftest scooter-kanban-test-edit-gate-at-point ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "gate   Unit tests")
    (scooter-kanban-edit-at-point)
    (with-current-buffer (scooter-kanban-test--edit-buffer "*scooter-gate: Unit tests (Work)*")
      (should (equal (buffer-string)
                     "---\nname: Unit tests\nstage: In progress\ndirection: leave\nkind: prompt\nskill: Repos\n---\n\nRun just ci."))
      (erase-buffer)
      ;; An approval drops the prompt and skill.
      (insert "---\nname: QA\nstage: Done\ndirection: enter\nkind: approval\nskill: Repos\n---\nRun just ci.")
      (scooter-kanban-text-save))
    (should (equal (aref (scooter-kanban-test--saved-gates) 1)
                   '((id . "g2") (stage . "s3") (direction . "enter") (kind . "approval")
                     (name . "QA") (prompt . "") (skill . ""))))))

(ert-deftest scooter-kanban-test-reorder-and-delete-gates ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "gate   Unit tests")
    (scooter-kanban-gate-up)
    (should (equal (mapcar (lambda (g) (alist-get 'id g)) (scooter-kanban-test--saved-gates)) '("g2" "g1")))
    (setq scooter-kanban-test--calls nil)
    (scooter-kanban-test--goto "gate   Sign-off")
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (scooter-kanban-delete-gate))
    (should (equal (mapcar (lambda (g) (alist-get 'id g)) (scooter-kanban-test--saved-gates)) '("g2")))))

(ert-deftest scooter-kanban-test-gates-go-with-their-stage ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "In progress (1)")
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (scooter-kanban-delete-stage))
    (should (equal (scooter-kanban-test--saved-gates) []))))

(ert-deftest scooter-kanban-test-refused-save-says-why ()
  (scooter-kanban-test-with-board
    (scooter-kanban-test--goto "gate   Sign-off")
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
              ((symbol-function 'scooter-request)
               (lambda (_server method path &optional _body)
                 (signal 'scooter-http-error
                         (list (format "%s %s: 400 {\"detail\":\"the gate `Sign-off` follows a skill this board doesn't have\"}"
                                       method path))))))
      (should (equal (cadr (should-error (scooter-kanban-delete-gate) :type 'user-error))
                     "Could not save the board: the gate `Sign-off` follows a skill this board doesn't have")))))

;;; scooter-kanban-test.el ends here
