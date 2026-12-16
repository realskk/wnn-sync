;;; wnn-sync-target-lock.el --- Cooperative target lock bridge -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit local helper only; loading installs no process, hook or timer.
;; The helper and Python use flock on the same precreated file.  This is not
;; a jserver transaction and does not exclude noncooperating input clients.
;;; Code:
(require 'cl-lib)
(require 'subr-x)

(define-error 'wnn-sync-target-lock-error "Wnn target lock failed")
(define-error 'wnn-sync-target-lock-busy "Wnn target lock is busy"
  'wnn-sync-target-lock-error)
(define-error 'wnn-sync-target-lock-recovery-required "Frequency write needs recovery"
  'wnn-sync-target-lock-error)
(defgroup wnn-sync-target-lock nil
  "Cooperative local locks for dictionary application." :group 'applications)
(defcustom wnn-sync-target-lock-program nil
  "Local wnn-dic-lock executable; nil means it has not been configured."
  :type '(choice (const nil) file) :group 'wnn-sync-target-lock)
(defcustom wnn-sync-target-lock-timeout 2.0
  "Seconds to wait for a helper protocol reply, never for stealing a lock."
  :type 'number :group 'wnn-sync-target-lock)

(defun wnn-sync-target-lock--line (process buffer)
  "Receive one bounded protocol line from PROCESS into BUFFER."
  (let ((deadline (+ (float-time) wnn-sync-target-lock-timeout)))
    (catch 'received
      (while (< (float-time) deadline)
        (accept-process-output process 0.01)
        (with-current-buffer buffer
          (when (> (buffer-size) 256)
            (signal 'wnn-sync-target-lock-error '("Oversized helper response")))
          (goto-char (point-min))
          (when (search-forward "\n" nil t)
            (let ((line (buffer-substring-no-properties (point-min) (1- (point)))))
              (delete-region (point-min) (point))
              (throw 'received line))))
        (unless (process-live-p process)
          (signal (if (and (eq (process-status process) 'exit)
                           (= (process-exit-status process) 1))
                      'wnn-sync-target-lock-busy 'wnn-sync-target-lock-error)
                  '("Helper exited before protocol confirmation"))))
      (signal 'wnn-sync-target-lock-error '("Helper reply timed out")))))

(defun wnn-sync-target-lock--exchange (process buffer command expected)
  (when (and command (not (process-live-p process)))
    (signal 'wnn-sync-target-lock-error '("Lock helper is no longer running")))
  (when command (process-send-string process (concat command "\n")))
  (unless (equal expected (wnn-sync-target-lock--line process buffer))
    (signal 'wnn-sync-target-lock-error '("Unexpected helper protocol response"))))

(defun wnn-sync-target-lock--gate (process buffer action token)
  "Exchange durable gate commands through the process holding flock."
  (unless (or (eq action 'status)
              (and (memq action '(begin end)) (stringp token)
                   (string-match-p
                    "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'"
                    token)))
    (signal 'wnn-sync-target-lock-error '("Invalid frequency gate command")))
  (unless (process-live-p process)
    (signal 'wnn-sync-target-lock-error '("Lock helper is no longer running")))
  (process-send-string process
                       (if (eq action 'status) "STATUS\n"
                         (format "%s %s\n" (if (eq action 'begin) "BEGIN" "END") token)))
  (let ((line (wnn-sync-target-lock--line process buffer)))
    (cond
     ((eq action 'status)
      (cond ((equal line "WNN-GATE 1 CLEAR") nil)
            ((string-match "\\`WNN-GATE 1 BLOCKED \\([0-9a-f-]+\\)\\'" line)
             (match-string 1 line))
            (t (signal 'wnn-sync-target-lock-error '("Invalid gate status")))))
     ((equal line (if (eq action 'begin) "WNN-GATE 1 BLOCKED" "WNN-GATE 1 CLEARED")) t)
     (t (signal 'wnn-sync-target-lock-error '("Gate change was not confirmed"))))))

(defun wnn-sync-target-lock--cleanup (process)
  (when (and process (process-live-p process))
    (ignore-errors (process-send-eof process))
    (let ((deadline (+ (float-time) 0.2)))
      (while (and (process-live-p process) (< (float-time) deadline))
        (accept-process-output process 0.01)))
    (when (process-live-p process) (delete-process process))))

(defun wnn-sync-target-lock-call (lock-file function &optional program)
  "Call FUNCTION once with a guard while holding the local LOCK-FILE.
PROGRAM defaults to `wnn-sync-target-lock-program'.  The file must have been
explicitly initialized.  No lock is created, stolen or retried on contention.
FUNCTION receives a guard: no arguments checks liveness; optional ACTION/TOKEN
access the durable gate (status, begin or end).
Helper loss or a release error propagates; the application journal must retain
any uncertain mutation.  This function cannot roll back a dictionary change."
  (setq program (or program wnn-sync-target-lock-program))
  (unless (and (functionp function) (numberp wnn-sync-target-lock-timeout)
               (> wnn-sync-target-lock-timeout 0)
               (stringp lock-file) (not (file-remote-p lock-file))
               (file-name-absolute-p lock-file)
               (stringp program) (not (file-remote-p program))
               (file-name-absolute-p program) (file-executable-p program))
    (signal 'wnn-sync-target-lock-error '("Local absolute paths and helper configuration required")))
  (let ((output (generate-new-buffer " *Wnn target lock*"))
        (errors (generate-new-buffer " *Wnn target lock errors*")) process)
    (unwind-protect
        (progn
          (setq process
                (make-process :name "wnn-target-lock" :buffer output :stderr errors
                              :command (list program lock-file)
                              :connection-type 'pipe :coding 'utf-8-unix :noquery t
                              :sentinel #'ignore))
          (wnn-sync-target-lock--exchange process output nil "WNN-LOCK 1 ACQUIRED")
          (let* ((guard (lambda (&optional action token)
                          (if action (wnn-sync-target-lock--gate process output action token)
                            (wnn-sync-target-lock--exchange process output "CHECK" "WNN-LOCK 1 HELD"))))
                 (_ (funcall guard))
                 (result (funcall function guard)))
            (funcall guard)
            (wnn-sync-target-lock--exchange process output "RELEASE" "WNN-LOCK 1 RELEASED")
            (let ((deadline (+ (float-time) wnn-sync-target-lock-timeout)))
              (while (and (process-live-p process) (< (float-time) deadline))
                (accept-process-output process 0.01)))
            (when (or (process-live-p process) (/= (process-exit-status process) 0))
              (signal 'wnn-sync-target-lock-error '("Lock release was not confirmed")))
            result))
      (wnn-sync-target-lock--cleanup process)
      (kill-buffer output)
      (kill-buffer errors))))

(provide 'wnn-sync-target-lock)
;;; wnn-sync-target-lock.el ends here
