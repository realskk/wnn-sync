;;; wnn-sync-frequency-join-recovery.el --- Inspect durable join recovery stages -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit one-operation inspection under the existing target lock.  No HTTP,
;; RPC, journal/state/plan writes or automatic restarts.  Never invent a request
;; ID or reset a baseline: return a bounded advisory action for a future runner.
;;; Code:
(require 'wnn-sync-frequency-join-install)

(defun wnn-fjrecover--latest (identity word)
  "Read stable local vocabulary progress and return its latest WORD change."
  (let* ((progress (wnn-sync--read-progress
                    (wnn-sync--progress-identity (wnn-fjoin--get "target" identity))))
         (key (wnn-sync-frequency-state--word word)))
    (unless (and progress (eq :null (wnn-fjoin--get "pending" progress)))
      (error "Stable vocabulary progress required for join recovery"))
    (let ((pidentity (wnn-fjoin--get "identity" progress)))
      (unless (wnn-origin--same-identity
               (wnn-fjoin--origin-identity identity)
               `(("source" . ,(wnn-fjoin--get "source" pidentity))
                 ("server_url" . ,(wnn-fjoin--get "server_url" pidentity))
                 ("auth_user" . ,(wnn-fjoin--get "auth_user" pidentity))
                 ("target" . ,(wnn-fjoin--get "local_target" pidentity))))
        (error "Recovery vocabulary identity changed")))
    (cons progress
          (cl-find key (wnn-fjoin--get "words" progress) :test #'equal
                   :key (lambda (change)
                          (wnn-sync-frequency-state--word (wnn-fjoin--get "word" change)))))))

(defun wnn-sync-frequency-join-recovery-inspect (identity epoch lock operation plan-file)
  "Inspect one OPERATION's durable stages without relying on an old run handle.
Return an advisory :action: new-request, replay-request, install, installed or
held.  Existing request IDs are retained.  Invalid or conflicting metadata is
an error, never permission to create a replacement request.  This acquires
the existing target lock; automatic modes must be paused and other operations
finished by the eventual caller.  No dictionary query or actual resume here."
  (when (or (bound-and-true-p wnn-sync-auto-mode)
            (bound-and-true-p wnn-sync-frequency-auto-mode)
            (bound-and-true-p wnn-fexchange--active)
            wnn-sync--running wnn-sync--async-run wnn-sync--rpc-busy wnn-sync--local-operation)
    (error "Pause automatic modes and finish other operations before recovery inspection"))
  (wnn-sync-frequency-state--identity identity)
  (wnn-sync-frequency-state--uuid epoch)
  (wnn-sync-frequency-state--uuid operation)
  (setq lock (wnn-sync-frequency-apply--lock-path lock) plan-file (expand-file-name plan-file))
  (wnn-fjinstall--target
   lock
   (lambda (guard)
     (let* ((origin (wnn-fjoin--origin identity operation))
            (file (wnn-fjoin--file operation nil))
            (loaded (wnn-fjoin--read file identity epoch operation origin))
            (join (car loaded)) (body (wnn-fjoin--get "body" join))
            (word (wnn-fjoin--get "word" (wnn-fjoin--get "change" (car origin))))
            (expected (if join (wnn-fjoin--get "expected_add_operation_id" body) operation))
            (active-file (concat (file-name-sans-extension file) ".install.json"))
            (completed-directory (expand-file-name "completed/" (file-name-directory file)))
            (completed-file (expand-file-name (file-name-nondirectory active-file) completed-directory))
            (active (wnn-fjinstall--read active-file))
            (completed (progn
                         (when (file-exists-p completed-directory)
                           (wnn-origin--private (directory-file-name completed-directory) t))
                         (wnn-fjinstall--read completed-file)))
            (job (car (or active completed)))
            (state (wnn-fjinstall--state identity epoch lock))
            (current (or (wnn-fjinstall--read plan-file) (error "Existing plan required")))
            (plan (wnn-fjinstall--plan (car current) identity epoch))
            (row (wnn-sync-frequency-state--find state word))
            (vocabulary (wnn-fjrecover--latest identity word))
            (latest (cdr vocabulary))
            (phase (wnn-fjoin--get "phase" join)) action reason)
       (when (file-exists-p (file-name-directory file))
         (dolist (other (directory-files (file-name-directory file) t "\\.install\\.json\\'" t 2))
           (unless (equal other active-file)
             (error "Recover the other pending installation before this word"))))
       (when (and active completed) (error "Both pending and archived installation records exist"))
       (when job
         (unless (equal "accepted" phase) (error "Installation lacks its accepted join receipt"))
         (let ((seed (wnn-fjinstall--seed join)))
           (wnn-fjinstall--job job identity epoch operation loaded plan-file lock seed)
           (when (and completed (not (equal "done" (wnn-fjoin--get "phase" job))))
             (error "Archived installation is not complete"))
           (if (equal "done" (wnn-fjoin--get "phase" job))
               (progn
                 (wnn-fjinstall--compatible plan state)
                 (unless row (error "Completed enrollment row is missing"))
                 (dolist (key '("word_generation" "entry_id" "initial_frequency"))
                   (unless (equal (wnn-fjoin--get key row) (wnn-fjoin--get key seed))
                     (error "Completed enrollment differs from intent")))
                 ;; A done record not yet archived must still go through the
                 ;; installer's validation/archive path before another word.
                 (setq action (if active 'install 'installed)))
             (unless (or (equal (secure-hash 'sha256 (cdr current))
                                (wnn-fjoin--get "before_plan_sha256" job))
                         (equal plan (wnn-fjoin--get "after_plan" job)))
               (error "Plan changed outside pending installation"))
             (wnn-fjinstall--compatible plan state seed)
             (setq action 'install))))
       (unless job
         (wnn-fjinstall--compatible plan state)
         (when row (error "Word was enrolled without this installation record"))
         (setq action (cond ((null join) 'new-request)
                            ((equal "prepared" phase) 'replay-request)
                            ((equal "accepted" phase) 'install)
                            ((equal "held" phase) 'held)
                            (t (error "Unrecognized join stage")))))
       ;; A durable receipt is not permission to revive a deleted/recreated word.
       (setq reason (cond ((equal "held" phase) (wnn-fjoin--get "state_status" join))
                          ((null latest) 'vocabulary-not-confirmed)
                          ((not (equal "add" (wnn-fjoin--get "operation" latest))) 'deleted)
                          ((not (equal expected (wnn-fjoin--get "operation_id" latest)))
                           'different-add-requires-review)))
       (when reason (setq action 'held))
       (funcall guard)
       (wnn-sync-frequency-state--copy
        (list :action action :reason reason :operation-id operation :word word
              :expected-add-operation-id expected
              :request-id (and join (wnn-fjoin--get "request_id" body))
              :state-revision (wnn-fjoin--get "revision" state)
              :applied-sequence (wnn-fjoin--get "applied_sequence" (car vocabulary))))))))

(provide 'wnn-sync-frequency-join-recovery)
;;; wnn-sync-frequency-join-recovery.el ends here
