;;; wnn-sync-frequency-join-install.el --- Recover local word enrollment -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit metadata coordinator.  Automatic modes must be stopped beforehand.
;; No HTTP or dictionary SET/SAVE.  READER supplies a checked read-only snapshot.
;; A private install intent precedes state expansion, observation and plan rename.
;;; Code:
(require 'wnn-sync-frequency-join)
(require 'wnn-sync-frequency-rollout)
(require 'wnn-sync-frequency-sample)

(defun wnn-fjinstall--read (file)
  (let ((wnn-sync-frequency-state--max-bytes (* 16 1024 1024)))
    (when-let* ((raw (wnn-sync-frequency-state--read-bytes file)))
      (with-temp-buffer
        (insert (decode-coding-string raw 'utf-8-unix)) (goto-char (point-min))
        (let ((object (wnn-sync-frequency-state--parse)))
          (skip-chars-forward " \t\r\n") (unless (eobp) (error "Trailing install JSON"))
          (cons object raw))))))

(defun wnn-fjinstall--publish (file value previous guard)
  (unless (equal previous (cdr (wnn-fjinstall--read file)))
    (error "Installation metadata changed"))
  (let ((temporary (make-temp-file (expand-file-name ".join-install-" (file-name-directory file))))
        (json-null :null) (json-false :false))
    (unwind-protect
        (progn
          (set-file-modes temporary #o600)
          (let ((coding-system-for-write 'utf-8-unix) (write-region-inhibit-fsync nil)
                (content (concat (json-encode value) "\n")))
            (when (> (string-bytes content) (* 16 1024 1024)) (error "Install data too large"))
            (write-region content nil temporary nil 'silent))
          (funcall guard)
          (unless (equal previous (cdr (wnn-fjinstall--read file)))
            (error "Installation metadata changed during preparation"))
          (rename-file temporary file (not (null previous))))
      (when (file-exists-p temporary) (delete-file temporary)))))

(defun wnn-fjinstall--mutex (file function)
  "Serialize installers before acquiring target/state locks, without prompts."
  (when (file-locked-p file) (error "Another word installation is in progress"))
  (let (acquired)
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'ask-user-about-lock)
                     (lambda (&rest _) (error "Word installation is busy"))))
            (lock-file file))
          (setq acquired (eq t (file-locked-p file)))
          (unless acquired (error "Installation lock not acquired"))
          (funcall function))
      (when acquired (unlock-file file)))))

(defun wnn-fjinstall--target (lock function)
  (wnn-sync-target-lock-call
   lock
   (lambda (guard)
     (let ((wnn-sync-vocabulary-lock-file lock)
           (wnn-sync-vocabulary-lock--held-file lock)
           (wnn-sync-vocabulary-lock--guard guard))
       (wnn-origin--guard)
       (funcall function guard)))))

(defun wnn-fjinstall--accepted (identity epoch operation)
  (let* ((origin (wnn-fjoin--origin identity operation))
         (loaded (wnn-fjoin--read (wnn-fjoin--file operation nil)
                                 identity epoch operation origin))
         (record (car loaded)))
    (unless (equal "accepted" (wnn-fjoin--get "phase" record))
      (error "A ready server join receipt is required"))
    loaded))

(defun wnn-fjinstall--seed (accepted)
  (let ((body (wnn-fjoin--get "body" accepted)))
    `(("word" . ,(wnn-fjoin--get "word" body))
      ("word_generation" . ,(wnn-fjoin--get "word_generation"
                                              (wnn-fjoin--get "receipt" accepted)))
      ("entry_id" . ,(wnn-fjoin--get "entry_id" (wnn-fjoin--get "origin" body)))
      ("initial_frequency" . 0) ("reference_frequency" . 0) ("contribution_total" . 0))))

(defun wnn-fjinstall--plan (plan identity epoch)
  (wnn-froll--validate plan)
  (unless (and (equal (wnn-sync-frequency-state--identity identity)
                      (wnn-sync-frequency-state--identity (wnn-froll--identity plan)))
               (equal epoch (wnn-fjoin--get "epoch_id" plan))
               (equal (expand-file-name wnn-sync-frequency-state-file)
                      (expand-file-name (wnn-fjoin--get "state_file" plan))))
    (error "Plan identity, epoch or continuation file changed"))
  plan)

(defun wnn-fjinstall--compatible (plan state &optional extra)
  "Permit only the intent's one extra state row during crash recovery."
  (let ((index (make-hash-table :test #'equal)) (count 0))
    (mapc (lambda (item)
            (puthash (wnn-sync-frequency-state--word (wnn-fjoin--get "word" item)) item index))
          (wnn-fjoin--get "words" plan))
    (mapc
     (lambda (row)
       (let* ((key (wnn-sync-frequency-state--word (wnn-fjoin--get "word" row)))
              (item (gethash key index)))
         (cond
          (item
           (dolist (pair '(("word_generation" . "word_generation")
                           ("entry_id" . "entry_id") ("initial_frequency" . "local_initial")))
             (unless (equal (wnn-fjoin--get (car pair) row) (wnn-fjoin--get (cdr pair) item))
               (error "State differs from the existing plan")))
           (cl-incf count))
          ((and extra (equal key (wnn-sync-frequency-state--word (wnn-fjoin--get "word" extra))))
           (dolist (key '("word_generation" "entry_id" "initial_frequency"))
             (unless (equal (wnn-fjoin--get key row) (wnn-fjoin--get key extra))
               (error "Incomplete installation row changed"))))
          (t (error "State contains an unrelated unplanned word")))))
     (wnn-fjoin--get "words" state))
    (unless (= count (hash-table-count index)) (error "Planned state row is missing"))))

(defun wnn-fjinstall--state (identity epoch lock)
  (let ((state (wnn-sync-frequency-state-read identity epoch)))
    (unless (and state (eql 4 (wnn-fjoin--get "frequency_state_version" state))
                 (equal lock (wnn-fjoin--get "target_lock" state))
                 (eq :null (wnn-fjoin--get "pending" state)))
      (error "Original stable v4 state and target lock required"))
    state))

(defun wnn-fjinstall--snapshot (identity row reader guard)
  (wnn-sync-frequency-apply--snapshot
   identity row (wnn-sync-frequency-backend-create :read (lambda () (funcall reader (wnn-sync-frequency-state--copy row)))) guard))

(defun wnn-fjinstall--job (job identity epoch operation accepted plan-file lock seed)
  (wnn-sync-frequency-state--object job
   '("install_version" "identity" "epoch_id" "operation_id" "join_sha256" "plan_file"
     "state_file" "target_lock" "before_plan_sha256" "after_plan" "seed" "phase"))
  (unless (and (eql 1 (wnn-fjoin--get "install_version" job))
               (equal (wnn-sync-frequency-state--identity identity)
                      (wnn-sync-frequency-state--identity (wnn-fjoin--get "identity" job)))
               (equal epoch (wnn-fjoin--get "epoch_id" job))
               (equal operation (wnn-fjoin--get "operation_id" job))
               (equal (secure-hash 'sha256 (cdr accepted)) (wnn-fjoin--get "join_sha256" job))
               (equal plan-file (wnn-fjoin--get "plan_file" job))
               (equal (expand-file-name wnn-sync-frequency-state-file)
                      (wnn-fjoin--get "state_file" job))
               (equal lock (wnn-fjoin--get "target_lock" job))
               (equal seed (wnn-fjoin--get "seed" job))
               (stringp (wnn-fjoin--get "before_plan_sha256" job))
               (string-match-p "\\`[0-9a-f]\\{64\\}\\'" (wnn-fjoin--get "before_plan_sha256" job))
               (member (wnn-fjoin--get "phase" job) '("prepared" "done")))
    (error "Installation intent changed"))
  (wnn-fjinstall--plan (wnn-fjoin--get "after_plan" job) identity epoch)
  job)

(defun wnn-fjinstall--archive (file directory)
  "Keep completed intents outside the small pending-installation directory."
  (unless (file-exists-p directory)
    (make-directory directory t) (set-file-modes directory #o700))
  (wnn-origin--private (directory-file-name directory) t)
  (rename-file file (expand-file-name (file-name-nondirectory file) directory) nil))

(defun wnn-sync-frequency-join-install
    (identity epoch lock operation plan-file reader &optional checkpoint)
  "Recover local state/plan addition for an accepted OPERATION join.
READER takes a row and returns a normalized read-only dictionary snapshot.
Stop both automatic modes first.  HTTP and dictionary writes are forbidden
in this coordinator.  CHECKPOINT is for interrupted-stage tests."
  (when (or (bound-and-true-p wnn-sync-auto-mode)
            (bound-and-true-p wnn-sync-frequency-auto-mode)
            (bound-and-true-p wnn-fexchange--active)
            wnn-sync--running wnn-sync--async-run wnn-sync--rpc-busy wnn-sync--local-operation)
    (error "Stop automatic modes and finish current operations before installation"))
  (unless (functionp reader) (error "Explicit dictionary reader required"))
  (wnn-sync-frequency-state--identity identity)
  (setq lock (wnn-sync-frequency-apply--lock-path lock)
        plan-file (expand-file-name plan-file))
  (let* ((wnn-sync--local-operation t)
         (directory (file-name-directory (wnn-fjoin--file operation t)))
         (job-file (expand-file-name (concat operation ".install.json") directory))
         (mutex (expand-file-name "install-serialization" directory))
         (archive (expand-file-name "completed/" directory)) job seed)
    (catch 'wnn-fjinstall-completed
      (wnn-fjinstall--mutex
     mutex
     (lambda ()
       ;; At most one unfinished installation may change this state/plan pair.
       (dolist (pending (directory-files directory t "\\.install\\.json\\'"))
         (unless (equal pending job-file)
           (error "Resume the previous unfinished word installation first")))
       (wnn-fjinstall--target
        lock
        (lambda (guard)
          (let* ((accepted (wnn-fjinstall--accepted identity epoch operation))
                 (current (or (wnn-fjinstall--read plan-file) (error "Existing plan required")))
                 (plan (wnn-fjinstall--plan (car current) identity epoch))
                 (archived-file (expand-file-name (file-name-nondirectory job-file) archive))
                 (old-job (or (wnn-fjinstall--read job-file)
                              (progn
                                (when (file-exists-p archive)
                                  (wnn-origin--private (directory-file-name archive) t))
                                (wnn-fjinstall--read archived-file))))
                 (state (wnn-fjinstall--state identity epoch lock)))
            (setq seed (wnn-fjinstall--seed (car accepted)))
            (if old-job
                (setq job (wnn-fjinstall--job (car old-job) identity epoch operation
                                             accepted plan-file lock seed))
              (wnn-fjinstall--compatible plan state)
              (when (wnn-sync-frequency-state--find state (wnn-fjoin--get "word" seed))
                (error "Word was installed without this intent; inspect instead of resetting"))
              (let* ((after (copy-tree plan))
                     (body (wnn-fjoin--get "body" (car accepted)))
                     (progress (wnn-sync--read-progress
                                (wnn-sync--progress-identity (wnn-fjoin--get "target" identity))))
                     (item `(("word" . ,(wnn-fjoin--get "word" seed))
                             ("word_generation" . ,(wnn-fjoin--get "word_generation" seed))
                             ("common_initial" . 0)
                             ("add_operation_id" . ,(wnn-fjoin--get "expected_add_operation_id" body))
                             ("local_initial" . 0) ("entry_id" . ,(wnn-fjoin--get "entry_id" seed))
                             ("preserve" . t))))
                (unless (and progress (eq :null (wnn-fjoin--get "pending" progress)))
                  (error "Vocabulary progress must be complete"))
                (setf (alist-get "words" after nil nil #'equal)
                      (vconcat (wnn-fjoin--get "words" plan) (vector item))
                      (alist-get "minimum_sequence" after nil nil #'equal)
                      (max (wnn-fjoin--get "minimum_sequence" plan)
                           (wnn-fjoin--get "applied_sequence" progress)))
                (wnn-fjinstall--plan after identity epoch)
                (setq job (wnn-sync-frequency-state--copy
                           `(("install_version" . 1) ("identity" . ,identity) ("epoch_id" . ,epoch)
                            ("operation_id" . ,operation)
                            ("join_sha256" . ,(secure-hash 'sha256 (cdr accepted)))
                            ("plan_file" . ,plan-file)
                            ("state_file" . ,(expand-file-name wnn-sync-frequency-state-file))
                            ("target_lock" . ,lock)
                            ("before_plan_sha256" . ,(secure-hash 'sha256 (cdr current)))
                            ("after_plan" . ,after) ("seed" . ,seed) ("phase" . "prepared"))))))
            (when (equal "done" (wnn-fjoin--get "phase" job))
              (wnn-fjinstall--compatible plan state)
              (let ((row (wnn-sync-frequency-state--find state (wnn-fjoin--get "word" seed))))
                (unless row (error "Completed installation row is missing"))
                (dolist (key '("word_generation" "entry_id" "initial_frequency"))
                  (unless (equal (wnn-fjoin--get key row) (wnn-fjoin--get key seed))
                    (error "Completed enrollment changed")))
                (wnn-fexisting--vocabulary plan (wnn-fjoin--get "target" identity) t)
                (let ((snapshot (wnn-fjinstall--snapshot identity row reader guard)))
                  (when (< (wnn-fjoin--get "frequency" snapshot)
                           (wnn-fjoin--get "reference_frequency" row))
                    (error "Frequency decreased since completed installation"))))
              (when (file-exists-p job-file) (wnn-fjinstall--archive job-file archive))
              (throw 'wnn-fjinstall-completed (copy-tree job)))
            (unless (or (equal (secure-hash 'sha256 (cdr current))
                               (wnn-fjoin--get "before_plan_sha256" job))
                        (equal plan (wnn-fjoin--get "after_plan" job)))
              (error "Plan changed outside this installation"))
            (wnn-fjinstall--compatible plan state seed)
            (wnn-fexisting--vocabulary (wnn-fjoin--get "after_plan" job)
                                      (wnn-fjoin--get "target" identity) t)
            (wnn-fjinstall--snapshot identity seed reader guard)
            (unless old-job (wnn-fjinstall--publish job-file job nil guard)))))
       (when checkpoint (funcall checkpoint 'after-intent))
       (unless (equal "done" (wnn-fjoin--get "phase" job))
         (wnn-sync-frequency-expand identity epoch lock (vector seed))
         (when checkpoint (funcall checkpoint 'after-expand))
         (let* ((ticket (aref (wnn-sync-frequency-sample-plan
                              identity epoch lock (vector (wnn-fjoin--get "word" seed))) 0))
                (snapshot (funcall reader (wnn-sync-frequency-state--copy
                                           (wnn-fjoin--get "row" ticket)))))
           (wnn-sync-frequency-sample-prepare
            identity epoch lock (vector `(("ticket" . ,ticket) ("snapshot" . ,snapshot)))))
         (when checkpoint (funcall checkpoint 'after-sample)))
       (wnn-fjinstall--target
        lock
        (lambda (guard)
          (let* ((accepted (wnn-fjinstall--accepted identity epoch operation))
                 (loaded (wnn-fjinstall--read job-file))
                 (current (or (wnn-fjinstall--read plan-file) (error "Plan disappeared")))
                 (state (wnn-fjinstall--state identity epoch lock))
                 (after (wnn-fjoin--get "after_plan" job))
                 (row (wnn-sync-frequency-state--find state (wnn-fjoin--get "word" seed))))
            (wnn-fjinstall--job (car loaded) identity epoch operation accepted plan-file lock seed)
            (unless (equal job (car loaded)) (error "Installation intent changed during execution"))
            (wnn-fjinstall--compatible after state)
            (wnn-fexisting--vocabulary after (wnn-fjoin--get "target" identity) t)
            (let ((snapshot (wnn-fjinstall--snapshot identity row reader guard)))
              (when (< (wnn-fjoin--get "frequency" snapshot) (wnn-fjoin--get "reference_frequency" row))
                (error "Frequency decreased before plan publication")))
            (if (equal (car current) after) nil
              (unless (equal (secure-hash 'sha256 (cdr current))
                             (wnn-fjoin--get "before_plan_sha256" job))
                (error "Plan changed before publication"))
              (wnn-fjinstall--publish plan-file after (cdr current) guard))
            (when checkpoint (funcall checkpoint 'after-plan))
            (unless (equal "done" (wnn-fjoin--get "phase" job))
              (setf (alist-get "phase" job nil nil #'equal) "done")
              (wnn-fjinstall--publish job-file job (cdr loaded) guard)))))
       (when checkpoint (funcall checkpoint 'after-done-save))
       (wnn-fjinstall--archive job-file archive)
       (when checkpoint (funcall checkpoint 'after-done))
       (copy-tree job))))))

(provide 'wnn-sync-frequency-join-install)
;;; wnn-sync-frequency-join-install.el ends here
