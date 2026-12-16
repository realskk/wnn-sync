;;; wnn-sync-frequency-tamago.el --- Explicit ud frequency adapter -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; No hooks, connection creation or automatic calls.  Internal-frequency ud only.
;; Public operations must pass through the durable journal and target gate.
;;; Code:
(require 'wnn-sync)
(require 'wnn-sync-frequency-apply)
(declare-function wnnrpc-hinshi-number "egg/wnnrpc" (process name))
(declare-function wnnrpc-set-frequency "egg/wnnrpc" (env dicno entry ima hindo))

(defun wnn-sync-frequency-tamago--idle ()
  (when (or wnn-sync--running wnn-sync--async-run wnn-sync--local-operation wnn-sync--rpc-busy)
    (user-error "登録・同期・Wnn通信中のため頻度操作を延期します")))

(defun wnn-sync-frequency-tamago--backend (identity word generation serial vocabulary-state)
  "Create callbacks, without RPCs.  VOCABULARY-STATE supplies a local proof.
The proof has exactly ready=t and word_generation=GENERATION; producing it
from the vocabulary ledger belongs to H-05d.  No supplied IDs are trusted as
server dictionary/file IDs, and no lookup automatically opens a connection."
  (wnn-sync-frequency-state--identity identity)
  (wnn-sync-frequency-state--word word)
  (wnn-sync-frequency-state--uuid generation)
  (wnn-sync-frequency-state--integer serial)
  (unless (functionp vocabulary-state) (error "Explicit vocabulary-state reader required"))
  (dolist (key '("reading" "surface" "part_of_speech"))
    (wnn-sync--tamago-check-text (wnn-sync-frequency-state--get key word) key))
  ;; Pin identity data against accidental caller mutation while waiting for RPCs.
  (setq identity (wnn-sync-frequency-state--copy identity)
        word (wnn-sync-frequency-state--copy word)
        generation (copy-sequence generation))
  (let (pinned anchor)
    (cl-labels
     ((inspect ()
        (unless (and wnn-sync--local-operation wnn-sync--rpc-busy)
          (error "Frequency callbacks require the foreground operation scope"))
        (let ((proof (funcall vocabulary-state)))
          (wnn-sync-frequency-state--object proof '("ready" "word_generation"))
          (unless (and (eq t (wnn-sync-frequency-state--get "ready" proof))
                       (equal generation (wnn-sync-frequency-state--get "word_generation" proof)))
            (signal 'wnn-sync-frequency-review-required '("Vocabulary generation is not ready"))))
        (let* ((context (wnn-sync--receive-context)) (env (car context)) (info (cadr context))
               (target (wnn-sync--tamago-target env))
               (copy (wnn-sync-frequency-state--copy identity)))
          (setf (alist-get "target" copy nil nil #'equal) target)
          (unless (equal (wnn-sync-frequency-state--identity copy)
                         (wnn-sync-frequency-state--identity identity))
            (signal 'wnn-sync-frequency-review-required '("Wnn connection target changed")))
          (unless (and (vectorp env) (> (length env) 1)
                       (integerp (aref env 1)) (>= (aref env 1) 0)
                       (vectorp info) (= (length info) 17)
                       (integerp (aref info 0)) (>= (aref info 0) 0)
                       (integerp (aref info 1)) (>= (aref info 1) 0)
                       (eql (aref info 2) -1) (eql (aref info 3) 0)
                       (eql (aref info 4) 0) (eql (aref info 5) 1) (eql (aref info 7) 0)
                       (equal (aref info 9) (wnn-sync-frequency-state--get "dictionary_path" target))
                       (memq (aref info 13) '(2 3)) (eql (aref info 15) 1))
            (signal 'wnn-sync-frequency-review-required '("Writable internal-frequency ud required")))
          (let* ((fingerprint (mapcar (lambda (i) (aref info i)) '(0 1 2 3 4 5 7 9 13 15)))
                 (pos (wnnrpc-hinshi-number (aref env 0)
                                            (wnn-sync-frequency-state--get "part_of_speech" word))))
            (unless (and (integerp pos) (>= pos 0)) (error "Part of speech lookup failed"))
            (if pinned
                (unless (and (eq env (nth 0 pinned)) (eq (aref env 0) (nth 1 pinned))
                             (eql (aref env 1) (nth 2 pinned))
                             (equal fingerprint (nth 3 pinned)) (= pos (nth 4 pinned)))
                  (signal 'wnn-sync-frequency-review-required '("Transient dictionary identity changed")))
              (setq pinned (list env (aref env 0) (aref env 1)
                                 (wnn-sync-frequency-state--copy fingerprint) pos)))
            (let* ((entries (wnn-sync--tamago-matches
                             env (aref info 0) (wnn-sync-frequency-state--get "reading" word)
                             (wnn-sync-frequency-state--get "surface" word) pos))
                   (entry (car entries)))
              (unless (and (= (length entries) 1) (vectorp entry) (= (length entry) 10)
                           (eql (aref entry 0) (aref info 0)) (eql (aref entry 1) serial)
                           (memq (aref entry 4) '(0 1)))
                (signal 'wnn-sync-frequency-review-required '("Unique local word number not confirmed")))
              (wnn-sync-frequency-state--frequency (aref entry 3))
              (list env info entry target)))))
      (require-value (current frequency now)
        (unless (and (eql frequency (aref (nth 2 current) 3))
                     (eql now (aref (nth 2 current) 4)))
          (signal 'wnn-sync-frequency-review-required '("Frequency or NOW changed between RPCs")))))
     (wnn-sync-frequency-backend-create
      :read (lambda ()
              (let* ((current (inspect)) (entry (nth 2 current)))
                (setq anchor (copy-sequence entry))
                `(("target" . ,(nth 3 current)) ("word" . ,word)
                  ("word_generation" . ,generation) ("entry_id" . ,serial)
                  ("frequency" . ,(aref entry 3)) ("now" . ,(aref entry 4))
                  ("match_count" . 1) ("vocabulary_ready" . t))))
      :set (lambda (value)
             (unless anchor (error "Read before setting frequency"))
             (wnn-sync-frequency-state--frequency value)
             (when (< value (aref anchor 3)) (error "Frequency rollback refused"))
             (let ((current (inspect)))
               (require-value current (aref anchor 3) (aref anchor 4))
               ;; WNN_HINDO_NOP=-2 keeps IMA unchanged; nonnegative VALUE is numerical.
               (unless (eql 0 (wnnrpc-set-frequency (car current) (aref (cadr current) 0)
                                                    serial -2 value))
                 (error "jserver did not acknowledge frequency setting"))
               t))
      :save (lambda ()
              (unless anchor (error "Read before saving frequency"))
              (let ((current (inspect)))
                ;; Other IMEs may learn after SET.  inspect still proves the
                ;; same connection, dictionary and entry; SAVE preserves their
                ;; current frequency/NOW and never repeats SET.
                (when (< (aref (nth 2 current) 3) (aref anchor 3))
                  (signal 'wnn-sync-frequency-review-required '("Frequency decreased before SAVE")))
                (wnn-sync--tamago-save (car current) (cadr current))
                t))))))

(defun wnn-sync-frequency-tamago-apply
    (identity epoch lock-file word generation serial planner vocabulary-state &optional checkpoint)
  "Explicitly apply through the journal.  Not yet enabled in daily use.
VOCABULARY-STATE must inspect the local vocabulary generation, without HTTP.
CHECKPOINT injects test failures; no network waiting belongs in it."
  (wnn-sync-frequency-tamago--idle)
  (let ((wnn-sync--local-operation t) (wnn-sync--rpc-busy t))
    (wnn-sync-frequency-apply-run
     identity epoch lock-file word generation serial planner
     (wnn-sync-frequency-tamago--backend identity word generation serial vocabulary-state)
     checkpoint)))

(defun wnn-sync-frequency-tamago-recover
    (identity epoch lock-file word generation serial vocabulary-state)
  "Recover a prepared/complete journal through the same explicit adapter."
  (wnn-sync-frequency-tamago--idle)
  (let ((wnn-sync--local-operation t) (wnn-sync--rpc-busy t))
    (wnn-sync-frequency-apply-recover
     identity epoch lock-file
     (wnn-sync-frequency-tamago--backend identity word generation serial vocabulary-state))))

(defun wnn-sync-frequency-tamago-sampler (identity vocabulary-state)
  "Return a read-only, one-word sampler for the deferred exchange.
VOCABULARY-STATE takes WORD and GENERATION and returns the existing exact
ready/word_generation proof.  Caller rechecks target context between stages.
The sampler requires the normal local-operation/RPC exclusion scope; it does
not open a connection, read a journal, set frequencies or save dictionaries."
  (wnn-sync-frequency-state--identity identity)
  (unless (functionp vocabulary-state) (error "Vocabulary proof callback required"))
  (setq identity (wnn-sync-frequency-state--copy identity))
  (lambda (ticket)
    (wnn-sync-frequency-state--object ticket '("revision" "row"))
    (let* ((row (wnn-sync-frequency-state--get "row" ticket))
           (word (wnn-sync-frequency-state--get "word" row))
           (generation (wnn-sync-frequency-state--get "word_generation" row))
           (serial (wnn-sync-frequency-state--get "entry_id" row))
           (backend (wnn-sync-frequency-tamago--backend
                     identity word generation serial
                     (lambda () (funcall vocabulary-state word generation)))))
      (funcall (wnn-sync-frequency-backend-read backend)))))

(provide 'wnn-sync-frequency-tamago)
;;; wnn-sync-frequency-tamago.el ends here
