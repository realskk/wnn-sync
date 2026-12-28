;;; wnn-sync-frequency-resume.el --- Watched explicit rollout continuation -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Development-only launch/report commands.  PREPARE reads and validates only;
;; START is the separate user-visible boundary for backups and real writes.
;; Loading never starts a timer, HTTP, dictionary operation or initialization.
;;; Code:
(require 'wnn-sync-frequency-exchange)
(require 'wnn-sync-frequency-rollout)
(declare-function wnn-search-environment "egg/wnn" (backend))
(defvar wnn-fresume--job nil)
(defcustom wnn-sync-frequency-resume-timeout 900
  "Overall seconds allowed for an explicit watched rollout, not daily sync."
  :type 'number :group 'wnn-sync-frequency-exchange)

(defun wnn-fresume--stamp (file)
  "Pin atomic vocabulary/outbox publications and permissions without JSON IO.
Ignore ctime-only changes such as chmod to the existing permissions."
  (let ((a (file-attributes file 'integer)))
    (unless a (error "Continuation input disappeared"))
    (list (file-truename file) (file-attribute-inode-number a)
          (file-attribute-size a) (file-attribute-modification-time a)
          (file-modes file) (file-attribute-user-id a)
          (file-attribute-link-number a))))

(defun wnn-fresume--context (job)
  "Check the pinned connection and vocabulary inputs, without RPC or JSON."
  (condition-case nil
      (let ((env (plist-get job :env)))
        (and (equal wnn-sync-source (plist-get job :source))
             (equal (system-name) (plist-get job :source))
             (eq wnn-sync-receive-backend (plist-get job :backend))
             (eq env (wnn-search-environment wnn-sync-receive-backend))
             (eq (aref env 0) (plist-get job :process))
             (process-live-p (aref env 0))
             (eql (aref env 1) (plist-get job :environment-id))
             (equal (wnn-sync--tamago-target env) (plist-get job :target))
             (equal wnn-sync-progress-file (plist-get job :progress))
             (equal wnn-sync-outbox-directory (plist-get job :outbox))
             (equal (wnn-fresume--stamp (plist-get job :progress)) (plist-get job :progress-stamp))
             (equal (wnn-fresume--stamp (plist-get job :outbox)) (plist-get job :outbox-stamp))
             (or (not (plist-get job :context-guard))
                 (funcall (plist-get job :context-guard)))))
    (error nil)))

(defun wnn-fresume--proof (job word generation &optional common before-arm)
  "Use one strictly validated vocabulary snapshot while its files are unchanged."
  (let ((item (gethash (wnn-sync-frequency-state--word word) (plist-get job :index))))
    (unless (and item (wnn-fresume--context job)
                 (equal generation (wnn-fproto--get "word_generation" item))
                 (or (null common)
                     (and (equal (plist-get job :epoch) (wnn-fproto--get "epoch_id" common))
                          (= (wnn-fproto--get "common_initial" item) (wnn-fproto--get "initial_frequency" common)))))
      (signal 'wnn-sync-frequency-review-required '("Pinned vocabulary proof changed")))
    ;; Never relax the equality check. Only the background writer factory
    ;; may yield to vocabulary sync, before a backend or write exists.
    (when common
      (let ((local (plist-get job :position))
            (remote (wnn-fproto--get "vocabulary_sequence" common)))
        (unless (equal local remote)
          (if (and before-arm (integerp local) (integerp remote) (< local remote))
              (signal 'wnn-sync-frequency-vocabulary-ahead nil)
            (signal 'wnn-sync-frequency-review-required '("Pinned vocabulary proof changed"))))))
    (list (cons "ready" t) (cons "word_generation" generation))))

(defun wnn-fresume--cursor-key (job)
  "Bind traversal progress to the exact plan and active word/generation order."
  (or (plist-get job :cursor-key)
      (let ((key (list (cons "cursor_version" 1) (cons "plan_hash" (plist-get job :plan-hash))
                       (cons "words_hash" (secure-hash 'sha256
                                                      (wnn-sync-frequency-state--encode (vconcat (plist-get job :active-items))))))))
        (setf (plist-get job :cursor-key) key)
        key)))

(defun wnn-fresume--cursor-read (job)
  "Read a separate traversal hint. A changed plan starts a new traversal.
Invalid or foreign progress never changes enrollment, contributions or IDs."
  (let* ((path (concat (plist-get job :file) ".cursor.json"))
         (raw (wnn-sync-frequency-state--read-bytes path)))
    (if (not raw) 0
      (let ((cursor (wnn-fworker--decode (decode-coding-string raw 'utf-8-unix)))
            (key (wnn-fresume--cursor-key job)))
        (wnn-fproto--object cursor '("cursor_version" "plan_hash" "words_hash" "next_index"))
        (unless (and (eql 1 (wnn-fproto--get "cursor_version" cursor))
                     (integerp (wnn-fproto--get "next_index" cursor))
                     (>= (wnn-fproto--get "next_index" cursor) 0))
          (error "Invalid frequency traversal cursor"))
        (if (not (cl-every (lambda (pair) (equal (cdr pair) (wnn-fproto--get (car pair) cursor))) key)) 0
          (unless (< (wnn-fproto--get "next_index" cursor) (max 1 (plist-get job :total)))
            (error "Frequency traversal cursor is out of range"))
          (wnn-fproto--get "next_index" cursor))))))

(defun wnn-fresume--cursor-save (job completed)
  "Persist only a confirmed word boundary, never an in-flight application.
A lost cursor update merely repeats already-idempotent work after restart."
  (let* ((path (concat (plist-get job :file) ".cursor.json"))
         (total (plist-get job :total))
         (next (if (= total 0) 0 (mod (+ (plist-get job :cursor-start) completed) total)))
         (cursor (append (wnn-fresume--cursor-key job) (list (cons "next_index" next))))
         temporary)
    (when (or (file-symlink-p path)
              (not (equal (plist-get job :plan-hash) (wnn-sync-snapshot--hash (plist-get job :plan-file)))))
      (error "Frequency cursor plan or path changed"))
    (unwind-protect
        (progn
          (setq temporary (make-temp-file (concat path ".tmp-")))
          (set-file-modes temporary #o600)
          (let ((coding-system-for-write 'utf-8-unix) (write-region-inhibit-fsync nil))
            (write-region (wnn-fworker--encode cursor) nil temporary nil 'silent))
          (rename-file temporary path t)
          (setq temporary nil))
      (when (and temporary (file-exists-p temporary)) (delete-file temporary)))))

(defun wnn-sync-frequency-resume-prepare (plan-file &optional quiet)
  "Validate an existing full-word PLAN-FILE for later watched execution.
Read only: never save dictionaries, send HTTP, create state, or start timers.
QUIET suppresses the development progress display."
  (interactive "f既存のホスト別頻度計画: ")
  (when wnn-fexchange--active (user-error "頻度交換の実行中です"))
  (wnn-sync-frequency-tamago--idle)
  (setq wnn-fresume--job nil)
  (let* ((raw (or (wnn-sync-frequency-state--read-bytes plan-file) (error "Plan file missing")))
         (plan (with-temp-buffer
                 (insert (decode-coding-string raw 'utf-8-unix))
                 (goto-char (point-min))
                 (prog1 (wnn-froll--validate (wnn-sync-frequency-state--parse))
                   (skip-chars-forward " \t\r\n") (unless (eobp) (error "Trailing plan JSON")))))
         (identity (wnn-froll--identity plan)) (epoch (wnn-fproto--get "epoch_id" plan))
         (target (wnn-fexisting--target plan))
         (wnn-sync-frequency-state-file (wnn-fproto--get "state_file" plan))
         (state (wnn-sync-frequency-state-read identity epoch))
         (progress (wnn-sync--read-progress (wnn-sync--progress-identity target)))
         (entries (make-hash-table :test #'equal)) (index (make-hash-table :test #'equal))
         (rows (make-hash-table :test #'equal)) active-items
         (items (wnn-fproto--get "words" plan))
         (context (let ((wnn-sync--local-operation t) (wnn-sync--rpc-busy t))
                    (wnn-sync--receive-context)))
         (env (car context)) (lock (wnn-fproto--get "target_lock" state)))
    (wnn-fclient--config identity)
    (unless (and state (eql 4 (wnn-fproto--get "frequency_state_version" state))
                 (eq :null (wnn-fproto--get "pending" state))
                 progress (eq :null (wnn-fproto--get "pending" progress))
                 (>= (wnn-fproto--get "applied_sequence" progress) (wnn-fproto--get "minimum_sequence" plan))
                 (= (length items) (length (wnn-fproto--get "words" state)))
                 (stringp wnn-sync-target-lock-program))
      (user-error "元の状態・語彙同期・接続・補助コマンドを確認してください"))
    (mapc (lambda (change) (puthash (wnn-sync-frequency-state--word (wnn-fproto--get "word" change)) change entries))
          (wnn-fproto--get "words" progress))
    (mapc (lambda (row) (puthash (wnn-sync-frequency-state--word (wnn-fproto--get "word" row)) row rows))
          (wnn-fproto--get "words" state))
    (mapc (lambda (item)
            (let* ((key (wnn-sync-frequency-state--word (wnn-fproto--get "word" item)))
                   (change (gethash key entries)) (row (gethash key rows)))
              (unless (and row change (not (gethash key index))
                           (equal (wnn-fproto--get "word_generation" item) (wnn-fproto--get "word_generation" row))
                           (= (wnn-fproto--get "entry_id" item) (wnn-fproto--get "entry_id" row))
                           (= (wnn-fproto--get "local_initial" item) (wnn-fproto--get "initial_frequency" row)))
                (user-error "計画と継続状態・語彙世代が異なります。初期化せず停止しました"))
              (when (wnn-fexisting--current-item-p item change t)
                (push item active-items)
                (puthash key item index)))) items)
    (setq active-items (nreverse active-items))
    (dolist (record (wnn-sync-outbox-records))
      (unless (and (equal "saved" (wnn-fproto--get "local_state" record))
                   (member (wnn-fproto--get "delivery_state" record) '("applied" "superseded")))
        (user-error "先に通常の語彙同期を完了してください")))
    (wnn-sync-target-lock-call lock (lambda (guard)
                                      (when (funcall guard 'status) (user-error "共有停止印があります。回復を先に確認してください"))))
    (setq wnn-fresume--job
          (list :status 'prepared :quiet quiet :finished-function nil :context-guard nil :plan-file (expand-file-name plan-file)
                :plan-hash (secure-hash 'sha256 raw) :plan plan :identity identity :epoch epoch
                :source (wnn-fproto--get "source" plan) :target target :index index
                :file wnn-sync-frequency-state-file :state-hash (wnn-sync-snapshot--hash wnn-sync-frequency-state-file)
                :lock lock :helper wnn-sync-target-lock-program :backend wnn-sync-receive-backend
                :env env :process (aref env 0) :environment-id (aref env 1)
                :progress wnn-sync-progress-file :progress-stamp (wnn-fresume--stamp wnn-sync-progress-file)
                :outbox wnn-sync-outbox-directory :outbox-stamp (wnn-fresume--stamp wnn-sync-outbox-directory)
                :position (wnn-fproto--get "applied_sequence" progress)
                :total (length active-items) :active-items active-items :skipped-deleted (- (length items) (length active-items)) :initial-markers (length (wnn-fclient--list state "applied"))
                :cursor-key nil :backup nil :timer nil :heartbeat nil :last-tick nil :max-gap 0.0 :result nil))
    (setf (plist-get wnn-fresume--job :cursor-start) (wnn-fresume--cursor-read wnn-fresume--job))
    (unless (wnn-fresume--context wnn-fresume--job) (setq wnn-fresume--job nil) (error "準備中に対象が変わりました"))
    (unless quiet (wnn-sync-frequency-resume-report))
    (list :status 'prepared :words (length active-items) :skipped-deleted (- (length items) (length active-items)) :applied-markers (length (wnn-fclient--list state "applied"))
          :dictionary-writes 0 :http-requests 0)))

(defun wnn-sync-frequency-resume-report ()
  "Show the explicit watched rollout, without touching Wnn or state files."
  (interactive)
  (unless wnn-fresume--job (user-error "全語適用の準備がまだありません"))
  (let* ((job wnn-fresume--job) (run wnn-fexchange--active) (result (plist-get job :result)))
    (with-current-buffer (get-buffer-create "*Wnn frequency resume*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "ud頻度・全語適用: %s\n日時: %s\n接続先: %s\n計画: %s語 / 準備時の適用済み印: %s語\n語彙位置: %s\n\n"
                        (plist-get job :status) (format-time-string "%Y-%m-%d %H:%M:%S %Z")
                        (wnn-fproto--get "server_url" (plist-get job :identity))
                        (plist-get job :total) (plist-get job :initial-markers) (plist-get job :position)))
        (insert (format "今回の照合完了: %s語\n今回の辞書保存: %s語\n段階: %s\nローカル処理の最大: %.3f秒\nイベント間隔の最大: %.3f秒\n"
                        (or (plist-get run :offset) (plist-get result :completed) 0)
                        (or (plist-get run :writes) (plist-get result :dictionary-writes) 0)
                        (or (plist-get run :phase) (plist-get result :phase) 'ready)
                        (or (plist-get run :max-local) (plist-get result :max-local-seconds) 0.0)
                        (plist-get job :max-gap)))
        (insert (format "退避先: %s\n継続状態: %s\n\n" (or (plist-get job :backup) "開始時に保存・退避") (plist-get job :file)))
        (if (eq 'prepared (plist-get job :status))
            (insert "準備のみ。全語適用は未開始です。開始: M-x wnn-sync-frequency-resume-start\n")
          (insert "停止: M-x wnn-sync-frequency-exchange-cancel。途中確認: M-x wnn-sync-frequency-resume-report\n"))
        (insert "入力中は次の処理を延期します。結果不明の書込は記録を保持して停止します。\n頻度の自動同期・起動設定は変更しません。\n")
        (when result (insert (format "\n最終結果: %S\n" result)))
        (goto-char (point-min)) (special-mode))
      (unless noninteractive (display-buffer (current-buffer))))))

(defun wnn-fresume--heartbeat (job)
  (when (and (eq job wnn-fresume--job) (eq 'running (plist-get job :status)))
    (let ((now (float-time)))
      (setf (plist-get job :max-gap) (max (plist-get job :max-gap) (- now (plist-get job :last-tick)))
            (plist-get job :last-tick) now))))
(defun wnn-fresume--refresh (job)
  (when (and (eq job wnn-fresume--job) (eq 'running (plist-get job :status)))
    (wnn-sync-frequency-resume-report)))
(defun wnn-fresume--finished (job result)
  (when (eq job wnn-fresume--job)
    (dolist (key '(:timer :heartbeat))
      (when (timerp (plist-get job key)) (cancel-timer (plist-get job key))))
    (when (> (or (plist-get job :skipped-deleted) 0) 0)
      (setq result (append (copy-tree result) (list :skipped-deleted (plist-get job :skipped-deleted)))))
    (setf (plist-get job :status) (plist-get result :status) (plist-get job :result) result)
    (unless (plist-get job :quiet)
      (wnn-sync-frequency-resume-report)
      (message "ud頻度の全語適用: %s（照合%s語・保存%s語）"
               (plist-get result :status) (plist-get result :completed) (plist-get result :dictionary-writes)))
    (when (plist-get job :finished-function)
      (funcall (plist-get job :finished-function) job result))))

(defun wnn-sync-frequency-resume-start ()
  "Save/backup and start the separately prepared watched rollout."
  (interactive)
  (wnn-fresume--start nil nil))

(defun wnn-fresume--start (background finished-function)
  "Start the pinned job, preserving journal/IDs and all durable write checks.
BACKGROUND uses no progress UI, diagnostic timers or per-cycle binary backup.
The daily installer must save/backup before enabling background work.
FINISHED-FUNCTION receives the job and redacted result at completion."
  (unless (and wnn-fresume--job (eq 'prepared (plist-get wnn-fresume--job :status)))
    (user-error "先に既存計画の読み取り専用準備を行ってください"))
  (when wnn-fexchange--active (user-error "頻度交換の実行中です"))
  (let* ((job wnn-fresume--job) (identity (plist-get job :identity))
         (wnn-sync-frequency-state-file (plist-get job :file))
         (wnn-sync-frequency-exchange-timeout wnn-sync-frequency-resume-timeout))
    (unless (and (numberp wnn-sync-frequency-resume-timeout) (> wnn-sync-frequency-resume-timeout 0)
                 (wnn-fresume--context job)
                 (equal (plist-get job :plan-hash) (wnn-sync-snapshot--hash (plist-get job :plan-file)))
                 (equal (plist-get job :state-hash) (wnn-sync-snapshot--hash (plist-get job :file)))
                 (equal wnn-sync-target-lock-program (plist-get job :helper)))
      (user-error "準備後に状態が変わりました。準備からやり直してください"))
    (unless (wnn-sync--auto-auth-ready-p) (user-error "先にM-x wnn-sync-nowで認証してください"))
    (wnn-sync-frequency-tamago--idle)
    (unless background
      (setf (plist-get job :backup) (wnn-fexisting--snapshot (plist-get job :target))))
    (setf (plist-get job :quiet) background
          (plist-get job :finished-function) finished-function)
    (unless (wnn-fresume--context job) (error "退避中に対象が変わりました"))
    (condition-case failure
        (progn
          (setf (plist-get job :status) 'running (plist-get job :last-tick) (float-time))
          (wnn-sync-frequency-exchange-start
           identity (plist-get job :epoch) (plist-get job :file) (plist-get job :lock) (plist-get job :helper)
           (let* ((items (vconcat (plist-get job :active-items)))
                  (start (plist-get job :cursor-start)))
             (vconcat (mapcar (lambda (item) (wnn-fproto--get "word" item))
                             (vconcat (cl-subseq items start) (cl-subseq items 0 start)))))
           (lambda () (wnn-fresume--context job))
           (lambda (result) (wnn-fresume--finished job result))
           (wnn-sync-frequency-tamago-sampler identity (lambda (word generation) (wnn-fresume--proof job word generation)))
           (lambda (ticket)
             (let* ((row (wnn-fproto--get "row" ticket)) (word (wnn-fproto--get "word" row))
                    (generation (wnn-fproto--get "word_generation" row)) (common (wnn-fproto--get "common" ticket)))
               (wnn-fresume--proof job word generation common background)
               (wnn-sync-frequency-tamago--backend identity word generation (wnn-fproto--get "entry_id" row)
                                                   (lambda () (wnn-fresume--proof job word generation common)))))
           (lambda (completed) (wnn-fresume--cursor-save job completed)))
          (unless background
            (setf (plist-get job :heartbeat) (run-at-time 0.05 0.05 #'wnn-fresume--heartbeat job)
                  (plist-get job :timer) (run-at-time 1 1 #'wnn-fresume--refresh job))
            (wnn-sync-frequency-resume-report)))
      ((error quit)
       (when wnn-fexchange--active (wnn-sync-frequency-exchange-cancel))
       (unless wnn-fexchange--active (setf (plist-get job :status) 'failed))
       (signal (car failure) (cdr failure))))))
(provide 'wnn-sync-frequency-resume)
;;; wnn-sync-frequency-resume.el ends here
