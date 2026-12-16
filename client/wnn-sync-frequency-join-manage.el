;;; wnn-sync-frequency-join-manage.el --- Coordinate one explicit enrollment cycle -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit start only; loading installs no timer or startup hook.  One cycle
;; discovers/selects/runs at most one word and restores only safe prior modes.
;; Uses the existing join session's idle/poll settings, not a daily auto loop.
;;; Code:
(require 'wnn-sync-frequency-join-select)
(require 'wnn-sync-frequency-join-session)
(defvar wnn-fjmanage--active nil)

(defun wnn-fjmanage--key (args)
  (wnn-sync-frequency-state--copy (wnn-fjoin-session--key args)))

(defun wnn-fjmanage--foreign (job)
  (or wnn-fjoin-session--active
      (and wnn-fjrunner--active (not (eq wnn-fjrunner--active (plist-get job :run))))
      (and wnn-fjoin-client--active
           (not (eq wnn-fjoin-client--active (plist-get (plist-get job :run) :child))))))

(defun wnn-fjmanage--hold-restoration (job)
  (dolist (key '(:vocabulary :frequency))
    (when (plist-get job key) (setf (plist-get job key) 'held)))
  (setf (plist-get job :restored) t))

(defun wnn-fjmanage--finish (job phase &optional failure)
  (when (plist-get job :active)
    (setf (plist-get job :active) nil (plist-get job :phase) phase (plist-get job :error) failure)
    (when (timerp (plist-get job :timer)) (cancel-timer (plist-get job :timer)))
    (setf (plist-get job :timer) nil)
    (when (eq job wnn-fjmanage--active) (setq wnn-fjmanage--active nil))
    (let ((run (plist-get job :run)) (selection (plist-get job :selection)))
      (when run (wnn-sync-frequency-join-runner-cancel run))
      (when selection (wnn-sync-frequency-join-select-cancel selection)))
    (condition-case nil
        (cond
         ((not (or (plist-get job :vocabulary) (plist-get job :frequency)))
          (setf (plist-get job :restored) t))
         ((or (wnn-fjmanage--foreign job)
                wnn-sync--running wnn-sync--async-run wnn-sync--local-operation
                wnn-sync--rpc-busy wnn-fexchange--active)
          (wnn-fjmanage--hold-restoration job))
         (t
          ;; Same argument positions/context key as the older explicit session.
          ;; Stable state allows vocabulary; compatible plan additionally allows frequency.
          (wnn-fjoin-session--restore job)))
      ((error quit) (wnn-fjmanage--hold-restoration job))))
  job)

(defun wnn-fjmanage--tick (job)
  "One work phase per tick; input/HTTP waiting performs no file IO."
  (when (and (eq job wnn-fjmanage--active) (plist-get job :active)
             (not (plist-get job :checking)))
    (setf (plist-get job :checking) t)
    (unwind-protect
        (condition-case failure
            (progn
              (unless (equal (plist-get job :key) (wnn-fjmanage--key (plist-get job :args)))
                (error "Managed join context changed"))
              (when (wnn-fjmanage--foreign job) (error "Another join owns active work"))
              (let* ((run (plist-get job :run)) (child (and run (plist-get run :child))))
                (cond
                 ((and run (not (plist-get run :active)))
                  (wnn-fjmanage--finish job (plist-get run :phase) (plist-get run :error)))
                 ((and child (plist-get child :active) (not (plist-get child :response)))
                  (setf (plist-get job :phase) 'http-wait))
                 ((not (funcall (plist-get job :ready)))
                  (setf (plist-get job :phase) 'waiting-idle))
                 (run
                  (wnn-sync-frequency-join-runner-continue run)
                  (if (plist-get run :active)
                      (setf (plist-get job :phase) (plist-get run :phase))
                    (wnn-fjmanage--finish job (plist-get run :phase) (plist-get run :error))))
                 ((null (plist-get job :selection))
                  (let ((args (plist-get job :args)))
                    (setf (plist-get job :selection)
                          (wnn-sync-frequency-join-select-begin
                           (nth 0 args) (nth 1 args) (nth 2 args) (nth 5 args))
                          (plist-get job :phase) 'selecting)))
                 ((eq 'launch (plist-get job :stage))
                  (let* ((selection (plist-get job :selection))
                         (result (wnn-sync-frequency-join-select-result selection))
                         (selected (plist-get result :selected)))
                    (if (not selected)
                        (wnn-fjmanage--finish job 'done)
                      (let ((reader (funcall (plist-get job :factory)
                                             (wnn-sync-frequency-state--copy selected))))
                        (when (and (eq job wnn-fjmanage--active) (plist-get job :active))
                          (setf (plist-get job :run)
                                (wnn-sync-frequency-join-select-start
                                 selection reader (plist-get job :ready))
                                (plist-get job :phase) 'ready))))))
                 (t
                  (let ((status (wnn-sync-frequency-join-select-step (plist-get job :selection))))
                    (setf (plist-get job :phase) 'selecting)
                    (when (eq 'done (plist-get status :phase))
                      (setf (plist-get job :stage) 'launch)))))))
          ((error quit) (wnn-fjmanage--finish job 'failed (car failure))))
      (setf (plist-get job :checking) nil))))

(defun wnn-fjmanage--start (args factory vocabulary frequency &optional ready)
  (when (or wnn-fjmanage--active wnn-fjoin-session--active wnn-fjrunner--active wnn-fjoin-client--active
            wnn-sync--running wnn-sync--async-run wnn-sync--local-operation
            wnn-sync--rpc-busy wnn-fexchange--active)
    (error "Finish existing operations before managing enrollment"))
  (unless (and (functionp factory) (or (null ready) (functionp ready))
               (numberp wnn-sync-frequency-join-session-idle-delay)
               (>= wnn-sync-frequency-join-session-idle-delay 0)
               (numberp wnn-sync-frequency-join-session-poll-seconds)
               (>= wnn-sync-frequency-join-session-poll-seconds 1))
    (error "Invalid managed enrollment factory or idle/poll options"))
  (wnn-fclient--config (nth 0 args))
  (wnn-sync-frequency-state--uuid (nth 1 args))
  (let ((job (list :active t :phase 'starting :stage 'select :args args :factory factory
                   :key (wnn-fjmanage--key args) :ready (or ready #'wnn-fjoin-session--ready)
                   :vocabulary vocabulary :frequency frequency :frequency-not-before nil
                   :selection nil :run nil :timer nil :checking nil :error nil :restored nil)))
    (setq wnn-fjmanage--active job)
    (condition-case failure
        (progn
          (when wnn-sync-frequency-auto-mode (wnn-sync-frequency-auto-mode -1))
          (when wnn-sync-auto-mode (wnn-sync-auto-mode -1))
          (setf (plist-get job :phase) 'waiting-idle
                (plist-get job :timer)
                (run-at-time wnn-sync-frequency-join-session-poll-seconds
                             wnn-sync-frequency-join-session-poll-seconds #'wnn-fjmanage--tick job)))
      ((error quit) (wnn-fjmanage--finish job 'failed (car failure))))
    job))

(defun wnn-sync-frequency-join-manage-start
    (identity epoch lock plan-file reader-factory &optional ready)
  "Explicitly manage at most one eligible word, pausing prior automatic modes.
READER-FACTORY receives a complete selected operation and returns a checked
read-only dictionary reader.  Discovery and work wait for keyboard idle.
Return an opaque job; print only manage-status, never this handle.
READY optionally supplies a stricter background readiness predicate.
No startup installation, daily auto enrollment or repeated cycling is enabled."
  (wnn-fjmanage--start
   (list (wnn-sync-frequency-state--copy identity) (copy-sequence epoch)
         (wnn-sync-frequency-apply--lock-path lock) nil nil (expand-file-name plan-file))
   reader-factory (and wnn-sync-auto-mode t) (and wnn-sync-frequency-auto-mode t) ready))

(defun wnn-sync-frequency-join-manage-resume (previous)
  "Explicitly resume after failure/cancel, retaining prior held mode intentions.
This scans durable records again and never reuses stale selection snapshots.
Startup reconstruction after an Emacs restart remains separate integration."
  (when (plist-get previous :active) (error "Managed enrollment is still active"))
  (unless (and (plist-get previous :restored)
               (equal (plist-get previous :key) (wnn-fjmanage--key (plist-get previous :args))))
    (error "Managed enrollment cleanup or context changed"))
  (wnn-fjmanage--start (plist-get previous :args) (plist-get previous :factory)
                      (and (plist-get previous :vocabulary) t)
                      (and (plist-get previous :frequency) t) (plist-get previous :ready)))

(defun wnn-sync-frequency-join-manage-stop (job)
  "Cancel this cycle, retain all durable stages and restore only safe modes."
  (wnn-fjmanage--finish job 'cancelled)
  (wnn-sync-frequency-join-manage-status job))

(defun wnn-sync-frequency-join-manage-status (job)
  "Return bounded status without file IO, credentials or internal handles."
  (list :active (and (plist-get job :active) t) :phase (plist-get job :phase)
        :error (plist-get job :error) :vocabulary-restoration (plist-get job :vocabulary)
        :frequency-restoration (plist-get job :frequency)))

(provide 'wnn-sync-frequency-join-manage)
;;; wnn-sync-frequency-join-manage.el ends here
