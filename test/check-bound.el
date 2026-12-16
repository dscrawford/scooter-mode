;;; check-bound.el --- Fail on commands no key or menu reaches  -*- lexical-binding: t; -*-

;; Usage: emacs -Q --batch -l test/check-bound.el lisp/*.el
;; Every command defined in lisp/ needs a key or a transient suffix, so
;; it shows in a `?' menu.  Modes and the few commands reached another
;; way are listed in `check-bound-exempt' with how they are reached.

(require 'cl-lib)

(defconst check-bound-exempt
  '((scooter-agent-shell-register . "init setup, called once from your config")
    (scooter-session-answer . "RET on a request (scooter-session-visit)")
    (scooter-kanban-edit-description . "e on a card (scooter-kanban-edit-at-point)")
    (scooter-kanban-text-mode-keys . "set up by the description editor"))
  "Commands with no key of their own, and what reaches them.")

(defun check-bound--forms (file)
  "Read every top-level form in FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (let (forms)
      (condition-case nil
          (while t (push (read (current-buffer)) forms))
        (end-of-file nil))
      (nreverse forms))))

(defun check-bound--command-p (form)
  "Non-nil when FORM defines an interactive command that isn't a mode."
  (and (consp form)
       (eq (car form) 'defun)
       (string-prefix-p "scooter-" (symbol-name (nth 1 form)))
       (let ((body (nthcdr 3 form)))
         (when (stringp (car body)) (setq body (cdr body)))
         (while (and (consp (car body)) (eq (caar body) 'declare)) (setq body (cdr body)))
         (eq (car-safe (car body)) 'interactive))))

(let ((files command-line-args-left)
      (bound nil) (cmds nil))
  (dolist (file files)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      ;; As check-commands.el: keys, then transient suffixes.
      (while (re-search-forward (concat "\"[^\"\n]*\")? +#'\\(scooter-[[:alnum:]-]+\\)"
                                        "\\|^ *(\"[^\"]+\" \"[^\"]*\" \\(scooter-[[:alnum:]-]+\\)")
                                nil t)
        (push (intern (or (match-string 1) (match-string 2))) bound)))
    (dolist (form (check-bound--forms file))
      (when (check-bound--command-p form) (push (nth 1 form) cmds))))
  (let ((bad (cl-remove-if (lambda (c) (or (memq c bound) (assq c check-bound-exempt)))
                           (nreverse cmds))))
    (when bad
      (message "Commands with no key or transient entry: %s"
               (mapconcat #'symbol-name bad ", "))
      (kill-emacs 1))))

;;; check-bound.el ends here
