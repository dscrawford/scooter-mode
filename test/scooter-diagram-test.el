;;; scooter-diagram-test.el --- Diagrams in shells and files  -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'scooter)
(require 'scooter-diagram)
(require 'scooter-tramp)

(defun scooter-diagram-test--script (body)
  "Return an executable shell script running BODY."
  (let ((file (make-temp-file "fake-renderer")))
    (with-temp-file file (insert "#!/bin/sh\n" body "\n"))
    (set-file-modes file #o755)
    file))

(defconst scooter-diagram-test--draws
  ;; Writes a stand-in image to the file after -o, as mmdc and dot do.
  "while [ $# -gt 0 ]; do [ \"$1\" = -o ] && printf IMG > \"$2\"; shift; done"
  "A renderer that succeeds.")

(defvar scooter-test--images nil "Files made into images, newest first.")

(defmacro scooter-diagram-test--with (renderer &rest body)
  "Run BODY with RENDERER's script as mmdc and dot, a fresh cache and graphics."
  (declare (indent 1))
  `(let* ((script (scooter-diagram-test--script ,renderer))
          (scooter-diagram-mmdc-program script)
          (scooter-diagram-dot-program script)
          (scooter-diagram-cache-directory (make-temp-file "scooter-diagrams" t))
          (scooter-test--images nil))
     (cl-letf (((symbol-function 'display-images-p) (lambda (&rest _) t))
               ((symbol-function 'create-image)
                (lambda (file &rest _) (push file scooter-test--images) `(image :file ,file))))
       (unwind-protect (progn ,@body)
         (delete-file script)
         (delete-directory scooter-diagram-cache-directory t)))))

(defun scooter-diagram-test--blocks ()
  "Return this buffer's diagram blocks as (KIND SOURCE STATE)."
  (mapcar (lambda (ov) (list (overlay-get ov 'scooter-diagram)
                             (overlay-get ov 'scooter-diagram-source)
                             (overlay-get ov 'scooter-diagram-state)))
          (sort (seq-filter (lambda (ov) (overlay-get ov 'scooter-diagram))
                            (overlays-in (point-min) (point-max)))
                (lambda (a b) (< (overlay-start a) (overlay-start b))))))

(defun scooter-diagram-test--first ()
  "Return the first diagram block's overlay."
  (save-excursion
    (goto-char (point-min))
    (search-forward "graph")
    (scooter-diagram--at (point))))

(defun scooter-diagram-test--wait (ov)
  "Wait until OV is done drawing."
  (with-timeout (10 (error "Diagram still drawing"))
    (while (eq (overlay-get ov 'scooter-diagram-state) 'rendering)
      (accept-process-output nil 0.05))))

(defun scooter-diagram-test--label (ov)
  "Return OV's button text."
  (substring-no-properties (overlay-get ov 'before-string)))

(defconst scooter-diagram-test--reply
  "Here is the flow:\n\n```mermaid\ngraph TD\n  A --> B\n```\n\nand the graph:\n\n```dot\ndigraph { a -> b }\n```\n\n```python\nprint(1)\n```\n\n```graphviz\ngraph { x -- y }\n```\n"
  "An agent reply with three diagrams and a code block.")

(ert-deftest scooter-diagram-test-fences-get-buttons ()
  (with-temp-buffer
    (insert scooter-diagram-test--reply)
    (scooter-diagram-shell-mode 1)
    (should (equal (scooter-diagram-test--blocks)
                   '((mermaid "graph TD\n  A --> B" source)
                     (dot "digraph { a -> b }" source)
                     (dot "graph { x -- y }" source))))
    (should (string-prefix-p "▶ Draw this Mermaid diagram"
                             (scooter-diagram-test--label (scooter-diagram-test--first))))
    ;; Rescanning adds nothing; turning the mode off removes them.
    (scooter-diagram-scan)
    (should (= (length (scooter-diagram-test--blocks)) 3))
    (scooter-diagram-shell-mode -1)
    (should-not (scooter-diagram-test--blocks))))

(ert-deftest scooter-diagram-test-streaming-fence-waits-for-its-end ()
  (with-temp-buffer
    (scooter-diagram-shell-mode 1)
    (insert "```mermaid\ngraph TD\n  A --> B\n")
    (scooter-diagram-scan)
    (should-not (scooter-diagram-test--blocks))
    (insert "```\n")
    (scooter-diagram-scan)
    (should (equal (scooter-diagram-test--blocks) '((mermaid "graph TD\n  A --> B" source))))))

(ert-deftest scooter-diagram-test-blocks-agent-shell-rendered ()
  (skip-unless (require 'agent-shell-markdown nil t))
  (with-temp-buffer
    (insert scooter-diagram-test--reply)
    ;; agent-shell drops the fences and keeps the markdown as a property.
    (agent-shell-markdown--style-source-blocks)
    (should-not (save-excursion (goto-char (point-min)) (search-forward "```" nil t)))
    (scooter-diagram-shell-mode 1)
    (should (equal (mapcar (lambda (b) (list (car b) (string-trim (cadr b)))) (scooter-diagram-test--blocks))
                   '((mermaid "graph TD\n  A --> B")
                     (dot "digraph { a -> b }")
                     (dot "graph { x -- y }"))))))

(ert-deftest scooter-diagram-test-toggle-draws-and-restores-source ()
  (scooter-diagram-test--with scooter-diagram-test--draws
    (with-temp-buffer
      (insert scooter-diagram-test--reply)
      (scooter-diagram-shell-mode 1)
      (goto-char (point-min))
      (search-forward "A -")
      (should (eq (key-binding (kbd "RET")) #'scooter-diagram-toggle))
      (should (eq (key-binding (kbd "C-c C-g")) #'scooter-diagram-toggle))
      (let ((ov (scooter-diagram--at (point))))
        (scooter-diagram-toggle)
        (should (eq (overlay-get ov 'scooter-diagram-state) 'rendering))
        (scooter-diagram-test--wait ov)
        (should (eq (overlay-get ov 'scooter-diagram-state) 'shown))
        (should (equal (overlay-get ov 'display) `(image :file ,(car scooter-test--images))))
        (should (string-suffix-p ".png" (car scooter-test--images)))
        (should (equal (scooter-diagram-test--label ov) "◀ Show source\n"))
        (scooter-diagram-toggle)
        (should (eq (overlay-get ov 'scooter-diagram-state) 'source))
        (should-not (overlay-get ov 'display))
        ;; Drawn once: the second time comes from the cache, at once.
        (scooter-diagram-toggle)
        (should (eq (overlay-get ov 'scooter-diagram-state) 'shown))
        (should (= (length (directory-files scooter-diagram-cache-directory nil "\\`[^.]")) 1))))))

(ert-deftest scooter-diagram-test-button-keys ()
  (with-temp-buffer
    (insert scooter-diagram-test--reply)
    (scooter-diagram-shell-mode 1)
    (let ((button (overlay-get (scooter-diagram-test--first) 'before-string)))
      (dolist (key '("RET" "<mouse-1>" "<mouse-2>"))
        (should (eq (keymap-lookup (get-text-property 0 'keymap button) key)
                    #'scooter-diagram-toggle))))))

(ert-deftest scooter-diagram-test-missing-renderer-keeps-source-with-a-hint ()
  (scooter-diagram-test--with scooter-diagram-test--draws
    (let ((scooter-diagram-mmdc-program "scooter-no-such-mmdc"))
      (with-temp-buffer
        (insert scooter-diagram-test--reply)
        (scooter-diagram-shell-mode 1)
        (let ((ov (scooter-diagram-test--first)))
          (goto-char (overlay-start ov))
          (scooter-diagram-toggle)
          (should (eq (overlay-get ov 'scooter-diagram-state) 'failed))
          (should-not (overlay-get ov 'display))
          (should (string-match-p "Can't draw: scooter-no-such-mmdc isn't installed (npm i -g @mermaid-js/mermaid-cli)"
                                  (scooter-diagram-test--label ov)))
          (should (string-match-p "Showing source" (scooter-diagram-test--label ov))))))))

(ert-deftest scooter-diagram-test-parse-error-shows-why ()
  (scooter-diagram-test--with "echo 'Error: syntax error in line 1 near x' >&2; exit 1"
    (with-temp-buffer
      (insert scooter-diagram-test--reply)
      (scooter-diagram-shell-mode 1)
      (let ((ov (scooter-diagram-test--first)))
        (goto-char (overlay-start ov))
        (scooter-diagram-toggle)
        (scooter-diagram-test--wait ov)
        (should (eq (overlay-get ov 'scooter-diagram-state) 'failed))
        (should (string-match-p "failed: Error: syntax error in line 1 near x"
                                (scooter-diagram-test--label ov)))
        (should-not (directory-files scooter-diagram-cache-directory nil "\\`[^.]"))))))

(ert-deftest scooter-diagram-test-text-frames-say-so ()
  (scooter-diagram-test--with scooter-diagram-test--draws
    (cl-letf (((symbol-function 'display-images-p) #'ignore))
      (with-temp-buffer
        (insert scooter-diagram-test--reply)
        (scooter-diagram-shell-mode 1)
        (let ((ov (scooter-diagram-test--first)))
          (goto-char (overlay-start ov))
          (scooter-diagram-toggle)
          (should (string-match-p "can't show images" (scooter-diagram-test--label ov))))))))

(ert-deftest scooter-diagram-test-dot-follows-the-theme ()
  (cl-letf (((symbol-function 'scooter-diagram--foreground) (lambda () "#eeeeee"))
            ((symbol-function 'scooter-diagram--dark-p) (lambda () t)))
    (let ((dot (scooter-diagram--command 'dot "in.dot" "out.svg"))
          (mmdc (scooter-diagram--command 'mermaid "in.mmd" "out.png")))
      (should (member "-Tsvg" dot))
      (should (member "-Ncolor=#eeeeee" dot))
      (should (equal (last dot 3) '("-o" "out.svg" "in.dot")))
      (should (equal (seq-take (member "-t" mmdc) 2) '("-t" "dark"))))))

(ert-deftest scooter-diagram-test-sandbox-files-preview ()
  (scooter-diagram-test--with scooter-diagram-test--draws
    (with-temp-buffer
      (insert "graph TD\n  A --> B\n")
      (setq buffer-file-name "/scooter:abc@home:/workspace/flow.mmd")
      (setq-local create-lockfiles nil)
      (scooter-tramp-enable)
      (unwind-protect
          (progn
            (let ((scooter-diagram-offer-in-files 'sandbox))
              (scooter-diagram--offer)
              (should scooter-diagram-file-mode)
              (should (eq (key-binding (kbd "C-c C-g")) #'scooter-diagram-toggle))
              (scooter-diagram-toggle)
              (let ((ov (scooter-diagram-test--first)))
                (scooter-diagram-test--wait ov)
                (should (eq (overlay-get ov 'scooter-diagram-state) 'shown))
                (should (equal (overlay-get ov 'scooter-diagram-source) "graph TD\n  A --> B\n"))
                ;; An edit makes the preview stale, so it goes.
                (goto-char (point-max))
                (insert "  B --> C\n")
                (should-not (scooter-diagram-test--first))
                (scooter-diagram-toggle)
                (scooter-diagram-test--wait (scooter-diagram-test--first))
                (scooter-diagram-toggle)
                (should-not (scooter-diagram-test--first)))))
        (setq buffer-file-name nil)))))

(ert-deftest scooter-diagram-test-local-files-only-when-asked ()
  (with-temp-buffer
    (setq buffer-file-name "/tmp/flow.gv")
    (unwind-protect
        (progn
          (let ((scooter-diagram-offer-in-files 'sandbox))
            (scooter-diagram--offer)
            (should-not scooter-diagram-file-mode))
          (let ((scooter-diagram-offer-in-files t))
            (scooter-diagram--offer)
            (should scooter-diagram-file-mode)))
      (setq buffer-file-name nil)))
  (with-temp-buffer
    (should-error (scooter-diagram-toggle) :type 'user-error)))

(ert-deftest scooter-diagram-test-scooter-shells-draw-diagrams ()
  (let ((scooter-servers '((home :url "https://s.example"))))
    (with-temp-buffer
      (setq-local agent-shell--state '((:agent-config (:identifier . scooter-home))))
      (scooter-agent-shell--enable-diagrams)
      (should scooter-diagram-shell-mode))
    (with-temp-buffer
      (setq-local agent-shell--state '((:agent-config (:identifier . claude-code))))
      (scooter-agent-shell--enable-diagrams)
      (should-not scooter-diagram-shell-mode))))

(ert-deftest scooter-diagram-test-keys ()
  (should (eq (keymap-lookup scooter-command-map "d") #'scooter-diagram-toggle))
  (should (transient-get-suffix 'scooter-dispatch "d")))

;;;; Generated images

(defconst scooter-diagram-test--jpeg
  (base64-encode-string (unibyte-string #xff #xd8 #xff #xe0 0 #x10 ?J ?F ?I ?F 0))
  "The start of a JPEG, as Gemini's images begin.")

(ert-deftest scooter-diagram-test-jpeg-images-display ()
  (skip-unless (require 'agent-shell nil t))
  (let* ((cache (make-temp-file "agent-shell-cache" t))
         (process-environment (cons (concat "XDG_CACHE_HOME=" cache) process-environment)))
    (dolist (mime '("image/jpeg" "image/png"))
      ;; image/png: an image made before #1415, JPEG in a file named .png.
      (let* ((md (agent-shell--content-block-to-markdown
                  `((type . "image") (mimeType . ,mime) (data . ,scooter-diagram-test--jpeg))))
             (file (and (string-match "!\\[image\\](\\(.*\\))" md) (match-string 1 md))))
        (should file)
        (should (equal (file-name-extension file) (if (equal mime "image/jpeg") "jpeg" "png")))
        ;; `create-image' sniffs the type from the bytes, not the name.
        (should (string-match-p (car (rassq 'jpeg image-type-header-regexps))
                                (with-temp-buffer
                                  (set-buffer-multibyte nil)
                                  (insert-file-contents-literally file)
                                  (buffer-string))))
        (should (member (file-name-extension file) image-file-name-extensions))))
    (delete-directory cache t)))

(provide 'scooter-diagram-test)
;;; scooter-diagram-test.el ends here
