;;; wnn-sync-frequency-join-candidates.el --- Bounded candidate classification -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Pure in-memory classification.  Build snapshot indexes once, feed batches of
;; at most 32 records, then finish only after the caller has supplied the whole
;; record set.  No files, RPC, HTTP, timers or journals are touched.  Results are
;; advisory: enrollment must revalidate persisted provenance under target lock.
;;; Code:
(require 'wnn-sync-frequency-join)

(cl-defstruct (wnn-fjc--scan (:constructor wnn-fjc--create))
  identity vocabulary enrolled counts ids pins rows (total 0) (phase 'collecting))

(defun wnn-sync-frequency-join-candidates-begin (identity progress state)
  "Index a stable IDENTITY, PROGRESS and STATE snapshot once.
The returned opaque scan accepts bounded batches with
`wnn-sync-frequency-join-candidates-add'.  Do not act on partial batches.
The caller must supply the entire record set before finishing.  This function
cannot establish directory completeness or detect concurrent disk changes."
  (wnn-sync-frequency-state--identity identity)
  (wnn-sync-frequency-state--validate state identity (wnn-fjoin--get "epoch_id" state))
  (wnn-sync--validate-progress progress (wnn-fjoin--get "identity" progress))
  (let* ((pidentity (wnn-fjoin--get "identity" progress))
         (origin-identity (wnn-fjoin--origin-identity identity))
         (converted `(("source" . ,(wnn-fjoin--get "source" pidentity))
                      ("server_url" . ,(wnn-fjoin--get "server_url" pidentity))
                      ("auth_user" . ,(wnn-fjoin--get "auth_user" pidentity))
                      ("target" . ,(wnn-fjoin--get "local_target" pidentity))))
         (vocabulary (make-hash-table :test #'equal))
         (enrolled (make-hash-table :test #'equal)))
    (unless (and (wnn-origin--same-identity origin-identity converted)
                 (eql 4 (wnn-fjoin--get "frequency_state_version" state))
                 (eq :null (wnn-fjoin--get "pending" state))
                 (eq :null (wnn-fjoin--get "pending" progress)))
      (error "Stable matching vocabulary and frequency snapshots required"))
    ;; Retain independent values: caller mutation must not alter this snapshot.
    (mapc (lambda (change)
            (puthash (wnn-sync-frequency-state--copy
                      (wnn-sync-frequency-state--word (wnn-fjoin--get "word" change)))
                     (wnn-sync-frequency-state--copy change) vocabulary))
          (wnn-fjoin--get "words" progress))
    (mapc (lambda (row)
            (puthash (wnn-sync-frequency-state--copy
                      (wnn-sync-frequency-state--word (wnn-fjoin--get "word" row)))
                     t enrolled)) (wnn-fjoin--get "words" state))
    (wnn-fjc--create
     :identity (wnn-sync-frequency-state--copy origin-identity)
     :vocabulary vocabulary :enrolled enrolled
     :counts (make-hash-table :test #'equal) :ids (make-hash-table :test #'equal)
     :pins (wnn-sync-frequency-state--copy
            (list :identity identity :epoch-id (wnn-fjoin--get "epoch_id" state)
                  :state-revision (wnn-fjoin--get "revision" state)
                  :applied-sequence (wnn-fjoin--get "applied_sequence" progress))))))

(defun wnn-sync-frequency-join-candidates-add (scan origins)
  "Feed ORIGINS, a vector of at most 32 records, into opaque SCAN.
Return only the cumulative count, never actionable candidates.  One scan is
limited to 1024 records.  Duplicate operation IDs, invalid input or a quit
invalidate the scan; start a fresh scan rather than omit the failed batch."
  (unless (and (wnn-fjc--scan-p scan) (eq 'collecting (wnn-fjc--scan-phase scan)))
    (error "Candidate scan is not collecting"))
  ;; Fail closed even if validation or a later in-memory update is interrupted.
  (setf (wnn-fjc--scan-phase scan) 'failed)
  (unless (and (vectorp origins) (<= (length origins) 32)
               (<= (+ (wnn-fjc--scan-total scan) (length origins)) 1024))
    (error "Candidate batch or scan exceeds its bound"))
  (mapc
   (lambda (origin)
     (let* ((change (wnn-fjoin--get "change" origin))
            (id (wnn-fjoin--get "operation_id" change))
            (word (wnn-fjoin--get "word" change))
            (key (wnn-sync-frequency-state--copy (wnn-sync-frequency-state--word word)))
            (latest (gethash key (wnn-fjc--scan-vocabulary scan)))
            (zero (equal "created_zero" (wnn-fjoin--get "state" origin))))
       (wnn-sync-frequency-state--uuid id)
       (wnn-origin--validate origin (wnn-fjc--scan-identity scan) (concat id ".json"))
       (when (gethash id (wnn-fjc--scan-ids scan))
         (error "Duplicate creation record across candidate batches"))
       (puthash (copy-sequence id) t (wnn-fjc--scan-ids scan))
       (when zero
         (puthash key (1+ (gethash key (wnn-fjc--scan-counts scan) 0))
                  (wnn-fjc--scan-counts scan)))
       (let ((reason (cond
                      ((gethash key (wnn-fjc--scan-enrolled scan)) 'already-enrolled)
                      ((not zero) 'unconfirmed-zero-origin)
                      ((null latest) 'vocabulary-not-confirmed)
                      ((not (equal "add" (wnn-fjoin--get "operation" latest))) 'deleted)
                      ((not (equal id (wnn-fjoin--get "operation_id" latest)))
                       'different-add-requires-review))))
         (push (list :key key :zero zero :reason reason
                     :candidate (wnn-sync-frequency-state--copy
                                 (list :origin-operation-id id :expected-add-operation-id id
                                       :word word :entry-id (wnn-fjoin--get "entry_id" origin))))
               (wnn-fjc--scan-rows scan))))) origins)
  (cl-incf (wnn-fjc--scan-total scan) (length origins))
  (setf (wnn-fjc--scan-phase scan) 'collecting)
  (wnn-fjc--scan-total scan))

(defun wnn-sync-frequency-join-candidates-finish (scan)
  "Finish SCAN after all record batches were supplied.
Hold every confirmed-zero record for any word with multiple such origins,
including duplicates discovered in later batches.  Return candidates, holds
and snapshot pins; these are not permission to join.  A scan is single-use."
  (unless (and (wnn-fjc--scan-p scan) (eq 'collecting (wnn-fjc--scan-phase scan)))
    (error "Candidate scan cannot be finished"))
  (setf (wnn-fjc--scan-phase scan) 'failed)
  (let (candidates held)
    (dolist (row (reverse (wnn-fjc--scan-rows scan)))
      (let* ((candidate (plist-get row :candidate))
             (original (plist-get row :reason))
             (reason (if (and (not (eq original 'already-enrolled))
                              (plist-get row :zero)
                              (> (gethash (plist-get row :key) (wnn-fjc--scan-counts scan) 0) 1))
                         'ambiguous-zero-origin original)))
        (if reason
            (push (list :operation-id (plist-get candidate :origin-operation-id)
                        :reason reason) held)
          (push candidate candidates))))
    (setf (wnn-fjc--scan-phase scan) 'done)
    (append (list :candidates (vconcat (nreverse candidates))
                  :held (vconcat (nreverse held)))
            (wnn-sync-frequency-state--copy (wnn-fjc--scan-pins scan)))))

(defun wnn-sync-frequency-join-candidates (identity origins progress state)
  "Classify a single ORIGINS vector of at most 32 records without IO.
For a larger complete input set, use begin/add/finish instead.  Revalidate
snapshot pins and persisted records before any later action."
  (let ((scan (wnn-sync-frequency-join-candidates-begin identity progress state)))
    (wnn-sync-frequency-join-candidates-add scan origins)
    (wnn-sync-frequency-join-candidates-finish scan)))

(provide 'wnn-sync-frequency-join-candidates)
;;; wnn-sync-frequency-join-candidates.el ends here
