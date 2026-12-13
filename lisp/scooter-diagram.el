;;; scooter-diagram.el --- Draw Mermaid and Graphviz diagrams  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chad Crawford
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Scooter's file viewer draws Mermaid and Graphviz diagrams in the browser.
;; This draws them in Emacs with the local `mmdc' and `dot': in Scooter
;; shells, each fenced mermaid, dot or graphviz block gets a button that
;; swaps the source for the picture and back, and a .mmd, .mermaid, .dot or
;; .gv file previews the same way.  Scooter has no route that renders
;; diagrams, so without the program a diagram stays source, with a hint.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'color)

(defcustom scooter-diagram-mmdc-program "mmdc"
  "The Mermaid CLI that draws Mermaid diagrams."
  :type 'string
  :group 'scooter)

(defcustom scooter-diagram-mmdc-arguments nil
  "Extra arguments for `scooter-diagram-mmdc-program'.
E.g. (\"-p\" \"~/puppeteer.json\") where Chromium needs --no-sandbox."
  :type '(repeat string)
  :group 'scooter)

(defcustom scooter-diagram-dot-program "dot"
  "The Graphviz program that draws dot diagrams."
  :type 'string
  :group 'scooter)

(defcustom scooter-diagram-offer-in-files 'sandbox
  "Which diagram files get `scooter-diagram-file-mode' when visited.
`sandbox' means files in a Scooter sandbox over Tramp, t every .mmd,
.mermaid, .dot and .gv file, and nil none."
  :type '(choice (const :tag "Sandbox files" sandbox) (const :tag "All" t) (const :tag "None" nil))
  :group 'scooter)

(defcustom scooter-diagram-cache-directory (locate-user-emacs-file "scooter/diagrams/")
  "Where drawn diagrams are kept, named by a hash of their source."
  :type 'directory
  :group 'scooter)

(defconst scooter-diagram--languages
  '(("mermaid" . mermaid) ("dot" . dot) ("graphviz" . dot))
  "Fence languages that are diagrams, and their kind.")

(defconst scooter-diagram--extensions
  '(("mmd" . mermaid) ("mermaid" . mermaid) ("dot" . dot) ("gv" . dot))
  "File extensions that are diagrams, and their kind.")

(defun scooter-diagram--kind-name (kind)
  "Return KIND's name for people."
  (if (eq kind 'mermaid) "Mermaid" "Graphviz"))

(defun scooter-diagram--program (kind)
  "Return the program that draws KIND."
  (if (eq kind 'mermaid) scooter-diagram-mmdc-program scooter-diagram-dot-program))

(defun scooter-diagram--install-hint (kind)
  "Return how to get the program that draws KIND."
  (if (eq kind 'mermaid)
      "install the Mermaid CLI (npm i -g @mermaid-js/mermaid-cli) or set `scooter-diagram-mmdc-program'"
    "install Graphviz or set `scooter-diagram-dot-program'"))

;;;; Drawing

(defun scooter-diagram--format (kind)
  "Return the image format to draw KIND in."
  ;; mmdc's SVG puts labels in foreignObject, which librsvg drops.
  (if (and (eq kind 'dot) (image-type-available-p 'svg)) "svg" "png"))

(defun scooter-diagram--dark-p ()
  "Non-nil when the selected frame has a dark background."
  (eq (frame-parameter nil 'background-mode) 'dark))

(defun scooter-diagram--foreground ()
  "Return the default face's foreground as #rrggbb, or nil."
  (when-let* ((fg (face-foreground 'default nil t))
              (rgb (ignore-errors (color-values fg))))
    (apply #'format "#%02x%02x%02x" (mapcar (lambda (c) (/ c 256)) rgb))))

(defun scooter-diagram--command (kind in out)
  "Return the command that draws KIND from file IN into file OUT."
  (if (eq kind 'mermaid)
      (append (list scooter-diagram-mmdc-program "-i" in "-o" out "-b" "transparent"
                    "-t" (if (scooter-diagram--dark-p) "dark" "default") "-s" "2")
              scooter-diagram-mmdc-arguments)
    ;; Defaults the graph's own attributes override, as in the web viewer.
    (append (list scooter-diagram-dot-program (concat "-T" (file-name-extension out))
                  "-Gbgcolor=transparent")
            (when-let* ((fg (scooter-diagram--foreground)))
              (mapcar (lambda (attr) (format "-%s=%s" attr fg))
                      '("Gcolor" "Gfontcolor" "Ncolor" "Nfontcolor" "Ecolor" "Efontcolor")))
            (list "-o" out in))))

(defun scooter-diagram--cache-file (kind source)
  "Return where KIND's drawing of SOURCE goes."
  (expand-file-name
   (concat (md5 (format "%s\0%s\0%s\0%s" kind (scooter-diagram--dark-p)
                        (scooter-diagram--foreground) source))
           "." (scooter-diagram--format kind))
   scooter-diagram-cache-directory))

(defun scooter-diagram--error-text (output)
  "Return the gist of a renderer's OUTPUT."
  (let ((lines (seq-take (split-string output "\n" t "[ \t]+") 3)))
    (truncate-string-to-width (string-join lines "; ") 300 nil nil "…")))

(defun scooter-diagram-render (kind source callback)
  "Draw SOURCE, a KIND diagram, then call CALLBACK with (FILE ERROR).
FILE is the image, or nil with ERROR saying why.  The drawing is cached,
and a renderer that isn't installed fails at once."
  (let ((out (scooter-diagram--cache-file kind source))
        (program (scooter-diagram--program kind))
        ;; Local even in a sandbox file's buffer.
        (default-directory temporary-file-directory))
    (cond
     ((file-exists-p out) (funcall callback out nil))
     ((not (executable-find program))
      (funcall callback nil (format "%s isn't installed: %s" program
                                    (scooter-diagram--install-hint kind))))
     (t
      (make-directory scooter-diagram-cache-directory t)
      (let ((in (make-temp-file "scooter-diagram" nil (if (eq kind 'mermaid) ".mmd" ".dot") source))
            (tmp (make-temp-file "scooter-diagram" nil (concat "." (file-name-extension out))))
            (log (generate-new-buffer " *scooter-diagram*")))
        (make-process
         :name "scooter-diagram" :buffer log :noquery t :connection-type 'pipe
         :command (scooter-diagram--command kind in tmp)
         :sentinel
         (lambda (proc _event)
           (unless (process-live-p proc)
             (let ((ok (and (zerop (process-exit-status proc))
                            (file-attribute-size (file-attributes tmp))
                            (> (file-attribute-size (file-attributes tmp)) 0)))
                   (output (with-current-buffer log (buffer-string))))
               (kill-buffer log)
               (delete-file in)
               (if ok (rename-file tmp out t) (delete-file tmp))
               (if ok
                   (funcall callback out nil)
                 (funcall callback nil (format "%s failed: %s" program
                                               (scooter-diagram--error-text output)))))))))))))

;;;; Diagram blocks

(defvar-keymap scooter-diagram-button-map
  :doc "Keys on a diagram's button."
  "<mouse-1>" #'scooter-diagram-toggle
  "<mouse-2>" #'scooter-diagram-toggle
  "RET" #'scooter-diagram-toggle)

(defvar-keymap scooter-diagram-block-map
  :doc "Keys on a diagram block in a Scooter shell."
  "RET" #'scooter-diagram-toggle
  "<mouse-2>" #'scooter-diagram-toggle)

(defvar scooter-diagram-shell-mode)

(defun scooter-diagram--image (file)
  "Return FILE as an image that fits the window."
  (let ((width (when-let* ((win (get-buffer-window nil t))) (- (window-body-width win t) 30))))
    (create-image file nil nil :max-width (and width (> width 100) width))))

(defun scooter-diagram--label (ov)
  "Return the button line drawn above diagram OV."
  (let* ((kind (overlay-get ov 'scooter-diagram))
         (text (pcase (overlay-get ov 'scooter-diagram-state)
                 ('shown "◀ Show source")
                 ('rendering (format "… Drawing the %s diagram" (scooter-diagram--kind-name kind)))
                 ('failed (format "⚠ %s; showing source (RET retries)"
                                  (overlay-get ov 'scooter-diagram-error)))
                 (_ (format "▶ Draw this %s diagram" (scooter-diagram--kind-name kind)))))
         (failed (eq (overlay-get ov 'scooter-diagram-state) 'failed)))
    (concat (propertize text
                        'face (if failed 'warning 'link)
                        'mouse-face 'highlight
                        'help-echo "RET, mouse-1: switch between the diagram and its source"
                        'keymap scooter-diagram-button-map
                        'scooter-diagram-overlay ov)
            "\n")))

(defun scooter-diagram--set-state (ov state &optional value)
  "Put diagram OV in STATE: source, rendering, shown or failed.
VALUE is the image when shown, the reason when failed."
  (overlay-put ov 'scooter-diagram-state state)
  (overlay-put ov 'scooter-diagram-error (and (eq state 'failed) value))
  (overlay-put ov 'display (and (eq state 'shown) value))
  (unless (overlay-get ov 'scooter-diagram-file)
    (overlay-put ov 'before-string (scooter-diagram--label ov))))

(defun scooter-diagram--show (ov)
  "Draw diagram OV in place of its source."
  (let ((kind (overlay-get ov 'scooter-diagram)))
    (if (not (display-images-p))
        (progn (scooter-diagram--set-state ov 'failed "Emacs can't show images in this frame")
               (message "Scooter: this frame can't show images; showing the diagram's source"))
      (scooter-diagram--set-state ov 'rendering)
      (scooter-diagram-render
       kind (overlay-get ov 'scooter-diagram-source)
       (lambda (file err)
         (when (and (overlay-buffer ov) (eq (overlay-get ov 'scooter-diagram-state) 'rendering))
           (if file
               (scooter-diagram--set-state ov 'shown (scooter-diagram--image file))
             (scooter-diagram--set-state ov 'failed err)
             (message "Scooter: can't draw this %s diagram, %s"
                      (scooter-diagram--kind-name kind) err))))))))

(defun scooter-diagram--at (pos)
  "Return the diagram overlay at POS, or nil."
  (seq-find (lambda (ov) (overlay-get ov 'scooter-diagram))
            (overlays-in pos (min (1+ pos) (point-max)))))

(defun scooter-diagram--event-overlay (event)
  "Return the diagram overlay EVENT clicked, or nil."
  (let* ((posn (event-start event))
         (str (posn-string posn)))
    (or (and str (get-text-property (cdr str) 'scooter-diagram-overlay (car str)))
        (with-current-buffer (window-buffer (posn-window posn))
          (scooter-diagram--at (posn-point posn))))))

(defun scooter-diagram--file-kind ()
  "Return the diagram kind of this buffer's file, or nil."
  (when-let* ((file (or buffer-file-name (buffer-name))))
    (cdr (assoc (downcase (or (file-name-extension file) "")) scooter-diagram--extensions))))

(defun scooter-diagram--file-overlay (kind)
  "Return an overlay previewing this buffer as a KIND diagram."
  (let ((ov (make-overlay (point-min) (point-max) nil nil t)))
    (overlay-put ov 'scooter-diagram kind)
    (overlay-put ov 'scooter-diagram-file t)
    (overlay-put ov 'scooter-diagram-source (buffer-substring-no-properties (point-min) (point-max)))
    ov))

(defun scooter-diagram--drop-file-preview (&rest _)
  "Remove this buffer's file preview, which an edit made stale."
  (dolist (ov (overlays-in (point-min) (point-max)))
    (when (overlay-get ov 'scooter-diagram-file) (delete-overlay ov))))

;;;###autoload
(defun scooter-diagram-toggle (&optional event)
  "Switch the diagram at point, or that EVENT clicked, between picture and source.
In a .mmd, .mermaid, .dot or .gv file, preview the whole file."
  (interactive (list (and (mouse-event-p last-nonmenu-event) last-nonmenu-event)))
  (let* ((ov (if event
                 (scooter-diagram--event-overlay event)
               (or (scooter-diagram--at (point))
                   (seq-find (lambda (ov) (overlay-get ov 'scooter-diagram-file))
                             (overlays-in (point-min) (point-max))))))
         (kind (and (not ov) (scooter-diagram--file-kind))))
    (cond
     ((and ov (overlay-get ov 'scooter-diagram-file)
           (memq (overlay-get ov 'scooter-diagram-state) '(shown rendering failed)))
      (with-current-buffer (overlay-buffer ov) (scooter-diagram--drop-file-preview)))
     ((and ov (memq (overlay-get ov 'scooter-diagram-state) '(shown rendering)))
      (scooter-diagram--set-state ov 'source))
     (ov (with-current-buffer (overlay-buffer ov) (scooter-diagram--show ov)))
     (kind
      (add-hook 'after-change-functions #'scooter-diagram--drop-file-preview nil t)
      (scooter-diagram--show (scooter-diagram--file-overlay kind)))
     (t (user-error "No Mermaid or Graphviz diagram here")))))

;;;; Finding diagram blocks

(defconst scooter-diagram--fence-regexp
  (rx bol (* blank) (group (>= 3 "`")) (* blank)
      (group (or "mermaid" "dot" "graphviz")) (* blank) "\n"
      (group (*? anychar)) "\n"
      bol (* blank) (backref 1) (* blank) eol)
  "A complete fenced diagram block, still in markdown.")

(defun scooter-diagram--button (beg end kind source)
  "Give the diagram SOURCE of KIND between BEG and END a button, once."
  (unless (seq-find (lambda (ov) (and (overlay-get ov 'scooter-diagram)
                                      (= (overlay-start ov) beg)))
                    (overlays-in beg end))
    (let ((ov (make-overlay beg end nil t nil)))
      (overlay-put ov 'scooter-diagram kind)
      (overlay-put ov 'scooter-diagram-source source)
      (overlay-put ov 'keymap scooter-diagram-block-map)
      (overlay-put ov 'evaporate t)
      (scooter-diagram--set-state ov 'source))))

(defun scooter-diagram--rendered-lang (source)
  "Return the fence language of SOURCE, a block's original markdown."
  (and (stringp source)
       (string-match (rx bos (* space) (>= 3 "`") (* blank) (group (+ (any alnum "+#-")))) source)
       (match-string 1 source)))

(defun scooter-diagram-scan ()
  "Give each diagram block in this buffer a button.
Finds fences still in markdown, and the blocks agent-shell has rendered,
whose fences are gone but whose body keeps its source as a property."
  (save-excursion
    (save-match-data
      (let ((case-fold-search nil)
            (pos (point-min)))
        (goto-char (point-min))
        (while (re-search-forward scooter-diagram--fence-regexp nil t)
          (unless (get-text-property (match-beginning 3) 'agent-shell-markdown-frozen)
            (scooter-diagram--button (match-beginning 3) (match-end 3)
                                     (cdr (assoc (match-string 2) scooter-diagram--languages))
                                     (match-string-no-properties 3))))
        (while (setq pos (text-property-not-all pos (point-max) 'agent-shell-markdown-source-block-body nil))
          (let* ((end (or (next-single-property-change pos 'agent-shell-markdown-source-block-body)
                          (point-max)))
                 (kind (cdr (assoc (scooter-diagram--rendered-lang
                                    (get-text-property pos 'agent-shell-markdown-source))
                                   scooter-diagram--languages))))
            (when kind
              (scooter-diagram--button pos end kind (buffer-substring-no-properties pos end)))
            (setq pos end)))))))

(defvar-local scooter-diagram--timer nil
  "The pending idle rescan of this shell.")

(defun scooter-diagram--schedule (&rest _)
  "Rescan this shell for diagrams once its text stops changing."
  (unless scooter-diagram--timer
    (let ((buffer (current-buffer)))
      (setq scooter-diagram--timer
            (run-with-idle-timer
             0.3 nil
             (lambda ()
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (setq scooter-diagram--timer nil)
                   (when scooter-diagram-shell-mode (scooter-diagram-scan))))))))))

(defun scooter-diagram--remove ()
  "Remove this buffer's diagram buttons and previews."
  (dolist (ov (overlays-in (point-min) (point-max)))
    (when (overlay-get ov 'scooter-diagram) (delete-overlay ov))))

(defvar-keymap scooter-diagram-shell-mode-map
  :doc "Keys for diagrams in a Scooter shell."
  "C-c C-g" #'scooter-diagram-toggle)

(define-minor-mode scooter-diagram-shell-mode
  "Draw the Mermaid and Graphviz diagrams in a Scooter shell.
Each fenced mermaid, dot or graphviz block gets a button that swaps its
source for the picture and back.

\\{scooter-diagram-shell-mode-map}"
  :keymap scooter-diagram-shell-mode-map
  (scooter-diagram--remove)
  (remove-hook 'after-change-functions #'scooter-diagram--schedule t)
  (when scooter-diagram-shell-mode
    (add-hook 'after-change-functions #'scooter-diagram--schedule nil t)
    (scooter-diagram-scan)))

;;;; Diagram files

(defvar-keymap scooter-diagram-file-mode-map
  :doc "Keys for a diagram file."
  "C-c C-g" #'scooter-diagram-toggle)

(define-minor-mode scooter-diagram-file-mode
  "Preview a Mermaid or Graphviz file with \\[scooter-diagram-toggle].

\\{scooter-diagram-file-mode-map}"
  :keymap scooter-diagram-file-mode-map
  (unless scooter-diagram-file-mode
    (scooter-diagram--drop-file-preview)
    (remove-hook 'after-change-functions #'scooter-diagram--drop-file-preview t)))

(defun scooter-diagram--offer ()
  "Offer a preview of the diagram file just visited."
  (when (and buffer-file-name
             (scooter-diagram--file-kind)
             (pcase scooter-diagram-offer-in-files
               ('sandbox (equal (file-remote-p buffer-file-name 'method) "scooter"))
               (offer offer)))
    (scooter-diagram-file-mode 1)
    (message "%s previews this diagram"
             (substitute-command-keys "\\<scooter-diagram-file-mode-map>\\[scooter-diagram-toggle]"))))

(add-hook 'find-file-hook #'scooter-diagram--offer)

(provide 'scooter-diagram)
;;; scooter-diagram.el ends here
