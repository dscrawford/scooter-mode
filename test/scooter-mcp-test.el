;;; scooter-mcp-test.el --- Tests for the MCP servers buffer  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter)
(require 'scooter-mcp)

(setq auth-sources nil)

(defvar scooter-mcp-test--calls nil
  "Requests the fake server got, newest first, as (METHOD PATH BODY).")

(defvar scooter-mcp-test--servers nil
  "The fake server's list of added MCP servers.")

(defconst scooter-mcp-test--catalog
  '(((name . "fetch") (kind . "pypi") (spec . "mcp-server-fetch") (description . "Fetch a URL and read it as markdown"))
    ((name . "filesystem") (kind . "npm") (spec . "@modelcontextprotocol/server-filesystem")
     (args . ("/workspace")) (description . "File access scoped to /workspace"))
    ((name . "playwright") (kind . "nixpkgs") (spec . "playwright-mcp") (description . "Browser automation"))))

(defconst scooter-mcp-test--registry
  '(((registry_name . "io.github.acme/notes") (kind . "npm") (spec . "@acme/notes-mcp")
     (description . "Notes") (needs_api_key . :false))
    ((registry_name . "io.github.acme/paid") (kind . "pypi") (spec . "paid-mcp")
     (description . "Paid search") (needs_api_key . t))
    ;; Already in the catalog, so the buffer leaves it out.
    ((registry_name . "io.github.mcp/fetch") (kind . "pypi") (spec . "mcp-server-fetch")
     (description . "Fetch") (needs_api_key . :false))))

(defun scooter-mcp-test--reply (method path body)
  "The fake server's reply to METHOD PATH with BODY, keeping its servers."
  (pcase (list method path)
    (`("GET" "/contrib-api/mcpservers/servers") `((servers . ,scooter-mcp-test--servers)))
    (`("GET" "/contrib-api/mcpservers/catalog") `((servers . ,scooter-mcp-test--catalog)))
    (`("GET" ,(rx "/contrib-api/mcpservers/registry?q=" (+ anything))) `((servers . ,scooter-mcp-test--registry)))
    (`("POST" "/contrib-api/mcpservers/servers")
     (let ((srv (append `((id . ,(format "id%d" (length scooter-mcp-test--servers))))
                        (mapcar (lambda (kv) (if (eq (car kv) 'args) (cons 'args (append (cdr kv) nil)) kv)) body)
                        '((enabled . t)))))
       (setq scooter-mcp-test--servers (append scooter-mcp-test--servers (list srv)))
       `((server . ,srv))))
    (`("PATCH" ,(rx "/contrib-api/mcpservers/servers/" (let id (+ alnum))))
     (let ((srv (seq-find (lambda (s) (equal (alist-get 'id s) id)) scooter-mcp-test--servers)))
       (setf (alist-get 'enabled srv) (eq (alist-get 'enabled body) t))
       `((server . ,srv))))
    (`("DELETE" ,(rx "/contrib-api/mcpservers/servers/" (let id (+ alnum))))
     (setq scooter-mcp-test--servers
           (seq-remove (lambda (s) (equal (alist-get 'id s) id)) scooter-mcp-test--servers))
     `((deleted . ,id)))))

(defmacro scooter-mcp-test-with-buffer (&rest body)
  "Run BODY in an MCP servers buffer on the fake server."
  (declare (indent 0))
  `(let ((scooter-servers '((home :url "https://s.example")))
         (scooter-mcp-test--calls nil)
         (scooter-mcp-test--servers
          (list (list '(id . "s1") '(name . "fetch") '(kind . "pypi") '(spec . "mcp-server-fetch")
                      '(args) '(enabled . t)))))
     (cl-letf (((symbol-function 'scooter-request)
                (lambda (_server method path &optional body)
                  (push (list method path body) scooter-mcp-test--calls)
                  (scooter-mcp-test--reply method path body))))
       (when (get-buffer "*scooter-mcp: home*") (kill-buffer "*scooter-mcp: home*"))
       (save-window-excursion
         (scooter-mcp-servers 'home)
         (unwind-protect (with-current-buffer "*scooter-mcp: home*" ,@body)
           (kill-buffer "*scooter-mcp: home*"))))))

(defun scooter-mcp-test--text ()
  "The buffer's text."
  (buffer-substring-no-properties (point-min) (point-max)))

(defun scooter-mcp-test--goto (text)
  "Put point at the start of the line holding TEXT."
  (goto-char (point-min))
  (search-forward text)
  (beginning-of-line))

(defun scooter-mcp-test--writes ()
  "The non-GET requests, oldest first."
  (seq-remove (lambda (c) (equal (car c) "GET")) (reverse scooter-mcp-test--calls)))

(ert-deftest scooter-mcp-test-renders-servers-and-catalog ()
  (scooter-mcp-test-with-buffer
    (let ((text (scooter-mcp-test--text)))
      (should (string-match-p "^MCP servers on home  https://s.example$" text))
      (should (string-match-p "within a couple of minutes" text))
      (should (string-match-p "^Servers (1)\n  fetch  PyPI  enabled\n    mcp-server-fetch\n" text))
      ;; The catalog row you added says so; the others show how they run.
      (should (string-match-p "^Catalog (3)\n  fetch  PyPI  added\n    Fetch a URL and read it as markdown\n" text))
      (should (string-match-p "  filesystem  npm\n.*\n    @modelcontextprotocol/server-filesystem /workspace\n" text))
      (should (string-match-p "  playwright  nixpkgs\n" text))
      (should (string-match-p "^Registry\n  `s' searches the MCP registry" text)))))

(ert-deftest scooter-mcp-test-search-drops-catalog-rows ()
  (scooter-mcp-test-with-buffer
    (scooter-mcp-search "  Notes ")
    (should (equal (cadr (car scooter-mcp-test--calls)) "/contrib-api/mcpservers/registry?q=notes"))
    (let ((text (scooter-mcp-test--text)))
      (should (string-match-p "^Registry: notes (2)\n  io.github.acme/notes  npm\n" text))
      (should (string-match-p "  io.github.acme/paid  PyPI  needs an API key\n" text))
      (should-not (string-match-p "io.github.mcp/fetch" text)))
    (should-error (scooter-mcp-search "x") :type 'user-error)))

(ert-deftest scooter-mcp-test-add-catalog-row ()
  (scooter-mcp-test-with-buffer
    (scooter-mcp-test--goto "filesystem  npm")
    (cl-letf (((symbol-function 'read-string)
               (lambda (prompt &optional initial &rest _)
                 (if (string-prefix-p "Name" prompt) "files" (concat initial " \"/tmp/a b\"")))))
      (scooter-mcp-add (scooter-mcp--at-point 'scooter-mcp-entry-section)))
    (should (equal (scooter-mcp-test--writes)
                   '(("POST" "/contrib-api/mcpservers/servers"
                      ((name . "files") (kind . "npm") (spec . "@modelcontextprotocol/server-filesystem")
                       (args . ["/workspace" "/tmp/a b"]))))))
    (should (string-match-p "^Servers (2)\n.*\n.*\n  files  npm  enabled\n" (scooter-mcp-test--text)))))

(ert-deftest scooter-mcp-test-add-registry-row-names-it-from-spec ()
  (scooter-mcp-test-with-buffer
    (scooter-mcp-search "acme")
    (scooter-mcp-test--goto "io.github.acme/notes")
    (let (default)
      (cl-letf (((symbol-function 'read-string)
                 (lambda (prompt &optional initial &rest _)
                   (if (string-prefix-p "Name" prompt) (setq default initial) ""))))
        (call-interactively #'scooter-mcp-add))
      (should (equal default "notes-mcp")))
    (should (equal (alist-get 'spec (nth 2 (car (scooter-mcp-test--writes)))) "@acme/notes-mcp"))))

(ert-deftest scooter-mcp-test-refuses-keyed-and-added-rows ()
  (scooter-mcp-test-with-buffer
    (scooter-mcp-test--goto "fetch  PyPI  added")
    (should-error (call-interactively #'scooter-mcp-add) :type 'user-error)
    (scooter-mcp-search "acme")
    (scooter-mcp-test--goto "io.github.acme/paid")
    (let ((err (should-error (call-interactively #'scooter-mcp-add) :type 'user-error)))
      (should (string-match-p "needs an API key" (cadr err))))
    (should-not (scooter-mcp-test--writes))))

(ert-deftest scooter-mcp-test-add-custom ()
  (scooter-mcp-test-with-buffer
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "pypi"))
              ((symbol-function 'read-string)
               (lambda (prompt &optional initial &rest _)
                 (cond ((string-prefix-p "Package" prompt) "mcp-server-time==1.0")
                       ((string-prefix-p "Name" prompt) initial)
                       (t "--local-timezone UTC")))))
      (call-interactively #'scooter-mcp-add-custom))
    (should (equal (scooter-mcp-test--writes)
                   '(("POST" "/contrib-api/mcpservers/servers"
                      ((name . "time") (kind . "pypi") (spec . "mcp-server-time==1.0")
                       (args . ["--local-timezone" "UTC"]))))))))

(ert-deftest scooter-mcp-test-toggle-and-remove ()
  (scooter-mcp-test-with-buffer
    (scooter-mcp-test--goto "fetch  PyPI  enabled")
    (call-interactively #'scooter-mcp-toggle)
    (should (string-match-p "  fetch  PyPI  disabled\n" (scooter-mcp-test--text)))
    ;; Point stays on the server after the redraw.
    (should (looking-at "  fetch  PyPI  disabled"))
    (call-interactively #'scooter-mcp-toggle)
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
      (call-interactively #'scooter-mcp-remove))
    (should (equal (scooter-mcp-test--writes)
                   '(("PATCH" "/contrib-api/mcpservers/servers/s1" ((enabled . :json-false)))
                     ("PATCH" "/contrib-api/mcpservers/servers/s1" ((enabled . t)))
                     ("DELETE" "/contrib-api/mcpservers/servers/s1" nil))))
    (should (string-match-p "^Servers (0)\n  None yet" (scooter-mcp-test--text)))
    (scooter-mcp-test--goto "filesystem  npm")
    (should-error (call-interactively #'scooter-mcp-toggle) :type 'user-error)))

(ert-deftest scooter-mcp-test-describe ()
  (scooter-mcp-test-with-buffer
    (scooter-mcp-test--goto "filesystem  npm")
    (save-window-excursion (call-interactively #'scooter-mcp-describe))
    (with-current-buffer (help-buffer)
      (let ((text (buffer-string)))
        (should (string-match-p "From: +npm, run with npx -y" text))
        (should (string-match-p "Arguments: +/workspace" text))
        (should (string-match-p "Tools: +mcp__sandbox-filesystem__" text))
        (should (string-match-p "Needs: +no credentials" text))))))

(ert-deftest scooter-mcp-test-name-from-spec ()
  (should (equal (scooter-mcp-name-from-spec "mcp-server-fetch") "fetch"))
  (should (equal (scooter-mcp-name-from-spec "@modelcontextprotocol/server-filesystem") "filesystem"))
  (should (equal (scooter-mcp-name-from-spec "@playwright/mcp@1.2") "playwright"))
  (should (equal (scooter-mcp-name-from-spec "python3Packages.mcp-server-time") "time"))
  (should (equal (scooter-mcp-name-from-spec "markitdown-mcp[all]==0.1") "markitdown-mcp")))

(ert-deftest scooter-mcp-test-off-server-shows-only-the-reason ()
  (let ((scooter-servers '((home :url "https://s.example"))))
    (cl-letf (((symbol-function 'scooter-request)
               (lambda (&rest _) (signal 'scooter-http-error '("GET /contrib-api/mcpservers/servers: 404 {}")))))
      (save-window-excursion
        (scooter-mcp-servers 'home)
        (with-current-buffer "*scooter-mcp: home*"
          (unwind-protect
              (let ((text (scooter-mcp-test--text)))
                (should (string-match-p "needs the .mcpservers. contrib, which home doesn.t enable" text))
                (should-not (string-match-p "Catalog" text)))
            (kill-buffer)))))))

(provide 'scooter-mcp-test)
;;; scooter-mcp-test.el ends here
