;;; wnn-sync-frequency-join-session.el --- Explicit coordinated join session -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Loading is inert.  Explicit start owns a single polling timer and temporarily
;; pauses existing automatic modes.  This is not automatic word discovery.
;;; Code:
(require 'wnn-sync-frequency-join-client)
(require 'wnn-sync-frequency-auto)
(defcustom wnn-sync-frequency-join-session-idle-delay 30
  "Idle seconds required before processing a join response locally."
  :type 'number :group 'wnn-sync-frequency-state)
(defcustom wnn-sync-frequency-join-session-poll-seconds 1
  "Seconds between lightweight checks during an explicit join session."
  :type 'number :group 'wnn-sync-frequency-state)
(defvar wnn-fjoin-session--active nil)

(defun wnn-fjoin-session--ready ()
  (let ((idle (current-idle-time)))
    (and idle (>= (float-time idle) wnn-sync-frequency-join-session-idle-delay)
         (not (input-pending-p))
         (not (or wnn-sync--running wnn-sync--async-run
                  wnn-sync--local-operation wnn-sync--rpc-busy wnn-fexchange--active)))))

(defun wnn-fjoin-session--key (args)
  ;; Exclude the plan digest: this session intentionally appends to that plan.
  (cons (expand-file-name (nth 5 args)) (wnn-fjoin-client--context-key)))

(defun wnn-fjoin-session--restore (session)
  (let* ((args (plist-get session :args)) (identity (nth 0 args)) (epoch (nth 1 args))
         (lock (nth 2 args)) (plan-file (nth 5 args)) clear consistent)
    (condition-case nil
        (when (equal (plist-get session :key) (wnn-fjoin-session--key args))
          (wnn-fjinstall--target
           lock
           (lambda (_guard)
             (let ((state (wnn-fjinstall--state identity epoch lock)))
               (setq clear t)
               (condition-case nil
                   (let ((plan (wnn-fjinstall--plan
                                (car (wnn-fjinstall--read plan-file)) identity epoch)))
                     (wnn-fjinstall--compatible plan state)
                     (setq consistent t))
                 (error nil))))))
      (error nil))
    (dolist (pair `((:vocabulary ,(plist-get session :vocabulary) ,clear
                               wnn-sync-auto-mode ,wnn-sync-auto-mode)
                   (:frequency ,(plist-get session :frequency) ,(and clear consistent)
                              wnn-sync-frequency-auto-mode ,wnn-sync-frequency-auto-mode)))
      (let ((key (car pair)) (wanted (nth 1 pair)) (safe (nth 2 pair))
            (mode (nth 3 pair)) (enabled (nth 4 pair)))
        (setf (plist-get session key)
              (cond ((not wanted) nil)
                    (enabled t)
                    (safe
                     (condition-case nil
                         (progn
                           (funcall mode 1)
                           (when (and (eq key :frequency)
                                      (numberp (plist-get session :frequency-not-before)))
                             (setq wnn-fauto--next-at
                                   (max (float-time) (plist-get session :frequency-not-before))))
                           t)
                       (error 'held)))
                    (t 'held)))))
    (setf (plist-get session :restored) t)))

(defun wnn-fjoin-session--finish (session phase &optional failure)
  (when (plist-get session :active)
    (setf (plist-get session :active) nil (plist-get session :phase) phase
          (plist-get session :error) failure)
    (when (timerp (plist-get session :timer)) (cancel-timer (plist-get session :timer)))
    (setf (plist-get session :timer) nil)
    (when (eq session wnn-fjoin-session--active) (setq wnn-fjoin-session--active nil))
    (let ((run (plist-get session :run)))
      (when (and run (plist-get run :active)) (wnn-sync-frequency-join-client-cancel run)))
    (wnn-fjoin-session--restore session))
  session)

(defun wnn-fjoin-session--tick (session)
  "No JSON/plan IO while waiting for HTTP or keyboard idle."
  (when (and (eq session wnn-fjoin-session--active) (plist-get session :active)
             (not (plist-get session :checking)))
    (setf (plist-get session :checking) t)
    (unwind-protect
        (condition-case failure
            (let ((run (plist-get session :run)))
              (cond
               ((not (plist-get run :active))
                (wnn-fjoin-session--finish session (plist-get run :phase) (plist-get run :error)))
               ((not (plist-get run :response)) (setf (plist-get session :phase) 'http-wait))
               ((not (wnn-fjoin-session--ready)) (setf (plist-get session :phase) 'waiting-idle))
               (t
                (wnn-sync-frequency-join-client-continue run #'wnn-fjoin-session--ready)
                (unless (plist-get run :active)
                  (wnn-fjoin-session--finish session (plist-get run :phase) (plist-get run :error))))))
          ((error quit) (wnn-fjoin-session--finish session 'failed (car failure))))
      (setf (plist-get session :checking) nil))))

(defun wnn-fjoin-session--start (args wanted-vocabulary wanted-frequency)
  (when (or wnn-fjoin-session--active wnn-fjoin-client--active
            wnn-sync--running wnn-sync--async-run wnn-sync--local-operation
            wnn-sync--rpc-busy wnn-fexchange--active)
    (error "Wait for existing operations before starting a join session"))
  (unless (and (numberp wnn-sync-frequency-join-session-idle-delay)
               (>= wnn-sync-frequency-join-session-idle-delay 0)
               (numberp wnn-sync-frequency-join-session-poll-seconds)
               (>= wnn-sync-frequency-join-session-poll-seconds 1))
    (error "Invalid join polling/idle options"))
  (let ((session (list :active t :phase 'starting :args args :key (wnn-fjoin-session--key args)
                       :vocabulary wanted-vocabulary :frequency wanted-frequency
                       :timer nil :run nil :checking nil :error nil :restored nil)))
    (setq wnn-fjoin-session--active session)
    (condition-case failure
        (progn
          (when wnn-sync-frequency-auto-mode (wnn-sync-frequency-auto-mode -1))
          (when wnn-sync-auto-mode (wnn-sync-auto-mode -1))
          (setf (plist-get session :run) (apply #'wnn-sync-frequency-join-client-start args))
          (if (not (plist-get (plist-get session :run) :active))
              (wnn-fjoin-session--finish session 'failed (plist-get (plist-get session :run) :error))
            (setf (plist-get session :phase) 'http-wait
                  (plist-get session :timer)
                  (run-at-time wnn-sync-frequency-join-session-poll-seconds
                               wnn-sync-frequency-join-session-poll-seconds
                               #'wnn-fjoin-session--tick session))))
      ((error quit) (wnn-fjoin-session--finish session 'failed (car failure))))
    session))

(defun wnn-sync-frequency-join-session-start
    (identity epoch lock operation expected-add plan-file reader)
  "Explicitly pause automatic modes and start one word's join session.
Return an opaque handle.  Inspect only with the bounded status function.
A response is processed after keyboard idle; local installation remains
one synchronous word operation.  No discovery/startup automation here."
  (wnn-fjoin-session--start
   (list (wnn-sync-frequency-state--copy identity) epoch lock operation expected-add plan-file reader)
   (and wnn-sync-auto-mode t) (and wnn-sync-frequency-auto-mode t)))

(defun wnn-sync-frequency-join-session-resume (previous)
  "Explicitly resume PREVIOUS in this Emacs, preserving held restoration intent.
The underlying persistent request/state/plan records also survive restart,
but reconstructing a session after restart is a separate integration step."
  (when (plist-get previous :active) (error "Session is still running"))
  (unless (plist-get previous :restored) (error "Previous session cleanup is incomplete"))
  (unless (equal (plist-get previous :key)
                 (wnn-fjoin-session--key (plist-get previous :args)))
    (error "Previous join context changed"))
  (wnn-fjoin-session--start (plist-get previous :args)
                           (and (plist-get previous :vocabulary) t)
                           (and (plist-get previous :frequency) t)))

(defun wnn-sync-frequency-join-session-stop (session)
  "Stop the session and restore only modes whose state is safe to resume."
  (wnn-fjoin-session--finish session 'cancelled)
  (wnn-sync-frequency-join-session-status session))

(defun wnn-sync-frequency-join-session-status (session)
  "Return bounded status without IO or exposing the run/reader/credential."
  (list :active (and (plist-get session :active) t) :phase (plist-get session :phase)
        :error (plist-get session :error)
        :vocabulary-restoration (plist-get session :vocabulary)
        :frequency-restoration (plist-get session :frequency)))

(provide 'wnn-sync-frequency-join-session)
;;; wnn-sync-frequency-join-session.el ends here
