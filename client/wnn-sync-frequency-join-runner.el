;;; wnn-sync-frequency-join-runner.el --- Explicit one-word join recovery -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; No startup integration, polling timer or automatic retry.  The caller owns
;; mode coordination and readiness.  Local continuation is one synchronous word
;; operation.  No word discovery or creation-provenance inference is done here.
;;; Code:
(require 'wnn-sync-frequency-join-recovery)
(require 'wnn-sync-frequency-join-client)
(defvar wnn-fjrunner--active nil)

(defun wnn-fjrunner--finish (run phase &optional failure)
  (setf (plist-get run :active) nil (plist-get run :phase) phase
        (plist-get run :error) failure)
  (let ((child (plist-get run :child)))
    (when (and child (plist-get child :active))
      (wnn-sync-frequency-join-client-cancel child)))
  (when (eq run wnn-fjrunner--active) (setq wnn-fjrunner--active nil)))

(defun wnn-sync-frequency-join-runner-start
    (identity epoch lock operation plan-file reader ready-p &optional expected-request prepare-guard)
  "Prepare one explicitly selected OPERATION's recovery without starting it.
READER and READY-P must be supplied by the caller.  Stop automatic modes
first.  Call continue to inspect durable stages and perform at most one
word's local installation or start asynchronous HTTPS.  A new word requires
complete candidate-set/provenance checks by the caller before this explicit
entry.  EXPECTED-REQUEST pins an existing request ID during recovery;
its disappearance must never create a replacement request.  This entry
does not scan records or enable automatic discovery.
Return an opaque handle; never print it because it retains reader closures."
  (when (or wnn-fjrunner--active wnn-fjoin-client--active
            (bound-and-true-p wnn-fjoin-session--active))
    (error "Another join runner, client or session is active"))
  (wnn-fjoin-client--idle)
  (wnn-fclient--config identity)
  (wnn-sync-frequency-state--uuid epoch)
  (wnn-sync-frequency-state--uuid operation)
  (unless (and (functionp reader) (functionp ready-p)
               (or (null prepare-guard) (functionp prepare-guard)))
    (error "Explicit dictionary reader and readiness gate required"))
  (when expected-request (wnn-sync-frequency-state--uuid expected-request))
  (setq lock (wnn-sync-frequency-apply--lock-path lock) plan-file (expand-file-name plan-file))
  (let ((run (list :active t :phase 'ready :action nil :error nil :child nil
                   :identity (wnn-sync-frequency-state--copy identity)
                   :epoch (copy-sequence epoch) :lock (copy-sequence lock)
                   :operation (copy-sequence operation) :plan plan-file
                   :expected-request (and expected-request (copy-sequence expected-request))
                   :reader reader :ready-p ready-p :prepare-guard prepare-guard
                   :key (wnn-sync-frequency-state--copy (wnn-fjoin-client--key plan-file)))))
    (setq wnn-fjrunner--active run)
    run))

(defun wnn-sync-frequency-join-runner-continue (run)
  "Continue RUN only after its explicit readiness gate permits local work.
HTTP callbacks queue data in the existing client only.  While HTTP is pending
or readiness is false, do not parse state/plan/journals.  Saved receipts take
the local installer path without HTTPS.  Errors retain durable records; a
new explicit runner reconstructs recovery from them after failure or restart."
  (when (and (eq run wnn-fjrunner--active) (plist-get run :active))
    (condition-case failure
        (let ((child (plist-get run :child)))
          (wnn-fjoin-client--idle)
          (when (and wnn-fjoin-client--active (not (eq child wnn-fjoin-client--active)))
            (error "Another join client owns the active request"))
          (unless (equal (butlast (plist-get run :key)) (wnn-fjoin-client--context-key))
            (error "Join runner configuration changed"))
          (cond
           ((and child (not (plist-get child :active)))
            (wnn-fjrunner--finish run (plist-get child :phase) (plist-get child :error)))
           ((and child (not (plist-get child :response)))
            (setf (plist-get run :phase) 'http-wait))
           ((not (funcall (plist-get run :ready-p)))
            (when (and (eq run wnn-fjrunner--active) (plist-get run :active))
              (setf (plist-get run :phase) 'waiting-idle)))
           ((and (eq run wnn-fjrunner--active) (plist-get run :active))
            ;; Readiness hooks may cancel or change context; check again first.
            (wnn-fjoin-client--idle)
            (unless (equal (plist-get run :key) (wnn-fjoin-client--key (plist-get run :plan)))
              (error "Join runner context or plan changed"))
            (if child
                (progn
                  (wnn-sync-frequency-join-client-continue child (lambda () t))
                  (unless (plist-get child :active)
                    (wnn-fjrunner--finish run (plist-get child :phase) (plist-get child :error))))
              (let* ((identity (plist-get run :identity)) (epoch (plist-get run :epoch))
                     (lock (plist-get run :lock)) (operation (plist-get run :operation))
                     (plan (plist-get run :plan))
                     (decision (wnn-sync-frequency-join-recovery-inspect
                                identity epoch lock operation plan))
                     (action (plist-get decision :action)))
                (when (and (plist-get run :expected-request)
                           (not (equal (plist-get run :expected-request)
                                       (plist-get decision :request-id))))
                  (error "Selected durable request disappeared or changed"))
                (setf (plist-get run :action) action)
                (pcase action
                  ('held (wnn-fjrunner--finish run 'held (plist-get decision :reason)))
                  ('installed (wnn-fjrunner--finish run 'done))
                  ('install
                   (setf (plist-get run :phase) 'install)
                   (wnn-sync-frequency-join-install
                    identity epoch lock operation plan (plist-get run :reader))
                   (wnn-fjrunner--finish run 'done))
                  ((or 'new-request 'replay-request)
                   (setf (plist-get run :child)
                         (wnn-sync-frequency-join-client-start
                          identity epoch lock operation (plist-get decision :expected-add-operation-id)
                          plan (plist-get run :reader)
                          (lambda ()
                            (when (plist-get run :prepare-guard)
                              (funcall (plist-get run :prepare-guard)))
                            ;; Keep the replay pin valid up to the actual write,
                            ;; not just the earlier recovery inspection.
                            (when (plist-get decision :request-id)
                              (let* ((origin (wnn-fjoin--origin identity operation))
                                     (saved (car (wnn-fjoin--read
                                                  (wnn-fjoin--file operation nil)
                                                  identity epoch operation origin))))
                                (unless (equal (plist-get decision :request-id)
                                               (wnn-fjoin--get "request_id" (wnn-fjoin--get "body" saved)))
                                  (error "Replay request changed before preparation"))))))
                         (plist-get run :phase) 'http-wait)
                   (let ((started (plist-get run :child)))
                     (unless (plist-get started :active)
                       (wnn-fjrunner--finish run (plist-get started :phase) (plist-get started :error)))))
                  (_ (error "Unknown join recovery action"))))))))
      ((error quit) (wnn-fjrunner--finish run 'failed (car failure)))))
  (wnn-sync-frequency-join-runner-status run))

(defun wnn-sync-frequency-join-runner-cancel (run)
  "Cancel RUN's active HTTP child and keep all persistent records."
  (when (plist-get run :active) (wnn-fjrunner--finish run 'cancelled))
  (wnn-sync-frequency-join-runner-status run))

(defun wnn-sync-frequency-join-runner-status (run)
  "Return bounded non-secret status without files, RPC or HTTP."
  (list :active (and (plist-get run :active) t) :phase (plist-get run :phase)
        :action (plist-get run :action) :error (plist-get run :error)
        :operation-id (plist-get run :operation)))

(provide 'wnn-sync-frequency-join-runner)
;;; wnn-sync-frequency-join-runner.el ends here
