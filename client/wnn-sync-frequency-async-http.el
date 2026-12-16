;;; wnn-sync-frequency-async-http.el --- Nonblocking frequency transport -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; HTTP foundation only.  Does not start sharing, install timers or modify a
;; journal/dictionary.  A future scheduler must defer local work until idle.
;;; Code:
(require 'wnn-sync-frequency-client)

(defun wnn-fasync-http--status (buffer)
  "Return only a bounded HTTP status symbol; never retain headers or body."
  (if (not (buffer-live-p buffer)) 'invalid-response
    (with-current-buffer buffer
      (save-excursion
        (goto-char (point-min))
        (if (looking-at "HTTP/[0-9.]+ \\([1-5][0-9][0-9]\\)\\(?: \\|$\\)")
            (let ((code (match-string-no-properties 1)))
              (if (equal code "200") 'response
                (intern (concat "http-" code))))
          'invalid-response)))))

(defun wnn-sync-frequency-async-http-start (identity suffix body callback)
  "Start frequency HTTP without waiting, using the scoped session credential.
SUFFIX is frequency/state, frequency/states or frequency/contributions.
CALLBACK receives
\(STATUS REPLY) once; STATUS is response, invalid-response, a bounded
http-NNN symbol, or a redacted transport status.  REPLY is a parsed JSON
object only for response.  The callback must only queue this data;
journal edits and RPC belong to a later,
idle-checked local stage.  No target or JSON lock is held while waiting.
Return the existing cancellable HTTPS handle.  Cancelling does not establish
whether a POST was accepted: retain its persisted ID/body for later replay.
This function never prompts or reads an auth-source provider."
  (wnn-fclient--config identity)
  (unless (and (member suffix '("frequency/state" "frequency/states" "frequency/contributions"))
               (functionp callback))
    (error "Invalid frequency endpoint or callback"))
  (unless (wnn-sync--auto-auth-ready-p)
    (user-error "Authenticate explicitly before starting frequency HTTP"))
  ;; The transport callback captures no credential and performs no state IO.
  (let ((receiver
         (lambda (status buffer)
           (let ((result status) reply)
             (when (eq status 'response)
               (setq result (wnn-fasync-http--status buffer)))
             (when (eq result 'response)
               (condition-case nil
                   (setq reply (wnn-fclient--response buffer))
                 ((error quit) (setq result 'invalid-response))))
             (funcall callback result reply)))))
    (wnn-sync--post (concat wnn-sync-server-url suffix)
                    (wnn-sync-frequency-state--copy body)
                    (cdr wnn-sync--credential) receiver)))

(defun wnn-sync-frequency-async-http-cancel (request)
  "Cancel REQUEST while keeping the caller's persisted operation unchanged."
  (wnn-sync--request-cancel request))

(provide 'wnn-sync-frequency-async-http)
;;; wnn-sync-frequency-async-http.el ends here
