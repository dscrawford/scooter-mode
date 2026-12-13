;;; scooter-models-test.el --- Tests for the model picker  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'scooter)
(require 'scooter-models)
(require 'scooter-conversation)
(require 'scooter-kanban)

(defvar scooter-test--dir)
(declare-function scooter-test--goto "scooter-test")

(defconst scooter-models-test--catalog
  '((byocUp . nil) (default . "m2") (defaultProvider . "goose")
    (available . ["m1" "m2" "m3" "b1"])
    (providers . ((m1 . ["goose"]) (m2 . ["goose" "byoc"]) (m3 . ["copilot"]) (b1 . ["byoc"])))
    (hints . ((m3 . "fast"))))
  "The fake server's catalog, with BYO Claude offline.")

(ert-deftest scooter-models-test-choices-group-by-provider ()
  (let ((choices (scooter-models-choices scooter-models-test--catalog)))
    ;; The real default first, then the default's provider, then the rest.
    (should (equal (mapcar #'car choices)
                   '("Default (m2, goose)" "m1" "m2 (goose)" "m2 (BYO Claude)" "b1" "m3")))
    (should (equal (cadr (assoc "Default (m2, goose)" choices)) nil))
    (should (equal (cadr (assoc "m2 (BYO Claude)" choices)) "byoc:m2"))
    (should (equal (nth 3 (assoc "b1" choices)) "BYO Claude isn't connected"))
    (should-not (nth 3 (assoc "m3" choices)))))

(ert-deftest scooter-models-test-untagged-catalog-stays-flat ()
  (let ((choices (scooter-models-choices '((byocUp . t) (default . "sonnet") (available . ["sonnet" "opus"])))))
    (should (equal (mapcar #'car choices) '("Default (sonnet)" "sonnet" "opus")))
    (should (equal (cadr (assoc "opus" choices)) "opus"))))

(ert-deftest scooter-models-test-read-groups-annotates-and-refuses ()
  (let (groups notes)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (let ((md (cdr (funcall table "" nil 'metadata))))
                   (should (eq (alist-get 'display-sort-function md) #'identity))
                   (dolist (c (scooter-models-choices scooter-models-test--catalog))
                     (push (funcall (alist-get 'group-function md) (car c) nil) groups)
                     (push (funcall (alist-get 'annotation-function md) (car c)) notes)))
                 "m3")))
      (should (equal (scooter-models-read scooter-models-test--catalog nil "m3") "copilot:m3")))
    (should (equal (delete-dups (reverse groups)) '("Default" "goose" "BYO Claude" "GitHub Copilot")))
    (should (member "  unavailable: BYO Claude isn't connected" notes))
    (should (member "  [current]  fast" notes))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "b1")))
      (should-error (scooter-models-read scooter-models-test--catalog) :type 'user-error))))

(defmacro scooter-models-test-with-server (&rest body)
  "Run BODY against the fake server as server home."
  (declare (indent 0))
  `(scooter-test-with-fake-server url
     (let ((scooter-servers `((home :url ,url))))
       ,@body)))

(defun scooter-models-test--model (id)
  "Conversation ID's model on the fake server."
  (alist-get 'model (scooter-request 'home "GET" (concat "/conversations/" id))))

(ert-deftest scooter-models-test-set-model-saves-without-a-message ()
  (scooter-models-test-with-server
    (should (equal (alist-get 'defaultProvider (scooter-models-catalog 'home "c1")) "goose"))
    (should-not (alist-get 'byocUp (scooter-models-catalog 'home)))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "m3")))
      (scooter-set-model 'home "c1"))
    (should (equal (scooter-models-test--model "c1") "m3"))
    (should (equal (scooter-request 'home "GET" "/model-picks") '("copilot:m3")))
    ;; Picking Default on a conversation with a pick pins the default.
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Default (m2, goose)")))
      (scooter-set-model 'home "c1"))
    (should (equal (scooter-request 'home "GET" "/model-picks") '("copilot:m3" "goose:m2")))))

(ert-deftest scooter-models-test-set-model-refusals ()
  (scooter-models-test-with-server
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "b1")))
      (should-error (scooter-set-model 'home "c1") :type 'user-error))
    (should (equal (scooter-models-test--model "c1") "m1"))
    ;; A server without the switch route says so instead of failing.
    (should (string-match-p "cannot switch models without a message"
                            (cadr (should-error (scooter-models-set 'home "old" "m3") :type 'user-error))))
    (should (string-match-p "unknown model: zz"
                            (cadr (should-error (scooter-models-set 'home "c1" "zz") :type 'scooter-http-error))))))

(ert-deftest scooter-models-test-create-uses-the-pick-or-server-model ()
  (scooter-models-test-with-server
    (let ((id (scooter-models-create 'home "copilot:m3")))
      (should (equal (scooter-models-test--model id) "m3"))
      (should (equal (scooter-request 'home "GET" "/model-picks") '("copilot:m3"))))
    (setq scooter-servers (list (append (car scooter-servers) '(:model "m1"))))
    (should (equal (scooter-models-test--model (scooter-models-create 'home)) "m1"))
    (setq scooter-servers (list (list 'home :url (plist-get (cdar scooter-servers) :url))))
    (should-not (scooter-models-test--model (scooter-models-create 'home)))))

(ert-deftest scooter-models-test-list-shows-the-default-model ()
  (scooter-test-with-folders
    ;; c1 picked m1; the suspended one runs on the server's default.
    (scooter-test--goto "Fix login")
    (should (string-match-p " m1\\_>" (buffer-substring (pos-bol) (pos-eol))))
    (scooter-test--goto "01234567")
    (let ((row (buffer-substring (pos-bol) (pos-eol))))
      (should (string-match-p " m2\\_>" row))
      (should (eq (get-text-property (string-match "m2" row) 'font-lock-face row) 'scooter-list-dim)))))

(ert-deftest scooter-models-test-set-model-key-in-list-and-board ()
  (should (eq (keymap-lookup scooter-list-mode-map "=") #'scooter-set-model))
  (should (eq (keymap-lookup scooter-kanban-mode-map "=") #'scooter-set-model))
  (should (eq (keymap-lookup scooter-command-map "=") #'scooter-set-model)))

(provide 'scooter-models-test)
;;; scooter-models-test.el ends here
