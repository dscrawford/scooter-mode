;;; scooter-run-status-test.el --- Tests for a shell's run status  -*- lexical-binding: t; -*-

(require 'ert)
(require 'scooter)

;; Uses the macros of scooter-test.el, loaded first.

(setq auth-sources nil)

(defun scooter-run-status-test--event (buf &rest update)
  "The bridge's scooter_run_status UPDATE (a plist) for the shell BUF."
  (let (alist)
    (while update
      (push (cons (intern (substring (symbol-name (pop update)) 1)) (pop update)) alist))
    `((:state . ((:buffer . ,buf)))
      (:acp-notification . ((method . "session/update")
                            (params . ((sessionId . "abc")
                                       (update . ((sessionUpdate . "scooter_run_status")
                                                  ,@alist)))))))))

(defun scooter-run-status-test--header ()
  "This shell's header labels before agent-shell's own, without properties."
  (mapcar #'substring-no-properties (butlast header-line-format)))

(ert-deftest scooter-run-status-test-stall-retry-and-clear ()
  (scooter-test--in-shell
    (cl-letf (((symbol-function 'agent-shell--update-header-and-mode-line)
               (lambda (&rest _) (setq header-line-format "agent header")
                 (scooter-agent-shell--mark-header))))
      (let ((buf (current-buffer))
            (msg nil))
        (should (scooter-agent-shell--on-notification
                 (scooter-run-status-test--event buf :status "starting")))
        (should (equal (scooter-run-status-test--header) '("◷ Starting… ")))
        (should (scooter-agent-shell--on-notification
                 (scooter-run-status-test--event
                  buf :status "stalled" :label "Setup stalled"
                  :message "the sandbox pod has not been Ready for 5m (pod Pending)")))
        (should (equal (scooter-run-status-test--header) '("⚠ Setup stalled ")))
        (should (eq (get-text-property 0 'face (car header-line-format)) 'scooter-run-stalled))
        ;; The retry keeps the stall's reason.
        (scooter-agent-shell--on-notification
         (scooter-run-status-test--event buf :status "retrying" :attempt 2 :max 5))
        (should (equal (scooter-run-status-test--header) '("⟳ Setup stalled, retrying 2/5 ")))
        (cl-letf (((symbol-function 'message) (lambda (fmt &rest args) (setq msg (apply #'format fmt args)))))
          (scooter-run-status))
        (should (string-match-p "Setup stalled: the sandbox pod has not been Ready for 5m (pod Pending) Retrying (2/5)\\.\\'" msg))
        ;; Output clears it.
        (scooter-agent-shell--on-notification (scooter-run-status-test--event buf :status ""))
        (should-not scooter-agent-shell--run-status)
        (should (equal header-line-format "agent header"))))))

(ert-deftest scooter-run-status-test-from-elsewhere ()
  ;; Outside a shell it reports the waiting one, else says none is.
  (let (shell)
    (scooter-test--in-shell
      (setq shell (current-buffer))
      (scooter-agent-shell--set-run-status '((status . "starting")))
      (with-temp-buffer
        (let (msg)
          (cl-letf (((symbol-function 'message) (lambda (fmt &rest args) (setq msg (apply #'format fmt args)))))
            (scooter-run-status))
          (should (string-match-p "Starting: waiting for the sandbox" msg))
          (should (string-prefix-p (buffer-name shell) msg))))
      (scooter-agent-shell--set-run-status '((status . ""))))
    (with-temp-buffer
      (should-error (scooter-run-status) :type 'user-error))))

;;; scooter-run-status-test.el ends here
