;;; wnn-sync-frequency-sample.el --- Batched observation metadata -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Metadata only.  Caller reads Wnn in short idle stages without a journal
;; lock.  A stale plan is rejected atomically before recording any growth.
;; No RPC, HTTP, authentication or dictionary writes belong in this module.
;;; Code:
(require 'wnn-sync-frequency-client)

(defun wnn-fsample--words (words)
  (wnn-fclient--batch-size words)
  (let ((seen (make-hash-table :test #'equal)))
    (mapc (lambda (word)
            (let ((key (wnn-sync-frequency-state--word word)))
              (when (gethash key seen) (error "Duplicate observation word"))
              (puthash key t seen))) words)))

(defun wnn-sync-frequency-sample-plan (identity epoch lock words)
  "Read one revision-pinned ticket per WORD, with no state writes or RPC.
WORDS is a vector of at most 32 unique enrolled words.  Never initialize a
missing journal or silently refresh a ticket after a conflicting change."
  (wnn-fsample--words words)
  (if (= 0 (length words)) []
    (wnn-fclient--config identity)
    (wnn-fclient--edit-batch
     identity epoch lock words
     (lambda (state word)
       (let ((row (or (wnn-sync-frequency-state--find state word) (error "Word not enrolled"))))
         (throw 'wnn-fclient--unchanged
                (list (cons "revision" (wnn-fproto--get "revision" state))
                      (cons "row" row))))))))

(defun wnn-sync-frequency-sample-record (identity epoch lock observations)
  "Record OBSERVATIONS atomically without preparing HTTP requests."
  (wnn-fsample--record identity epoch lock observations nil))

(defun wnn-sync-frequency-sample-prepare (identity epoch lock observations)
  "Capture OBSERVATIONS and prepare requests in one locked transaction.
Return ordered observation/request envelopes.  All tickets and snapshots
must validate before the single commit.  Pending request IDs and bodies
are preserved even when additional growth is observed.  No RPC or HTTP."
  (wnn-fsample--record identity epoch lock observations t))

(defun wnn-fsample--record (identity epoch lock observations prepare)
  "Atomically capture normalized OBSERVATIONS, reading/saving state once.
Each envelope has exactly ticket/snapshot.  Tickets must come from the same
unchanged journal revision; its entire enrolled row must still match.  A
concurrent application, metadata change, bad later snapshot or decrease
rejects the entire batch.  Repeated successful observations require a new
plan, so a lost acknowledgement never counts the same growth twice."
  (wnn-fclient--batch-size observations)
  (let ((seen (make-hash-table :test #'equal)))
    (mapc (lambda (item)
            (wnn-fproto--object item '("ticket" "snapshot"))
            (let* ((ticket (wnn-fproto--get "ticket" item))
                   (_ (wnn-fproto--object ticket '("revision" "row")))
                   (key (wnn-sync-frequency-state--word
                         (wnn-fproto--get "word" (wnn-fproto--get "row" ticket)))))
              (wnn-fproto--integer (wnn-fproto--get "revision" ticket))
              (when (gethash key seen) (error "Duplicate observation ticket"))
              (puthash key t seen))) observations))
  (if (= 0 (length observations)) []
    (wnn-fclient--config identity)
    (wnn-fclient--edit-batch
     identity epoch lock observations
     (lambda (state item)
       (let* ((ticket (wnn-fproto--get "ticket" item))
              (planned (wnn-fproto--get "row" ticket))
              (word (wnn-fproto--get "word" planned))
              (row (wnn-sync-frequency-state--find state word))
              (snapshot (wnn-fproto--get "snapshot" item)))
         (unless (and (= (wnn-fproto--get "revision" ticket) (wnn-fproto--get "revision" state))
                      (equal row planned))
           (signal 'wnn-sync-frequency-review-required '("Observation ticket became stale; sample again")))
         ;; Reuse the existing strict snapshot validator.  The callback returns
         ;; supplied data only; the real OS/journal gate is held by edit-batch.
         (wnn-sync-frequency-apply--snapshot
          identity row (wnn-sync-frequency-backend-create :read (lambda () snapshot)) (lambda (&rest _) nil))
         (let* ((difference (wnn-sync-frequency-apply--capture row snapshot))
                (ack (list (cons "word" word)
                           (cons "reference_frequency" (wnn-fproto--get "reference_frequency" row))
                           (cons "contribution_total" (wnn-fproto--get "contribution_total" row))
                           (cons "changed" (if (> difference 0) t :false)))))
           (if (not prepare)
               (if (= 0 difference) (throw 'wnn-fclient--unchanged ack) ack)
             (let* ((created nil)
                    (request (catch 'wnn-fclient--unchanged
                               (prog1 (wnn-fclient--prepare state identity epoch word)
                                 (setq created t))))
                    (result (list (cons "observation" ack) (cons "request" request))))
               (if (or created (> difference 0)) result
                 (throw 'wnn-fclient--unchanged result))))))))))
(provide 'wnn-sync-frequency-sample)
;;; wnn-sync-frequency-sample.el ends here
