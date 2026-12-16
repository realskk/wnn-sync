;;; wnn-sync-frequency-join-select.el --- Recovery-first one-word selection -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit steps only.  Pending joins are considered before complete origin
;; discovery.  No timers or automatic-mode changes.  Discovery is read-only;
;; explicitly starting the selected runner permits its normal durable writes.
;;; Code:
(require 'wnn-sync-frequency-join-pending)

(cl-defstruct (wnn-fjsel--selection (:constructor wnn-fjsel--create))
  pending reader snapshots result (phase 'pending))

(defun wnn-fjsel--snapshots (pending)
  "Read compatible state, plan and vocabulary while caller holds target lock."
  (wnn-origin--guard)
  (let* ((identity (wnn-fjp--scan-identity pending))
         (epoch (wnn-fjp--scan-epoch pending)) (lock (wnn-fjp--scan-lock pending))
         (state (wnn-fjinstall--state identity epoch lock))
         (loaded (or (wnn-fjinstall--read (wnn-fjp--scan-plan pending)) (error "Plan missing")))
         (plan (wnn-fjinstall--plan (car loaded) identity epoch))
         (progress (wnn-sync--read-progress
                    (wnn-sync--progress-identity (wnn-fjoin--get "target" identity)))))
    (unless (and progress (eq :null (wnn-fjoin--get "pending" progress)))
      (error "Stable vocabulary required before selecting new words"))
    (wnn-fjinstall--compatible plan state)
    ;; Reuse the progress just read and index it once.  Do not perform a full
    ;; vocabulary search separately for every existing plan word.
    (unless (>= (wnn-fjoin--get "applied_sequence" progress)
                (wnn-fjoin--get "minimum_sequence" plan))
      (error "Vocabulary is behind the current frequency plan"))
    (let ((index (make-hash-table :test #'equal)))
      (mapc (lambda (change)
              (puthash (wnn-sync-frequency-state--word (wnn-fjoin--get "word" change)) change index))
            (wnn-fjoin--get "words" progress))
      (mapc (lambda (item)
              (let ((latest (gethash (wnn-sync-frequency-state--word (wnn-fjoin--get "word" item)) index)))
                (wnn-fexisting--current-item-p item latest t)))
            (wnn-fjoin--get "words" plan)))
    (list state progress (secure-hash 'sha256 (cdr loaded)))))

(defun wnn-sync-frequency-join-select-begin (identity epoch lock plan-file)
  "Begin explicit recovery-first selection with automatic modes already paused.
Call step until done, inspect result, then explicitly start one selected word.
No HTTP, RPC, metadata writes or startup integration during selection."
  (wnn-fjsel--create :pending
                    (wnn-sync-frequency-join-pending-begin identity epoch lock plan-file)))

(defun wnn-sync-frequency-join-select-step (selection)
  "Advance one bounded phase of SELECTION; incomplete results stay private.
Pending scanning reads one operation; origin scanning reads/verifies at most
8 files.  Snapshot preparation is one compatible state/plan/vocabulary read."
  (unless (and (wnn-fjsel--selection-p selection)
               (memq (wnn-fjsel--selection-phase selection) '(pending prepare-new origins)))
    (error "Join selection is not active"))
  (let ((phase (wnn-fjsel--selection-phase selection))
        (pending (wnn-fjsel--selection-pending selection)))
    (setf (wnn-fjsel--selection-phase selection) 'failed)
    (wnn-fjoin-client--idle)
    (wnn-fjp--check pending)
    (pcase phase
      ('pending
       (let ((status (wnn-sync-frequency-join-pending-step pending)))
         (if (not (eq 'done (plist-get status :phase)))
             (setf (wnn-fjsel--selection-phase selection) 'pending)
           (let* ((result (wnn-sync-frequency-join-pending-result pending))
                  (selected (plist-get result :selected)))
             (if selected
                 (setf (wnn-fjsel--selection-result selection)
                       (list :selected selected :pending-held (length (plist-get result :held)) :origin-held 0)
                       (wnn-fjsel--selection-phase selection) 'done)
               (setf (wnn-fjsel--selection-phase selection) 'prepare-new))))))
      ('prepare-new
       (let ((snapshot (wnn-fjinstall--target
                        (wnn-fjp--scan-lock pending)
                        (lambda (_guard)
                          (wnn-fjp--check pending)
                          (wnn-fjsel--snapshots pending)))))
         (setf (wnn-fjsel--selection-snapshots selection) snapshot)
         (if (not (file-exists-p wnn-sync-word-origin-directory))
             (setf (wnn-fjsel--selection-result selection)
                   (list :selected nil :pending-held 0 :origin-held 0)
                   (wnn-fjsel--selection-phase selection) 'done)
           (setf (wnn-fjsel--selection-reader selection)
                 (wnn-sync-frequency-join-reader-begin
                  (wnn-fjp--scan-identity pending) (nth 1 snapshot) (nth 0 snapshot))
                 (wnn-fjsel--selection-phase selection) 'origins))))
      ('origins
       (let* ((reader (wnn-fjsel--selection-reader selection))
              (status (wnn-sync-frequency-join-reader-step reader)))
         (if (not (eq 'done (plist-get status :phase)))
             (setf (wnn-fjsel--selection-phase selection) 'origins)
           (let* ((origins (wnn-sync-frequency-join-reader-result reader))
                  (previous (wnn-sync-frequency-join-pending-result pending))
                  (held (make-hash-table :test #'equal)) selected)
             (mapc (lambda (item) (puthash (plist-get item :operation-id) t held))
                   (plist-get previous :held))
             (mapc (lambda (candidate)
                     (unless (or selected (gethash (plist-get candidate :origin-operation-id) held))
                       (setq selected (append (list :kind 'new-word
                                                   :operation-id (plist-get candidate :origin-operation-id))
                                              candidate))))
                   (plist-get origins :candidates))
             (setf (wnn-fjsel--selection-result selection)
                   (list :selected selected :pending-held (hash-table-count held)
                         :origin-held (length (plist-get origins :held)))
                   (wnn-fjsel--selection-phase selection) 'done))))))
    (wnn-fjp--check pending))
  (wnn-sync-frequency-join-select-status selection))

(defun wnn-sync-frequency-join-select-result (selection)
  "Return a complete independent advisory choice, without live-state queries."
  (unless (and (wnn-fjsel--selection-p selection) (eq 'done (wnn-fjsel--selection-phase selection)))
    (error "No complete join selection"))
  (wnn-sync-frequency-join-pending-result (wnn-fjsel--selection-pending selection))
  (when (wnn-fjsel--selection-reader selection)
    (wnn-sync-frequency-join-reader-result (wnn-fjsel--selection-reader selection)))
  (wnn-sync-frequency-state--copy (wnn-fjsel--selection-result selection)))

(defun wnn-fjsel--check-new (selection)
  "Check a fresh selection again under the existing target lock."
  (wnn-origin--guard)
  (let* ((result (wnn-sync-frequency-join-select-result selection))
         (selected (plist-get result :selected)))
    (unless (and selected (eq 'new-word (plist-get selected :kind))
                 (equal (wnn-fjsel--selection-snapshots selection)
                        (wnn-fjsel--snapshots (wnn-fjsel--selection-pending selection))))
      (error "New-word snapshot changed; rediscover before preparing a request"))))

(defun wnn-sync-frequency-join-select-start (selection reader ready-p)
  "Explicitly prepare a runner for SELECTION; continue starts actual work.
New-word snapshot and directory pins are checked now and again under the
intent-writing target lock.  Held requests cannot become fresh candidates."
  (let* ((result (wnn-sync-frequency-join-select-result selection))
         (selected (plist-get result :selected))
         (pending (wnn-fjsel--selection-pending selection)))
    (unless selected (error "No eligible join operation selected"))
    (if (not (eq 'new-word (plist-get selected :kind)))
        (wnn-sync-frequency-join-pending-start pending reader ready-p)
      (wnn-fjinstall--target (wnn-fjp--scan-lock pending)
                            (lambda (_guard) (wnn-fjsel--check-new selection)))
      (wnn-sync-frequency-join-runner-start
       (wnn-fjp--scan-identity pending) (wnn-fjp--scan-epoch pending) (wnn-fjp--scan-lock pending)
       (plist-get selected :operation-id) (wnn-fjp--scan-plan pending) reader ready-p nil
       (lambda () (wnn-fjsel--check-new selection))))))

(defun wnn-sync-frequency-join-select-cancel (selection)
  "Discard selection handles without changing any persistent record."
  (when (wnn-fjsel--selection-reader selection)
    (wnn-sync-frequency-join-reader-cancel (wnn-fjsel--selection-reader selection)))
  (wnn-sync-frequency-join-pending-cancel (wnn-fjsel--selection-pending selection))
  (setf (wnn-fjsel--selection-phase selection) 'cancelled
        (wnn-fjsel--selection-result selection) nil)
  t)

(defun wnn-sync-frequency-join-select-status (selection)
  "Return bounded progress with no IO or internal handle exposure."
  (list :phase (wnn-fjsel--selection-phase selection)
        :selected (and (plist-get (wnn-fjsel--selection-result selection) :selected) t)))

(provide 'wnn-sync-frequency-join-select)
;;; wnn-sync-frequency-join-select.el ends here
