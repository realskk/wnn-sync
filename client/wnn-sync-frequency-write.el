;;; wnn-sync-frequency-write.el --- Deferred durable dictionary application -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit development primitives.  Metadata operations belong in the child;
;; write-rpc belongs in one short foreground RPC scope, with no journal IO.
;; No hooks, enrollment, network requests or automatic recovery on load.
;;; Code:
(require 'wnn-sync-frequency-sample)

(defun wnn-fwrite--marker (identity common row)
  (list (cons "word" (wnn-fproto--get "word" row))
        (cons "word_generation" (wnn-fproto--get "word_generation" row))
        (cons "revision" (wnn-fproto--get "revision" common))
        (cons "local_total" (wnn-fproto--get "contribution_total" row))
        (cons "target_frequency" (wnn-fclient--goal identity common row))
        (cons "reference_frequency" (wnn-fproto--get "reference_frequency" row))))
(defun wnn-fwrite--marked (state marker)
  (cl-find marker (wnn-fclient--list state "applied") :test #'equal))
(defun wnn-fwrite--mark (state marker)
  (setf (wnn-fproto--get "applied" (wnn-fproto--get "exchange" state))
        (vconcat (cl-remove-if (lambda (item) (wnn-fproto--same-word item marker))
                               (wnn-fclient--list state "applied")) (vector marker))))

(defun wnn-sync-frequency-write-plan (identity epoch lock words)
  "Read validated application tickets for up to 32 WORDS without writes."
  (wnn-fsample--words words)
  (if (= 0 (length words)) []
    (wnn-fclient--config identity)
    (wnn-fclient--edit-batch
     identity epoch lock words
     (lambda (state word)
       (let* ((row (or (wnn-sync-frequency-state--find state word) (error "Word not enrolled")))
              (common (or (wnn-fclient--common state word) (error "Common frequency not fetched")))
              (marker (wnn-fwrite--marker identity common row)))
         (wnn-fproto--common common state)
         (throw 'wnn-fclient--unchanged
                (list (cons "row" row) (cons "common" common)
                      (cons "needed" (if (wnn-fwrite--marked state marker) :false t)))))))))

(defun wnn-fwrite--ticket (state ticket)
  (wnn-fproto--object ticket '("row" "common" "needed"))
  (let* ((planned (wnn-fproto--get "row" ticket)) (word (wnn-fproto--get "word" planned))
         (row (wnn-sync-frequency-state--find state word))
         (common (wnn-fclient--common state word)))
    ;; Other words may complete after this batch ticket was read.  Compare the
    ;; complete row/common for this word, not an unrelated global revision.
    (unless (and (equal row planned) (equal common (wnn-fproto--get "common" ticket))
                 (memq (wnn-fproto--get "needed" ticket) '(t :false)))
      (signal 'wnn-sync-frequency-review-required '("Application ticket became stale")))
    (wnn-fproto--common common state)
    (list row common)))

(defun wnn-sync-frequency-write-arm (identity epoch lock item)
  "Persist PREPARED, block the shared gate, then persist WRITING before RPC.
ITEM has ticket/snapshot/transaction_id.  This function performs no RPC.
Return either kind=unchanged or a writing capability for this exact plan."
  (wnn-fclient--config identity)
  (wnn-fproto--object item '("ticket" "snapshot" "transaction_id"))
  (wnn-sync-frequency-state--uuid (wnn-fproto--get "transaction_id" item))
  (wnn-sync-frequency-apply--call
   identity epoch lock
   (lambda (file state raw guard)
     (wnn-sync-frequency-apply--gate-clear state guard)
     (unless (eql 4 (wnn-fproto--get "frequency_state_version" state)) (error "Original v4 state required"))
     (when (> (+ 4 (wnn-fproto--get "revision" state)) wnn-sync-frequency-state--max-integer)
       (error "Journal revision exhausted"))
     (let* ((pair (wnn-fwrite--ticket state (wnn-fproto--get "ticket" item)))
            (row (car pair)) (common (cadr pair))
            (snapshot (wnn-fproto--get "snapshot" item)))
       (wnn-sync-frequency-apply--snapshot
        identity row (wnn-sync-frequency-backend-create :read (lambda () snapshot)) guard)
       (let* ((growth (wnn-sync-frequency-apply--capture row snapshot))
              (goal (wnn-fclient--goal identity common row))
              (expected (wnn-sync-frequency-state--quantize goal))
              (before (wnn-fproto--get "frequency" snapshot))
              (marker (wnn-fwrite--marker identity common row)))
         (when (< expected before) (signal 'wnn-sync-frequency-review-required '("Frequency rollback refused")))
         (if (and (= 0 growth) (wnn-fwrite--marked state marker))
             (list (cons "kind" "unchanged") (cons "word" (wnn-fproto--get "word" row)))
           (let ((pending (list (cons "transaction_id" (wnn-fproto--get "transaction_id" item))
                                (cons "phase" "prepared") (cons "word" (wnn-fproto--get "word" row))
                                (cons "word_generation" (wnn-fproto--get "word_generation" row))
                                (cons "entry_id" (wnn-fproto--get "entry_id" row))
                                (cons "before_frequency" before) (cons "before_now" (wnn-fproto--get "now" snapshot))
                                (cons "contribution_total" (wnn-fproto--get "contribution_total" row))
                                (cons "target_frequency" goal) (cons "expected_frequency" expected)
                                (cons "readback_frequency" :null))))
             (setf (wnn-fproto--get "pending" state) pending)
             (wnn-fclient--commit file state raw identity epoch guard)
             (setq raw (wnn-sync-frequency-state--read-bytes file))
             (funcall guard 'begin (wnn-fproto--get "transaction_id" pending))
             (setf (wnn-fproto--get "phase" pending) "writing")
             (wnn-fclient--commit file state raw identity epoch guard)
             (wnn-sync-frequency-state--copy
              (list (cons "kind" "writing") (cons "pending" pending) (cons "common" common))))))))))

(defun wnn-fwrite--pending (state capability)
  (wnn-fproto--object capability '("kind" "pending" "common"))
  (let ((pending (wnn-fproto--get "pending" state)))
    (unless (and (equal "writing" (wnn-fproto--get "kind" capability))
                 (not (eq :null pending))
                 (equal pending (wnn-fproto--get "pending" capability))
                 (equal (wnn-fclient--common state (wnn-fproto--get "word" pending))
                        (wnn-fproto--get "common" capability)))
      (signal 'wnn-sync-frequency-review-required '("Pending application capability differs")))
    pending))

(defun wnn-sync-frequency-write-complete (identity epoch lock item)
  "Record confirmed SET/SAVE/readback, then clear the exact durable gate.
No success is inferred from a matching dictionary value after a restart.
ITEM has capability/snapshot, passed only after write-rpc returned saved."
  (wnn-fclient--config identity)
  (wnn-fproto--object item '("capability" "snapshot"))
  (wnn-sync-frequency-apply--call
   identity epoch lock
   (lambda (file state raw guard)
     (let* ((pending (wnn-fwrite--pending state (wnn-fproto--get "capability" item)))
            (token (wnn-fproto--get "transaction_id" pending))
            (row (wnn-sync-frequency-state--find state (wnn-fproto--get "word" pending)))
            (snapshot (wnn-fproto--get "snapshot" item))
            (readback (wnn-fproto--get "frequency" snapshot)))
       (unless (and (equal "writing" (wnn-fproto--get "phase" pending))
                    (equal token (funcall guard 'status)))
         (signal 'wnn-sync-frequency-review-required '("Writing gate is not owned by this plan")))
       (wnn-sync-frequency-apply--snapshot
        identity row (wnn-sync-frequency-backend-create :read (lambda () snapshot)) guard)
       (when (< readback (wnn-fproto--get "before_frequency" pending))
         (signal 'wnn-sync-frequency-review-required '("Saved frequency decreased")))
       ;; COMPLETE proves saved/readback plus reference/marker in one fsync.
       (setf (wnn-fproto--get "readback_frequency" pending) readback
             (wnn-fproto--get "reference_frequency" row) readback
             (wnn-fproto--get "phase" pending) "complete")
       (when (>= readback (wnn-fproto--get "expected_frequency" pending))
         (wnn-fwrite--mark state (wnn-fwrite--marker identity (wnn-fproto--get "common" (wnn-fproto--get "capability" item)) row)))
       (wnn-fclient--commit file state raw identity epoch guard)
       (setq raw (wnn-sync-frequency-state--read-bytes file))
       (funcall guard 'end token)
       (setf (wnn-fproto--get "pending" state) :null)
       (wnn-fclient--commit file state raw identity epoch guard)
       (list (cons "kind" "complete") (cons "word" (wnn-fproto--get "word" row)))))))

(defun wnn-sync-frequency-write-abort (identity epoch lock capability)
  "Clear only a live plan whose RPC adapter explicitly proved NOT_WRITTEN.
Never use after an attempted SET/SAVE, timeout, C-g in RPC, or lost result.
This is not general recovery of a WRITING record after a restart."
  (wnn-fclient--config identity)
  (wnn-sync-frequency-apply--call
   identity epoch lock
   (lambda (file state raw guard)
     (let* ((pending (wnn-fwrite--pending state capability))
            (token (wnn-fproto--get "transaction_id" pending)))
       (unless (and (equal "writing" (wnn-fproto--get "phase" pending))
                    (equal token (funcall guard 'status)))
         (signal 'wnn-sync-frequency-review-required '("Cannot abort a foreign or uncertain plan")))
       ;; If interrupted here, existing PREPARED recovery remains sufficient.
       (setf (wnn-fproto--get "phase" pending) "prepared")
       (wnn-fclient--commit file state raw identity epoch guard)
       (setq raw (wnn-sync-frequency-state--read-bytes file))
       (funcall guard 'end token)
       (setf (wnn-fproto--get "pending" state) :null)
       (wnn-fclient--commit file state raw identity epoch guard)
       (list (cons "kind" "not_written") (cons "word" (wnn-fproto--get "word" pending)))))))

(defun wnn-fwrite--validate-capability (identity capability)
  "Validate a child-issued writing packet before any dictionary mutation."
  (wnn-fproto--object capability '("kind" "pending" "common"))
  (let* ((pending (wnn-fproto--get "pending" capability))
         (common (wnn-fproto--get "common" capability))
         (row (list (cons "word" (wnn-fproto--get "word" pending))
                    (cons "word_generation" (wnn-fproto--get "word_generation" pending))
                    (cons "entry_id" (wnn-fproto--get "entry_id" pending))
                    (cons "initial_frequency" (wnn-fproto--get "initial_frequency" common))
                    (cons "reference_frequency" (wnn-fproto--get "before_frequency" pending))
                    (cons "contribution_total" (wnn-fproto--get "contribution_total" pending))))
         (view (list (cons "frequency_state_version" 4) (cons "identity" identity)
                     (cons "epoch_id" (wnn-fproto--get "epoch_id" common))
                     (cons "words" (vector row)) (cons "pending" pending))))
    (wnn-sync-frequency-state--word (wnn-fproto--get "word" row))
    (wnn-sync-frequency-state--uuid (wnn-fproto--get "word_generation" row))
    (wnn-fproto--integer (wnn-fproto--get "entry_id" row))
    (wnn-fproto--integer (wnn-fproto--get "contribution_total" row))
    (wnn-sync-frequency-state--pending view)
    (wnn-fproto--common common view)
    (unless (and (equal "writing" (wnn-fproto--get "kind" capability))
                 (equal "writing" (wnn-fproto--get "phase" pending))
                 (= (wnn-fclient--goal identity common row) (wnn-fproto--get "target_frequency" pending)))
      (error "Invalid writing capability"))))

(defun wnn-sync-frequency-write-rpc (identity lock capability backend)
  "Run one short read/SET/SAVE/readback stage, with no journal IO or HTTP.
The caller must be idle and exclude other local operations.  The existing
backend rechecks connection/entry/frequency/NOW before each RPC.  Normal
input cannot execute between these calls in this single event-loop stage.
NOT_WRITTEN proves that no SET or SAVE was attempted in this invocation;
any failure/quit after the first attempted mutation is an unknown result."
  (wnn-fclient--config identity)
  (wnn-sync-frequency-tamago--idle)
  (wnn-fwrite--validate-capability identity capability)
  (unless (and (equal "writing" (wnn-fproto--get "kind" capability))
               (wnn-sync-frequency-backend-p backend)
               (functionp (wnn-sync-frequency-backend-read backend))
               (functionp (wnn-sync-frequency-backend-set backend))
               (functionp (wnn-sync-frequency-backend-save backend)))
    (error "Explicit writing capability and backend required"))
  (let* ((pending (wnn-fproto--get "pending" capability))
         (token (wnn-fproto--get "transaction_id" pending))
         (word (wnn-fproto--get "word" pending))
         (row (list (cons "word" word)
                    (cons "word_generation" (wnn-fproto--get "word_generation" pending))
                    (cons "entry_id" (wnn-fproto--get "entry_id" pending))))
         (expected (wnn-fproto--get "expected_frequency" pending))
         (wnn-sync--local-operation t) (wnn-sync--rpc-busy t) attempted)
    (condition-case failure
        (wnn-sync-target-lock-call
         lock
         (lambda (guard)
           (unless (equal token (funcall guard 'status)) (error "Writing gate changed"))
           (let ((snapshot (wnn-sync-frequency-apply--snapshot identity row backend guard)))
             (unless (and (= (wnn-fproto--get "before_frequency" pending) (wnn-fproto--get "frequency" snapshot))
                          (= (wnn-fproto--get "before_now" pending) (wnn-fproto--get "now" snapshot)))
               (signal 'wnn-sync-frequency-review-required '("Input changed frequency or NOW before SET"))))
           (unless (= expected (wnn-fproto--get "before_frequency" pending))
             (setq attempted t)
             (unless (eq t (funcall (wnn-sync-frequency-backend-set backend) expected))
               (error "SET not acknowledged")))
           (funcall guard)
           (setq attempted t)
           (unless (eq t (funcall (wnn-sync-frequency-backend-save backend)))
             (error "SAVE not acknowledged"))
           (let ((snapshot (wnn-sync-frequency-apply--snapshot identity row backend guard)))
             (when (< (wnn-fproto--get "frequency" snapshot)
                      (wnn-fproto--get "before_frequency" pending))
               (signal 'wnn-sync-frequency-review-required '("Saved frequency decreased")))
             (list (cons "kind" "saved") (cons "snapshot" snapshot)))))
      ((error quit)
       (if attempted
           (signal 'wnn-sync-frequency-review-required '("SET/SAVE outcome unknown; retain writing journal and gate"))
         (list (cons "kind" "not_written") (cons "error" (symbol-name (car failure)))))))))
(provide 'wnn-sync-frequency-write)
;;; wnn-sync-frequency-write.el ends here
