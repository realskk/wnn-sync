;;; wnn-sync-frequency-apply.el --- Durable frequency application -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit backend callbacks only; no Tamago/HTTP adapter or runtime hooks.
;; Target lock precedes state lock.  In-flight state is never inferred from
;; a matching current frequency after a restart or connection failure.
;;; Code:
(require 'cl-lib)
(require 'wnn-sync-frequency-state)
(require 'wnn-sync-target-lock)

(define-error 'wnn-sync-frequency-review-required "Wnn frequency state needs inspection")
(cl-defstruct (wnn-sync-frequency-backend (:constructor wnn-sync-frequency-backend-create))
  read set save)
(defvar wnn-sync-frequency-apply--counter 0)

(defun wnn-sync-frequency-apply--id ()
  "Create a journal identifier, not an authentication token."
  (let ((hex (substring (secure-hash 'sha256
                                    (format "%S:%s:%s:%s" (current-time) (emacs-pid)
                                            (random) (cl-incf wnn-sync-frequency-apply--counter))) 0 32)))
    (aset hex 12 ?4) (aset hex 16 ?8)
    (format "%s-%s-%s-%s-%s" (substring hex 0 8) (substring hex 8 12)
            (substring hex 12 16) (substring hex 16 20) (substring hex 20 32))))

(defun wnn-sync-frequency-apply--lock-path (file)
  (unless (and (stringp file) (file-name-absolute-p file) (not (file-remote-p file))
               (not (file-symlink-p file)))
    (error "Target lock must be a local absolute path"))
  (file-truename file))

(defun wnn-sync-frequency-apply--call (identity epoch lock-file function)
  "Call FUNCTION with state and both locks; reject a mismatched lock binding."
  (let ((target (wnn-sync-frequency-apply--lock-path lock-file)))
    (wnn-sync-target-lock-call
     target
     (lambda (guard)
       (wnn-sync-frequency-state--locked
        nil
        (lambda (file)
          (let* ((loaded (wnn-sync-frequency-state--read file identity epoch))
                 (state (car loaded)))
            (unless (and state (memq (wnn-sync-frequency-state--get "frequency_state_version" state) '(3 4))
                         (equal target (wnn-sync-frequency-state--get "target_lock" state)))
              (error "Explicit journal upgrade and matching target lock required"))
            (funcall guard)
            (funcall function file state (cdr loaded) guard))))))))

(defun wnn-sync-frequency-apply--clear (state)
  (unless (eq :null (wnn-sync-frequency-state--get "pending" state))
    (signal 'wnn-sync-frequency-review-required '("Recover or inspect the pending application first"))))

(defun wnn-sync-frequency-apply--gate-clear (state guard)
  "Require both the private journal and shared gate to be clear."
  (wnn-sync-frequency-apply--clear state)
  (when (funcall guard 'status)
    (signal 'wnn-sync-frequency-review-required '("Shared frequency gate is blocked"))))

(defun wnn-sync-frequency-apply-upgrade (identity epoch lock-file)
  "Explicitly upgrade a stable v1/v2 file to the shared-gate v3 journal.
Preserve exact bytes in .v1.bak/.v2.bak.  Never clear an existing pending write."
  (let ((target (wnn-sync-frequency-apply--lock-path lock-file)))
    (wnn-sync-target-lock-call
     target
     (lambda (guard)
       (wnn-sync-frequency-state--locked
        nil
        (lambda (file)
          (let* ((loaded (wnn-sync-frequency-state--read file identity epoch))
                 (state (car loaded)) (raw (cdr loaded))
                 (version (wnn-sync-frequency-state--get "frequency_state_version" state)))
            (unless state (error "Initialize observations explicitly first"))
            (when (and (>= version 2)
                       (not (equal target (wnn-sync-frequency-state--get "target_lock" state))))
              (error "Journal is bound to another lock"))
            (unless (>= version 3)
              (when (or (and (= version 2)
                             (not (eq :null (wnn-sync-frequency-state--get "pending" state))))
                        (funcall guard 'status))
                (signal 'wnn-sync-frequency-review-required '("Old journal or shared gate is pending")))
              (let ((backup (format "%s.v%s.bak" file version)) temporary)
                (if (or (file-exists-p backup) (file-symlink-p backup))
                    (unless (equal raw (cdr (wnn-sync-frequency-state--read backup identity epoch)))
                      (error "Existing backup does not match previous state"))
                  (unwind-protect
                      (progn
                        (setq temporary (make-temp-file (concat file ".backup-")))
                        (set-file-modes temporary #o600)
                        (let ((coding-system-for-write 'no-conversion) (write-region-inhibit-fsync nil))
                          (write-region raw nil temporary nil 'silent))
                        (rename-file temporary backup nil)
                        (setq temporary nil))
                    (when (and temporary (file-exists-p temporary)) (delete-file temporary)))))
              (when (= version 1)
                (setq state (append state `(("target_lock" . ,target) ("pending" . :null)))))
              (setf (alist-get "frequency_state_version" state nil nil #'equal) 3)
              (funcall guard)
              (wnn-sync-frequency-state--write file state raw identity epoch))
            state)))))))

(defun wnn-sync-frequency-apply--row (state word generation entry-id)
  (let ((row (wnn-sync-frequency-state--find state word)))
    (unless (and row (equal generation (wnn-sync-frequency-state--get "word_generation" row))
                 (eql entry-id (wnn-sync-frequency-state--get "entry_id" row)))
      (signal 'wnn-sync-frequency-review-required '("Word generation or entry changed")))
    row))

(defun wnn-sync-frequency-apply--snapshot (identity row backend guard)
  "Validate a normalized READ result; no raw jserver data is accepted here."
  (unless (and (wnn-sync-frequency-backend-p backend)
               (functionp (wnn-sync-frequency-backend-read backend)))
    (error "Explicit read backend required"))
  (funcall guard)
  (let* ((snapshot (funcall (wnn-sync-frequency-backend-read backend)))
         (target (wnn-sync-frequency-state--get "target" snapshot))
         (copy (wnn-sync-frequency-state--copy identity)))
    (wnn-sync-frequency-state--object
     snapshot '("target" "word" "word_generation" "entry_id" "frequency" "now"
                "match_count" "vocabulary_ready"))
    (setf (alist-get "target" copy nil nil #'equal) target)
    (unless (and (equal (wnn-sync-frequency-state--identity identity)
                        (wnn-sync-frequency-state--identity copy))
                 (equal (wnn-sync-frequency-state--word (wnn-sync-frequency-state--get "word" row))
                        (wnn-sync-frequency-state--word (wnn-sync-frequency-state--get "word" snapshot)))
                 (equal (wnn-sync-frequency-state--get "word_generation" row)
                        (wnn-sync-frequency-state--get "word_generation" snapshot))
                 (eql (wnn-sync-frequency-state--get "entry_id" row)
                      (wnn-sync-frequency-state--get "entry_id" snapshot))
                 (eql 1 (wnn-sync-frequency-state--get "match_count" snapshot))
                 (eq t (wnn-sync-frequency-state--get "vocabulary_ready" snapshot))
                 (memq (wnn-sync-frequency-state--get "now" snapshot) '(0 1)))
      (signal 'wnn-sync-frequency-review-required '("Dictionary target is not confirmed")))
    (wnn-sync-frequency-state--frequency (wnn-sync-frequency-state--get "frequency" snapshot))
    (funcall guard)
    snapshot))

(defun wnn-sync-frequency-apply--capture (row snapshot)
  (let ((difference (- (wnn-sync-frequency-state--get "frequency" snapshot)
                       (wnn-sync-frequency-state--get "reference_frequency" row))))
    (when (< difference 0)
      (signal 'wnn-sync-frequency-review-required '("Frequency decreased")))
    (setf (alist-get "reference_frequency" row nil nil #'equal)
          (wnn-sync-frequency-state--get "frequency" snapshot)
          (alist-get "contribution_total" row nil nil #'equal)
          (+ difference (wnn-sync-frequency-state--get "contribution_total" row)))
    (wnn-sync-frequency-state--integer (wnn-sync-frequency-state--get "contribution_total" row))
    difference))

(defun wnn-sync-frequency-apply-observe (identity epoch lock-file word generation entry-id backend)
  "Observe an enrolled journal word under both locks, without dictionary writes."
  (wnn-sync-frequency-apply--call
   identity epoch lock-file
   (lambda (file state raw guard)
     (wnn-sync-frequency-apply--gate-clear state guard)
     (let* ((row (wnn-sync-frequency-apply--row state word generation entry-id))
            (snapshot (wnn-sync-frequency-apply--snapshot identity row backend guard)))
       (unless (= 0 (wnn-sync-frequency-apply--capture row snapshot))
         (setf (alist-get "revision" state nil nil #'equal)
               (1+ (wnn-sync-frequency-state--get "revision" state)))
         (funcall guard)
         (wnn-sync-frequency-state--write file state raw identity epoch))
       state))))

(defun wnn-sync-frequency-apply-call-when-clear (identity epoch lock-file function)
  "Run a cooperative mutation only when this private journal is clear.
This is not yet the Python/Web interlock or a replacement for its journal."
  (wnn-sync-frequency-apply--call
   identity epoch lock-file
   (lambda (_file state _raw guard)
     (wnn-sync-frequency-apply--gate-clear state guard)
     (funcall guard)
     (prog1 (funcall function guard) (funcall guard)))))

(defun wnn-sync-frequency-apply-recover (identity epoch lock-file backend &optional expected-state-hash)
  "Recover the owned journal without ever replaying SET.
For an uncertain write, validate the current dictionary/word, SAVE that current
value and absorb the readback as the reference.  Cumulative contributions and
request IDs never change.  Concurrent learning during this window may be lost
from the shared total, but uncertain synchronization writes are never counted."
  (wnn-sync-frequency-apply--call
   identity epoch lock-file
   (lambda (file state raw guard)
     (when (and expected-state-hash
                (not (equal expected-state-hash (secure-hash 'sha256 raw))))
       (signal 'wnn-sync-frequency-review-required '("Recovery request state changed")))
     (let* ((pending (wnn-sync-frequency-state--get "pending" state))
            (blocked (funcall guard 'status)))
       (if (eq pending :null)
           (when blocked
             (signal 'wnn-sync-frequency-review-required '("Orphan shared frequency gate")))
         (let ((phase (wnn-sync-frequency-state--get "phase" pending))
               (token (wnn-sync-frequency-state--get "transaction_id" pending))
               (row (wnn-sync-frequency-state--find state (wnn-sync-frequency-state--get "word" pending))))
           (unless (and (or (null blocked) (equal blocked token))
                        (or (member phase '("prepared" "complete")) (equal blocked token)))
             (signal 'wnn-sync-frequency-review-required '("Write gate identity is unknown")))
           ;; Supervised requests must prove even a completed transaction in
           ;; this same critical section before clearing its durable record.
           (when (and expected-state-hash (equal phase "complete"))
             (let ((snapshot (wnn-sync-frequency-apply--snapshot identity row backend guard)))
               (when (< (wnn-sync-frequency-state--get "frequency" snapshot)
                        (max (wnn-sync-frequency-state--get "reference_frequency" row)
                             (wnn-sync-frequency-state--get "expected_frequency" pending)))
                 (signal 'wnn-sync-frequency-review-required '("Completed recovery frequency decreased")))))
           (unless (equal phase "complete")
             (let ((snapshot (wnn-sync-frequency-apply--snapshot identity row backend guard)))
               (when (< (wnn-sync-frequency-state--get "frequency" snapshot)
                        (if (equal phase "prepared")
                            (wnn-sync-frequency-state--get "before_frequency" pending)
                          (wnn-sync-frequency-state--get "expected_frequency" pending)))
                 (signal 'wnn-sync-frequency-review-required '("Uncertain old SET may still exceed the current value")))
               (unless (equal phase "prepared")
                 (unless (and (functionp (wnn-sync-frequency-backend-save backend))
                              (eq t (funcall (wnn-sync-frequency-backend-save backend))))
                   (error "Recovery SAVE was not acknowledged"))
                 (setq snapshot (wnn-sync-frequency-apply--snapshot identity row backend guard))
                 (let ((readback (wnn-sync-frequency-state--get "frequency" snapshot)))
                   (when (< readback (wnn-sync-frequency-state--get "expected_frequency" pending))
                     (signal 'wnn-sync-frequency-review-required '("Uncertain old SET may still exceed recovery readback")))
                   (setf (alist-get "reference_frequency" row nil nil #'equal) readback
                         (alist-get "readback_frequency" pending nil nil #'equal) readback
                         (alist-get "phase" pending nil nil #'equal) "complete"
                         (alist-get "revision" state nil nil #'equal)
                         (1+ (wnn-sync-frequency-state--get "revision" state)))
                   ;; Do not invent an applied marker. A normal later cycle
                   ;; can perform an idempotent SET after proving the current
                   ;; baseline, using the same participant and requests.
                   (wnn-sync-frequency-state--write file state raw identity epoch)
                   (setq raw (cdr (wnn-sync-frequency-state--read file identity epoch)))))))
           (when (or blocked (equal phase "complete")) (funcall guard 'end token))
           (setf (alist-get "pending" state nil nil #'equal) :null
                 (alist-get "revision" state nil nil #'equal)
                 (1+ (wnn-sync-frequency-state--get "revision" state)))
           (funcall guard)
           (wnn-sync-frequency-state--write file state raw identity epoch)))
       state))))

(defun wnn-sync-frequency-apply-run
    (identity epoch lock-file word generation entry-id planner backend &optional checkpoint)
  "Apply one explicit plan through BACKEND, persisting every uncertain boundary.
PLANNER receives a copy of the observed row and returns a logical goal, not a
usage count.  SET receives the bounded, representable frequency, returns t on
confirmed success, and preserves NOW.  SAVE returns t on confirmed success.
CHECKPOINT is for fault injection, never for production HTTP waiting."
  (unless (and (functionp planner) (wnn-sync-frequency-backend-p backend)
               (functionp (wnn-sync-frequency-backend-set backend))
               (functionp (wnn-sync-frequency-backend-save backend)))
    (error "Explicit planner, setter and saver required"))
  (wnn-sync-frequency-apply--call
   identity epoch lock-file
   (lambda (file state raw guard)
     (wnn-sync-frequency-apply--gate-clear state guard)
     ;; Six checkpoints are needed; do not fail predictably after a write.
     (when (> (+ 6 (wnn-sync-frequency-state--get "revision" state))
              wnn-sync-frequency-state--max-integer)
       (error "Journal revision exhausted"))
     (let* ((row (wnn-sync-frequency-apply--row state word generation entry-id))
            (snapshot (wnn-sync-frequency-apply--snapshot identity row backend guard))
            (_ (wnn-sync-frequency-apply--capture row snapshot))
            (goal (funcall planner (wnn-sync-frequency-state--copy row)))
            (expected (wnn-sync-frequency-state--quantize goal))
            (before (wnn-sync-frequency-state--get "frequency" snapshot))
            (now (wnn-sync-frequency-state--get "now" snapshot))
            (pending (wnn-sync-frequency-state--copy
                      `(("transaction_id" . ,(wnn-sync-frequency-apply--id)) ("phase" . "prepared")
                       ("word" . ,word) ("word_generation" . ,generation) ("entry_id" . ,entry-id)
                       ("before_frequency" . ,before) ("before_now" . ,now)
                       ("contribution_total" . ,(wnn-sync-frequency-state--get "contribution_total" row))
                       ("target_frequency" . ,goal) ("expected_frequency" . ,expected)
                       ("readback_frequency" . :null)))))
       (cl-labels ((point (name) (when checkpoint (funcall checkpoint name)))
                   (commit ()
                     (funcall guard)
                     (setf (alist-get "revision" state nil nil #'equal)
                           (1+ (wnn-sync-frequency-state--get "revision" state)))
                     (wnn-sync-frequency-state--write file state raw identity epoch)
                     (setq raw (cdr (wnn-sync-frequency-state--read file identity epoch)))))
         (setf (alist-get "pending" state nil nil #'equal) pending)
         (commit) (point 'prepared)
         (funcall guard 'begin (wnn-sync-frequency-state--get "transaction_id" pending))
         (point 'gate-blocked)
         (setf (alist-get "phase" pending nil nil #'equal) "writing")
         (commit) (point 'writing)
         (funcall guard)
         (unless (or (= expected before)
                     (eq t (funcall (wnn-sync-frequency-backend-set backend) expected)))
           (error "Frequency setting was not acknowledged"))
         (point 'after-set)
         (funcall guard)
         (setf (alist-get "phase" pending nil nil #'equal) "applied")
         (commit) (point 'applied)
         (funcall guard)
         (unless (eq t (funcall (wnn-sync-frequency-backend-save backend)))
           (error "Dictionary save was not acknowledged"))
         (point 'after-save)
         (setq snapshot (wnn-sync-frequency-apply--snapshot identity row backend guard))
         (when (< (wnn-sync-frequency-state--get "frequency" snapshot) before)
           (signal 'wnn-sync-frequency-review-required '("Saved frequency decreased")))
         (setf (alist-get "phase" pending nil nil #'equal) "saved"
               (alist-get "readback_frequency" pending nil nil #'equal)
               (wnn-sync-frequency-state--get "frequency" snapshot))
         (commit) (point 'saved)
         (setf (alist-get "reference_frequency" row nil nil #'equal)
               (wnn-sync-frequency-state--get "frequency" snapshot)
               (alist-get "phase" pending nil nil #'equal) "complete")
         (commit) (point 'reference-recorded)
         (funcall guard 'end (wnn-sync-frequency-state--get "transaction_id" pending))
         (point 'gate-cleared)
         (setf (alist-get "pending" state nil nil #'equal) :null)
         (commit) (point 'complete)
         state)))))

(provide 'wnn-sync-frequency-apply)
;;; wnn-sync-frequency-apply.el ends here
