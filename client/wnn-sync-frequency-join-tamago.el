;;; wnn-sync-frequency-join-tamago.el --- One-word trial RPC adapters -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Loading is inert.  The explicit factory returns :read and :cleanup callbacks.
;; Call only under the shared target lock.  No HTTP, frequency SET or progress
;; writes.  Cleanup persists intent before deleting the provenance-pinned entry.
;;; Code:
(require 'wnn-sync-frequency-join-install)
(require 'wnn-sync-frequency-tamago)
(declare-function wnnrpc-delete-word "egg/wnnrpc" (env dic entry))
(declare-function wnnrpc-hinshi-number "egg/wnnrpc" (process name))

(defun wnn-sync-frequency-join-tamago-adapter (identity word operation expected lock)
  "Build read/cleanup callbacks for one locally created trial WORD.
OPERATION is its confirmed zero-creation ID; EXPECTED is its current add ID.
No RPC occurs in this factory.  A read acquires LOCK when not already held;
cleanup requires the caller to hold it.  Cleanup records intent and absence
and explicit saving; failed/unknown replies must be retried explicitly.
The returned closures are opaque and must not be printed."
  (wnn-fclient--config identity)
  (wnn-sync-frequency-state--word word)
  (wnn-sync-frequency-state--uuid expected)
  (setq lock (wnn-sync-frequency-apply--lock-path lock)
        identity (wnn-sync-frequency-state--copy identity)
        word (wnn-sync-frequency-state--copy word))
  (let* ((origin (wnn-fjoin--origin identity operation))
         (hash (secure-hash 'sha256 (cdr origin)))
         (serial (wnn-fjoin--get "entry_id" (car origin)))
         (target (wnn-fjoin--get "target" identity))
         pinned)
    (unless (equal (wnn-sync-frequency-state--word word)
                   (wnn-sync-frequency-state--word
                    (wnn-fjoin--get "word" (wnn-fjoin--get "change" (car origin)))))
      (error "Trial word differs from creation record"))
    (cl-labels
        ((proof ()
           (wnn-origin--guard)
           (wnn-fclient--config identity)
           (unless (equal hash (secure-hash 'sha256 (cdr (wnn-fjoin--origin identity operation))))
             (error "Trial creation record changed"))
           (wnn-fexisting--vocabulary
            `(("minimum_sequence" . 0)
              ("words" . [(("word" . ,word) ("add_operation_id" . ,expected))])) target))
         (inspect ()
           (proof)
           (let* ((context (wnn-sync--receive-context)) (env (car context)) (info (cadr context))
                  (copy (wnn-sync-frequency-state--copy identity)))
             (setf (alist-get "target" copy nil nil #'equal) (wnn-sync--tamago-target env))
             (unless (and (equal (wnn-sync-frequency-state--identity identity)
                                 (wnn-sync-frequency-state--identity copy))
                          (vectorp env) (> (length env) 1)
                          (integerp (aref env 1)) (>= (aref env 1) 0)
                          (vectorp info) (= 17 (length info))
                          (integerp (aref info 0)) (>= (aref info 0) 0)
                          (integerp (aref info 1)) (>= (aref info 1) 0)
                          (eql -1 (aref info 2)) (eql 0 (aref info 3))
                          (eql 0 (aref info 4)) (eql 1 (aref info 5))
                          (eql 0 (aref info 7)) (memq (aref info 13) '(2 3))
                          (eql 1 (aref info 15))
                          (equal (aref info 9) (wnn-fjoin--get "dictionary_path" target)))
               (error "Writable internal-frequency trial ud required"))
             (let* ((pos (wnnrpc-hinshi-number (aref env 0)
                                             (wnn-fjoin--get "part_of_speech" word)))
                    (fingerprint (list env (aref env 0) (aref env 1)
                                       (mapcar (lambda (i) (aref info i)) '(0 1 2 3 4 5 7 9 13 15)) pos)))
               (unless (and (integerp pos) (>= pos 0)) (error "Trial POS lookup failed"))
               (if pinned
                   (unless (and (eq (car pinned) env) (eq (cadr pinned) (aref env 0))
                                (equal (cddr pinned) (cddr fingerprint)))
                     (error "Trial connection or dictionary identity changed"))
                 (setq pinned (wnn-sync-frequency-state--copy fingerprint))
                 ;; Preserve transient object identity instead of copying ENV.
                 (setcar pinned env) (setcar (cdr pinned) (aref env 0)))
               (let ((entries (wnn-sync--tamago-matches
                               env (aref info 0) (wnn-fjoin--get "reading" word)
                               (wnn-fjoin--get "surface" word) pos)))
                 (when entries
                   (unless (and (= 1 (length entries)) (eql serial (aref (car entries) 1))
                                (memq (aref (car entries) 4) '(0 1)))
                     (error "Trial entry is duplicated or its number changed"))
                   (wnn-sync-frequency-state--frequency (aref (car entries) 3)))
                 (list env info entries)))))
         (read-call (function)
           (if (and (functionp wnn-sync-vocabulary-lock--guard)
                    (equal lock wnn-sync-vocabulary-lock--held-file))
               (scope function)
             (when wnn-sync-vocabulary-lock--held-file
               (error "A different target lock is already held"))
             (wnn-fjinstall--target lock (lambda (_guard) (scope function)))))
         (scope (function)
           (when (or wnn-sync--running wnn-sync--async-run wnn-sync--rpc-busy)
             (error "Other Wnn work is in progress"))
           (let ((wnn-sync--local-operation t) (wnn-sync--rpc-busy t))
             (funcall function))))
      (list
       :read
       (lambda (row)
         (read-call
          (lambda ()
            (unless (and (equal (wnn-sync-frequency-state--word word)
                                (wnn-sync-frequency-state--word (wnn-fjoin--get "word" row)))
                         (eql serial (wnn-fjoin--get "entry_id" row)))
              (error "Trial read requested a different entry"))
            (let* ((generation (wnn-fjoin--get "word_generation" row))
                   (_ (wnn-sync-frequency-state--uuid generation))
                   (current (inspect)) (entry (car (nth 2 current))))
              (unless entry (error "Trial word is absent"))
              `(("target" . ,target) ("word" . ,word) ("word_generation" . ,generation)
                ("entry_id" . ,serial) ("frequency" . ,(aref entry 3))
                ("now" . ,(aref entry 4)) ("match_count" . 1) ("vocabulary_ready" . t))))))
       :cleanup
       (lambda (requested guard)
         (scope
          (lambda ()
            (unless (and (functionp guard)
                         (equal (wnn-sync-frequency-state--word requested)
                                (wnn-sync-frequency-state--word word)))
              (error "Cleanup requested a different word"))
            (funcall guard)
            (let* ((current (inspect))
                   (file (concat (file-name-sans-extension (wnn-fjoin--file operation t))
                                 ".cleanup.json"))
                   (old (wnn-fjinstall--read file))
                   (base `(("cleanup_version" . 1) ("identity" . ,identity) ("word" . ,word)
                           ("operation_id" . ,operation) ("expected_add_operation_id" . ,expected)
                           ("entry_id" . ,serial) ("origin_sha256" . ,hash)))
                   (record (append base (list (cons "phase" "prepared")))))
              (when old
                (wnn-sync-frequency-state--object (car old)
                 '("cleanup_version" "identity" "word" "operation_id"
                   "expected_add_operation_id" "entry_id" "origin_sha256" "phase"))
                (unless (and (cl-every (lambda (pair)
                                        (equal (cdr pair) (wnn-fjoin--get (car pair) (car old)))) base)
                             (member (wnn-fjoin--get "phase" (car old)) '("prepared" "done")))
                  (error "Trial cleanup intent changed"))
                (when (and (equal "done" (wnn-fjoin--get "phase" (car old))) (nth 2 current))
                  (error "A word appeared after confirmed cleanup")))
              (unless old
                (wnn-fjinstall--publish file record nil guard)
                (setq old (wnn-fjinstall--read file)))
              (when (nth 2 current)
                (funcall guard)
                (setq current (inspect))
                (when (nth 2 current)
                  (unless (eql 0 (wnnrpc-delete-word (car current) (aref (cadr current) 0) serial))
                    (error "Trial deletion result is unconfirmed"))))
              (setq current (inspect))
              (when (nth 2 current) (error "Trial word still present after deletion"))
              (funcall guard)
              (wnn-sync--tamago-save (car current) (cadr current))
              (setq current (inspect))
              (when (nth 2 current) (error "Trial word reappeared during saving"))
              (funcall guard)
              (setf (alist-get "phase" record nil nil #'equal) "done")
              (unless (equal "done" (wnn-fjoin--get "phase" (car old)))
                (wnn-fjinstall--publish file record (cdr old) guard))
              (list :word word :target target :match-count 0 :saved t)))))))))

(defun wnn-sync-frequency-join-tamago-reader-factory (identity epoch lock)
  "Return a read-only reader factory for explicit managed enrollment.
The returned function accepts a complete selection, validates its origin and
saved request when present, then returns only the adapter's :read callback.
Factory construction/selection performs metadata reads, never RPC, HTTP,
dictionary changes or cleanup.  The existing adapter guards each later read."
  (wnn-fclient--config identity)
  (wnn-sync-frequency-state--uuid epoch)
  (setq identity (wnn-sync-frequency-state--copy identity)
        epoch (copy-sequence epoch) lock (wnn-sync-frequency-apply--lock-path lock))
  (lambda (selected)
    (let* ((kind (plist-get selected :kind))
           (operation (plist-get selected :operation-id))
           (origin (wnn-fjoin--origin identity operation))
           (word (wnn-fjoin--get "word" (wnn-fjoin--get "change" (car origin))))
           (loaded (wnn-fjoin--read (wnn-fjoin--file operation nil) identity epoch operation origin))
           (body (wnn-fjoin--get "body" (car loaded)))
           (expected (if loaded (wnn-fjoin--get "expected_add_operation_id" body) operation)))
      (unless (memq kind '(new-word pending-install pending-join))
        (error "Unknown managed join selection kind"))
      (if (eq kind 'new-word)
          (unless (and (equal operation (plist-get selected :expected-add-operation-id))
                       (eql (wnn-fjoin--get "entry_id" (car origin)) (plist-get selected :entry-id))
                       (equal (wnn-sync-frequency-state--word word)
                              (wnn-sync-frequency-state--word (plist-get selected :word))))
            (error "New-word selection differs from creation record"))
        (unless (and loaded (equal (plist-get selected :request-id)
                                   (wnn-fjoin--get "request_id" body)))
          (error "Pending selection request changed")))
      (plist-get (wnn-sync-frequency-join-tamago-adapter
                  identity word operation expected lock) :read))))

(provide 'wnn-sync-frequency-join-tamago)
;;; wnn-sync-frequency-join-tamago.el ends here
