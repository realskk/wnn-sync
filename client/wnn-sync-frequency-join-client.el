;;; wnn-sync-frequency-join-client.el --- Explicit asynchronous joins -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Development glue only.  No timer, startup hook or automatic retry.
;; Network callbacks only queue bounded data.  Continue performs local work.
;;; Code:
(require 'wnn-sync-frequency-join-install)
(require 'wnn-sync-frequency-async-http)
(defvar wnn-fjoin-client--active nil)

(defun wnn-fjoin-client--context-key ()
  "Pin non-secret configuration without reading state or plan files."
  (list wnn-sync-server-url wnn-sync-auth-user wnn-sync-source
        (expand-file-name wnn-sync-frequency-state-file)
        (expand-file-name wnn-sync-word-origin-directory)
        (expand-file-name wnn-sync-frequency-join-directory)
        wnn-sync-target-lock-program wnn-sync-vocabulary-lock-file
        wnn-sync-progress-file wnn-sync-outbox-directory
        wnn-sync-receive-backend wnn-sync-ud-dictionary))

(defun wnn-fjoin-client--key (plan)
  (append (wnn-fjoin-client--context-key)
          (list (secure-hash 'sha256
                            (or (wnn-sync-frequency-state--read-bytes plan)
                                (error "Plan missing"))))))

(defun wnn-fjoin-client--idle ()
  (when (or (bound-and-true-p wnn-sync-auto-mode)
            (bound-and-true-p wnn-sync-frequency-auto-mode)
            (bound-and-true-p wnn-fexchange--active)
            wnn-sync--running wnn-sync--async-run wnn-sync--rpc-busy wnn-sync--local-operation)
    (error "Stop automatic modes and finish other operations first")))

(defun wnn-fjoin-client--close (run phase &optional failure)
  (setf (plist-get run :active) nil (plist-get run :phase) phase
        (plist-get run :error) failure (plist-get run :response) nil)
  (when (eq run wnn-fjoin-client--active) (setq wnn-fjoin-client--active nil))
  (let ((request (plist-get run :request)))
    (when (and (wnn-sync--request-p request) (wnn-sync--request-active request))
      (wnn-sync-frequency-async-http-cancel request)))
  run)

(defun wnn-fjoin-client--queue (run status buffer)
  "Parse and queue only; never acquire locks, save files or run RPC."
  (when (and (eq run wnn-fjoin-client--active) (plist-get run :active)
             (not (plist-get run :response)))
    (let ((result status) reply)
      (when (eq status 'response)
        (setq result (wnn-fasync-http--status buffer)))
      (when (eq result 'response)
        (condition-case nil
            (setq reply (wnn-fclient--response buffer))
          ((error quit) (setq result 'invalid-response))))
      (setf (plist-get run :response) (cons result reply)))))

(defun wnn-sync-frequency-join-client-start
    (identity epoch lock operation expected-add plan-file reader &optional prepare-guard)
  "Persist the OPERATION join request, then start HTTPS without waiting.
Use only an already cached, scoped credential.  No implicit auth prompt.
Automatic modes must already be stopped.  A timeout never replaces the
saved request; call this entry again with the same context to replay it.
PREPARE-GUARD, when supplied, runs under the target lock before intent writes.
Return an internal run handle; never print the entire handle."
  (when wnn-fjoin-client--active (error "Another join request is active"))
  (wnn-fjoin-client--idle)
  (wnn-fclient--config identity)
  (unless (and (functionp reader) (wnn-sync--auto-auth-ready-p))
    (user-error "Authenticate explicitly and supply a read-only reader first"))
  (setq lock (wnn-sync-frequency-apply--lock-path lock)
        plan-file (expand-file-name plan-file))
  (let* ((intent (wnn-fjinstall--target
                  lock (lambda (_guard)
                         (wnn-fjinstall--state identity epoch lock)
                         (when prepare-guard (funcall prepare-guard))
                         (wnn-sync-frequency-join-prepare identity epoch operation expected-add))))
         (run (list :active t :phase 'http-wait :identity (wnn-sync-frequency-state--copy identity)
                    :epoch epoch :lock lock :operation operation :plan plan-file :reader reader
                    :key (wnn-fjoin-client--key plan-file) :request nil :response nil :error nil)))
    (when (equal "held" (wnn-fjoin--get "phase" intent))
      (error "Held join requires review"))
    (setq wnn-fjoin-client--active run)
    (condition-case failure
        (setf (plist-get run :request)
              (wnn-sync--post
               (concat wnn-sync-server-url "frequency/join")
               (wnn-sync-frequency-state--copy (wnn-fjoin--get "body" intent))
               (cdr wnn-sync--credential)
               (lambda (status buffer) (wnn-fjoin-client--queue run status buffer))))
      ((error quit)
       (wnn-fjoin-client--close run 'failed (car failure))))
    run))

(defun wnn-sync-frequency-join-client-cancel (run)
  "Cancel RUN and ignore late callbacks; keep all durable request records."
  (when (plist-get run :active)
    (wnn-fjoin-client--close run 'cancelled)
    (when (plist-get run :request)
      (wnn-sync-frequency-async-http-cancel (plist-get run :request))))
  (wnn-sync-frequency-join-client-status run))

(defun wnn-sync-frequency-join-client-continue (run ready-p)
  "Process queued RUN data only when caller's READY-P explicitly permits it.
READY-P is the future scheduler's idle/context gate.  No timer is installed.
A ready receipt is saved before local state/plan installation.  On failure
retain those durable stages and restart explicitly with the same request."
  (unless (functionp ready-p) (error "Explicit local-work gate required"))
  (when (and (plist-get run :active) (eq run wnn-fjoin-client--active))
    (condition-case failure
        (progn
          (wnn-fjoin-client--idle)
          (wnn-fclient--config (plist-get run :identity))
          (unless (equal (butlast (plist-get run :key)) (wnn-fjoin-client--context-key))
            (error "Join runtime context changed"))
          (when (and (plist-get run :response) (funcall ready-p)
                     (plist-get run :active) (eq run wnn-fjoin-client--active))
            (unless (equal (plist-get run :key) (wnn-fjoin-client--key (plist-get run :plan)))
              (error "Join plan changed"))
            (let ((reply (plist-get run :response)))
              (if (not (eq 'response (car reply)))
                  (wnn-fjoin-client--close run 'failed (car reply))
                (setf (plist-get run :phase) 'receipt)
                (let ((accepted
                       (wnn-fjinstall--target
                        (plist-get run :lock)
                        (lambda (_guard)
                          (wnn-sync-frequency-join-acknowledge
                           (plist-get run :identity) (plist-get run :epoch)
                           (plist-get run :operation) (cdr reply))))))
                  (if (equal "held" (wnn-fjoin--get "phase" accepted))
                      (wnn-fjoin-client--close run 'held (wnn-fjoin--get "state_status" accepted))
                    (setf (plist-get run :phase) 'install)
                    (wnn-sync-frequency-join-install
                     (plist-get run :identity) (plist-get run :epoch) (plist-get run :lock)
                     (plist-get run :operation) (plist-get run :plan) (plist-get run :reader))
                    (wnn-fjoin-client--close run 'done)))))))
      ((error quit)
       (wnn-fjoin-client--close run 'failed (car failure)))))
  (wnn-sync-frequency-join-client-status run))

(defun wnn-sync-frequency-join-client-status (run)
  "Return bounded non-secret status fields only, without any IO."
  (list :active (and (plist-get run :active) t) :phase (plist-get run :phase)
        :response-queued (and (plist-get run :response) t) :error (plist-get run :error)))

(provide 'wnn-sync-frequency-join-client)
;;; wnn-sync-frequency-join-client.el ends here
