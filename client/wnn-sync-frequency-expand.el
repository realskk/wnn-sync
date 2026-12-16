;;; wnn-sync-frequency-expand.el --- Extend enrolled frequency state -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit local enrollment only.  The caller must verify vocabulary history,
;; server generations and local dictionary entries before supplying seed rows.
;; Never initialize a second journal for words already tracked by this file.
;; No dictionary access, HTTP, participant creation or automatic sync here.
;;; Code:
(require 'wnn-sync-frequency-apply)
(require 'wnn-sync-frequency-protocol)

(defun wnn-sync-frequency-expand (identity epoch lock-file rows)
  "Add explicitly enrolled seed ROWS to an existing v4 journal atomically.
ROWS is a vector in the observation initialization format: initial=reference,
contribution=0.  Its initial values are the original local observations, not
imported common values.  Existing words must match generation, entry ID and
initial value; preserve their current references, totals and entire exchange.
Replaying the same enrollment is a byte-for-byte no-op.  Reject conflicting
or duplicate rows as a whole.  Require the bound target lock and clear local
and shared application gates.  Unconfirmed HTTP requests remain untouched.
This does not validate current dictionary contents or enroll server words."
  ;; Copy before waiting for the lock: caller-owned objects cannot become
  ;; part of the persistent state by reference or change during helper I/O.
  (setq rows (wnn-sync-frequency-state--copy rows))
  (wnn-sync-frequency-state--validate
   `(("frequency_state_version" . 1) ("identity" . ,identity)
     ("epoch_id" . ,epoch) ("revision" . 0) ("words" . ,rows)) identity epoch)
  (mapc (lambda (row)
          (unless (and (zerop (wnn-sync-frequency-state--get "contribution_total" row))
                       (= (wnn-sync-frequency-state--get "initial_frequency" row)
                          (wnn-sync-frequency-state--get "reference_frequency" row)))
            (error "Expansion requires zero contribution and original initial reference"))) rows)
  (wnn-sync-frequency-apply--call
   identity epoch lock-file
   (lambda (file state raw guard)
     (unless (= 4 (wnn-sync-frequency-state--get "frequency_state_version" state))
       (error "Explicit exchange upgrade required before expansion"))
     (wnn-sync-frequency-apply--gate-clear state guard)
     (let ((keys (make-hash-table :test #'equal))
           (entries (make-hash-table :test #'eql)) additions)
       (mapc (lambda (row)
               (let ((key (wnn-sync-frequency-state--word
                           (wnn-sync-frequency-state--get "word" row)))
                     (entry (wnn-sync-frequency-state--get "entry_id" row)))
                 (when (gethash entry entries) (error "Duplicate local entry ID"))
                 (puthash entry key entries)
                 (puthash key row keys)))
             (wnn-sync-frequency-state--get "words" state))
       (mapc
        (lambda (row)
          (let* ((key (wnn-sync-frequency-state--word
                       (wnn-sync-frequency-state--get "word" row)))
                 (old (gethash key keys))
                 (entry (wnn-sync-frequency-state--get "entry_id" row)))
            (if old
                (dolist (field '("word_generation" "entry_id" "initial_frequency"))
                  (unless (equal (wnn-sync-frequency-state--get field old)
                                 (wnn-sync-frequency-state--get field row))
                    (error "Existing enrollment changed; do not reset")))
              (when (gethash entry entries) (error "Local entry ID belongs to another word"))
              (puthash entry key entries)
              (push row additions)))) rows)
       (when additions
         (setf (alist-get "words" state nil nil #'equal)
               (vconcat (wnn-sync-frequency-state--get "words" state) (nreverse additions))
               (alist-get "revision" state nil nil #'equal)
               (1+ (wnn-sync-frequency-state--get "revision" state)))
         (funcall guard)
         (wnn-sync-frequency-state--write file state raw identity epoch))
       state))))

(provide 'wnn-sync-frequency-expand)
;;; wnn-sync-frequency-expand.el ends here
