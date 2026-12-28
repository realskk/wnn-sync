;;; fixed-frequency-auto-trial.el --- Existing-timer fixed frequency trial -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
(require 'fixed-frequency-special-pilot)
(require 'wnn-sync-frequency-auto)
(require 'wnn-sync-frequency-recovery)
(defgroup wnn-sync-fixed-frequency nil "Fixed dictionary frequency sharing." :group 'wnn-sync)
(defcustom wnn-sync-fixed-frequency-interval 900
  "Minimum seconds after completion before another fixed-frequency cycle."
  :type 'number :group 'wnn-sync-fixed-frequency)
(defcustom wnn-sync-fixed-frequency-idle-delay 30
  "Idle seconds before fixed-frequency work and after input returns."
  :type 'number :group 'wnn-sync-fixed-frequency)
(defcustom wnn-sync-fixed-frequency-timeout 900
  "Maximum wall seconds for one fixed-frequency trial, including idle waits."
  :type 'number :group 'wnn-sync-fixed-frequency)
(defcustom wnn-sync-fixed-frequency-trial-cycles 2
  "Successful cycles before this temporary scheduling trial stops."
  :type 'integer :group 'wnn-sync-fixed-frequency)
(defvar wnn-fixed-auto--enabled nil)
(defvar wnn-fixed-auto--token nil)
(defvar wnn-fixed-auto--continuous nil)
(defvar wnn-sync-fixed-frequency-auto-mode nil)
(defvar wnn-fixed-auto--job nil)
(defvar wnn-fixed-auto--next-at 0)
(defvar wnn-fixed-auto--reason 'disabled)
(defvar wnn-fixed-auto--completed 0)
(defvar wnn-fixed-auto--report nil)
(defvar wnn-fixed-auto--collected nil)

(defun wnn-fixed-auto--options ()
  (and (numberp wnn-sync-fixed-frequency-interval) (>= wnn-sync-fixed-frequency-interval 1)
       (numberp wnn-sync-fixed-frequency-idle-delay) (>= wnn-sync-fixed-frequency-idle-delay 0)
       (numberp wnn-sync-fixed-frequency-timeout) (> wnn-sync-fixed-frequency-timeout 0)
       (integerp wnn-sync-fixed-frequency-trial-cycles) (> wnn-sync-fixed-frequency-trial-cycles 0)))

(defun wnn-fixed-auto--remove (&optional keep-completion)
  (setq wnn-fixed-auto--enabled nil wnn-sync-fixed-frequency-auto-mode nil
        wnn-fixed-auto--token nil)
  (wnn-sync-scheduler-unregister 'fixed)
  (unless keep-completion
    (advice-remove 'wnn-fixed-special-pilot--sentinel #'wnn-fixed-auto--finished))
  (advice-remove 'wnn-fixed-special-pilot--launch #'wnn-fixed-auto--launch-finished))

(defun wnn-fixed-auto--recoverable-p (job)
  "Recognize a retained write/transient failure, never configuration errors."
  (let* ((file (plist-get job :report))
         (json-object-type 'alist)
         (result (and file (file-readable-p file)
                      (<= (file-attribute-size (file-attributes file)) 2097152)
                      (condition-case nil (json-read-file file) (error nil)))))
    (and (plist-get job :paused)
         (or (equal (alist-get 'error result) "Pending application retained")
             (member (alist-get 'error_type result)
                     '("TimeoutError" "OSError" "ConnectionError" "InterruptedError" "TimeoutExpired"
                       "PendingControlApplication"))
             (and (equal (alist-get 'error_type result) "TransportError")
                  (let ((http (alist-get 'http_failure result)))
                    (or (and (equal (alist-get 'code http) "http_status")
                             (member (alist-get 'http_status http) '(408 429 502 503 504)))
                        (and (equal (alist-get 'code http) "transport_error")
                             (not (equal (alist-get 'cause http) "SSLCertVerificationError"))))))))))

(defun wnn-fixed-auto--launch-wait-p (job)
  "Recognize exhausted contention only before any worker or mode change."
  (and (equal (plist-get job :status) "failed")
       (equal (plist-get job :phase) "waiting-existing-sync")
       (>= (or (plist-get job :retries) 0) 30)
       (zerop (or (plist-get job :completed) 0))
       (not (cl-some (lambda (key) (plist-get job key))
                     '(:process :paused :report :folder :wanted :schedule :deadline :round)))))

(defun wnn-fixed-auto--auth-wait-p (job)
  "Authentication lost before any mode change is a deferred launch."
  (and (equal (plist-get job :status) "waiting-auth")
       (equal (plist-get job :phase) "waiting-auth")
       (zerop (or (plist-get job :completed) 0))
       (not (cl-some (lambda (key) (plist-get job key))
                     '(:process :paused :report :folder :wanted :schedule :deadline :round)))))

(defun wnn-fixed-auto--collect-stop ()
  "Release a manually stopped owner after exit, without scheduling a new cycle."
  (let ((job wnn-fixed-auto--job))
    (when (and job (eq job wnn-fixed-special-pilot--job)
               (plist-get job :stop-requested)
               (member (plist-get job :status) '("done" "failed" "cancelled")))
      (setq wnn-fixed-auto--report (or (plist-get job :report) wnn-fixed-auto--report)
            wnn-fixed-auto--collected job
            wnn-fixed-auto--job nil
            wnn-fixed-auto--reason (if (plist-get job :paused) 'review-required 'stopped))
      (wnn-fixed-auto--remove))))

(defun wnn-fixed-auto--collect ()
  "Accept only the owned job; stale and manual callbacks cannot finish this trial."
  (wnn-fixed-auto--collect-stop)
  (when (and wnn-fixed-auto--job (not (eq wnn-fixed-auto--job wnn-fixed-auto--collected))
             (eq wnn-fixed-auto--job wnn-fixed-special-pilot--job)
             (member (plist-get wnn-fixed-auto--job :status) '("done" "failed" "waiting-auth")))
    ;; Contention is not a write failure. Return ownership to the shared
    ;; scheduler, which rechecks idle/busy/auth before making another job.
    ;; Preserve the last successful report and do not count a completed cycle.
    (if (or (wnn-fixed-auto--launch-wait-p wnn-fixed-auto--job)
            (wnn-fixed-auto--auth-wait-p wnn-fixed-auto--job))
        (let ((reason (if (wnn-fixed-auto--auth-wait-p wnn-fixed-auto--job)
                          'authentication-required 'other-operation)))
          (setf (plist-get wnn-fixed-auto--job :status) "deferred")
          (setq wnn-fixed-auto--collected wnn-fixed-auto--job
                wnn-fixed-auto--job nil
                wnn-fixed-auto--next-at (+ (float-time) wnn-sync-frequency-auto-poll-seconds)
                wnn-fixed-auto--reason reason))
      (setq wnn-fixed-auto--report (plist-get wnn-fixed-auto--job :report)
            wnn-fixed-auto--collected wnn-fixed-auto--job)
      (if (equal (plist-get wnn-fixed-auto--job :status) "done")
          (progn
            (cl-incf wnn-fixed-auto--completed)
            (setq wnn-fixed-auto--job nil
                  wnn-fixed-auto--next-at (+ (float-time) wnn-sync-fixed-frequency-interval)
                  wnn-fixed-auto--reason 'waiting-interval)
            (when (and (not wnn-fixed-auto--continuous)
                       (>= wnn-fixed-auto--completed wnn-sync-fixed-frequency-trial-cycles))
              (wnn-fixed-auto--remove)
              (setq wnn-fixed-auto--reason 'trial-complete)
              (message "固定辞書の自動起動試験: %s回完了。通常の自動同期は復帰しました。" wnn-fixed-auto--completed)))
	(if (and (plist-get wnn-fixed-auto--job :retryable)
		 (not (plist-get wnn-fixed-auto--job :paused)))
            (if wnn-fixed-auto--continuous
		(setq wnn-fixed-auto--job nil
                      wnn-fixed-auto--next-at (+ (float-time) wnn-sync-fixed-frequency-interval)
                      wnn-fixed-auto--reason 'waiting-retry)
              (wnn-fixed-auto--remove)
              (setq wnn-fixed-auto--reason 'retryable-failure)
              (message "固定辞書の試験は通信等で中断。通常の自動同期は復帰し、記録を保持しました。"))
          (let ((job wnn-fixed-auto--job))
            (wnn-fixed-auto--remove)
            (if (and wnn-fixed-auto--continuous wnn-sync-frequency-recovery-at-startup
                     (wnn-fixed-auto--recoverable-p job))
		(condition-case failure
                    (progn (wnn-sync-frequency-recovery-request job)
                           (setq wnn-fixed-auto--reason 'recovering))
                  (error
                   (setq wnn-fixed-auto--reason 'review-required)
                   (wnn-sync-frequency-recovery--notify 'review-required (error-message-string failure))))
              (setq wnn-fixed-auto--reason 'review-required)
              (display-warning 'wnn-sync "固定辞書の自動同期が停止。M-x wnn-sync-fixed-frequency-auto-status で確認してください。" :warning))))))))


(defun wnn-fixed-auto--finished (process &rest _)
  (when (eq (process-get process 'job) wnn-fixed-auto--job)
    (wnn-fixed-auto--collect) (wnn-fixed-auto--refresh)))
(defun wnn-fixed-auto--launch-finished (job)
  (when (eq job wnn-fixed-auto--job)
    (wnn-fixed-auto--collect) (wnn-fixed-auto--refresh)))

(defun wnn-fixed-auto--tick (token)
  "Use the shared scheduler; never obtain secrets while checking eligibility."
  (when (and wnn-fixed-auto--enabled (eq token wnn-fixed-auto--token))
    (wnn-fixed-auto--collect)
    (when wnn-fixed-auto--enabled
      (condition-case failure
          (let ((idle (current-idle-time)))
            (setq wnn-fixed-auto--reason
                  (cond
                   ((not (wnn-fixed-auto--options)) 'invalid-options)
                   (wnn-fixed-auto--job 'running)
                   ((not (and wnn-sync-frequency-auto-mode (wnn-sync-scheduler-registered-p 'frequency))) 'waiting-scheduler)
                   ((< (float-time) wnn-fixed-auto--next-at) 'waiting-interval)
                   ((or (not idle) (< (float-time idle) wnn-sync-fixed-frequency-idle-delay)
                        (input-pending-p)) 'waiting-idle)
                   ((or wnn-fexchange--active wnn-sync--async-run wnn-sync--running
                        wnn-sync--local-operation wnn-sync--rpc-busy
                        (wnn-fixed-special-pilot--busy)
                        (member (plist-get wnn-fixed-special-pilot--job :status) '("running" "waiting-idle")))
                    'other-operation)
                   ((not (wnn-sync--auto-auth-ready-p)) 'authentication-required)
                   ((not (and wnn-sync-receive-backend (fboundp 'wnn-search-environment)
                              (wnn-search-environment wnn-sync-receive-backend))) 'waiting-connection)
                   (t
                    (let ((wnn-fixed-special-pilot--quiet t)
                          (wnn-fixed-catalog-cycle-idle-delay wnn-sync-fixed-frequency-idle-delay)
                          (wnn-fixed-catalog-cycle-timeout wnn-sync-fixed-frequency-timeout))
                      (wnn-fixed-catalog-cycle-start))
                    (setq wnn-fixed-auto--job wnn-fixed-special-pilot--job)
                    'running))))
        ((error quit)
         (wnn-fixed-auto--remove)
         (setq wnn-fixed-auto--reason (car failure)))))
    (wnn-fixed-auto--refresh)))

(defun wnn-sync-fixed-frequency-trial-start (&optional continuous quiet)
  "Temporarily schedule bounded cycles from the existing ud-frequency timer."
  (interactive)
  (wnn-fixed-auto--collect-stop)
  (when (and wnn-fixed-auto--job (plist-get wnn-fixed-auto--job :stop-requested))
    (user-error "停止処理の完了を待っています。完了後に再度有効にしてください"))
  (when (or wnn-fixed-auto--enabled wnn-fixed-auto--job)
    (user-error "前の試験をstatusで確認し、必要ならstopしてください"))
  (when (plist-get wnn-fixed-special-pilot--job :paused)
    (user-error "未完了記録を保持しています。wnn-sync-frequency-recovery-statusで確認してください"))
  (unless (and (wnn-fixed-auto--options) wnn-sync-frequency-auto-mode (wnn-sync-scheduler-registered-p 'frequency))
    (user-error "既存のud頻度自動同期と試験設定を確認してください"))
  (wnn-fixed-special-pilot--verify)
  (setq wnn-fixed-auto--continuous continuous
        wnn-fixed-auto--enabled t wnn-fixed-auto--completed 0 wnn-fixed-auto--next-at 0
        wnn-fixed-auto--report nil wnn-fixed-auto--collected nil wnn-fixed-auto--reason 'waiting-idle)
  (setq wnn-fixed-auto--token (make-symbol "wnn-fixed-auto"))
  (wnn-sync-scheduler-register
   'fixed #'wnn-fixed-auto--tick wnn-fixed-auto--token
   'wnn-sync-frequency-auto-poll-seconds 'wnn-fixed-auto--next-at
   (lambda () wnn-fixed-auto--job) 'wnn-sync-fixed-frequency-idle-delay
   '(wnn-sync-fixed-frequency-interval wnn-sync-fixed-frequency-idle-delay
				       wnn-sync-fixed-frequency-timeout wnn-sync-frequency-auto-poll-seconds
				       wnn-sync-server-url wnn-sync-auth-user wnn-sync-source wnn-sync-receive-backend
				       wnn-sync--credential))
  (advice-add 'wnn-fixed-special-pilot--sentinel :after #'wnn-fixed-auto--finished)
  (advice-add 'wnn-fixed-special-pilot--launch :after #'wnn-fixed-auto--launch-finished)
  (wnn-sync-fixed-frequency-trial-status quiet))

(defun wnn-sync-fixed-frequency-trial-stop ()
  "Stop scheduling; retain completion ownership until the worker exits safely."
  (interactive)
  (let* ((job wnn-fixed-auto--job)
         (owned (and job (eq job wnn-fixed-special-pilot--job)))
         (process (and owned (plist-get job :process)))
         (live (and process (process-live-p process)))
         (awaiting-exit (and process
                             (or live (member (plist-get job :status) '("running" "stopping"))))))
    ;; Set intent before EOF can synchronously dispatch a terminal sentinel.
    (when owned
      (wnn-fixed-special-pilot--progress-fields job)
      (setf (plist-get job :stop-requested) t))
    ;; A dead process may still have its terminal sentinel queued in Emacs.
    (wnn-fixed-auto--remove awaiting-exit)
    (setq wnn-fixed-auto--reason (if awaiting-exit 'stopping 'stopped))
    (when owned
      (if awaiting-exit
          (progn
            (advice-add 'wnn-fixed-special-pilot--sentinel :after #'wnn-fixed-auto--finished)
            (wnn-fixed-special-pilot--stop-worker job))
        (wnn-fixed-special-pilot--cancel-input job)
        (when (member (plist-get job :status) '("waiting-idle" "waiting-auth" "deferred"))
          (setf (plist-get job :status) "cancelled"))
        (wnn-fixed-auto--collect-stop))))
  (wnn-sync-fixed-frequency-trial-status))

(defun wnn-fixed-auto--refresh ()
  "Update an existing status buffer without another timer or changing focus."
  (when (get-buffer "*Wnn fixed automatic trial*")
    (wnn-sync-fixed-frequency-trial-status t)))

(defun wnn-sync-fixed-frequency-trial-status (&optional quiet)
  (interactive)
  (wnn-fixed-auto--collect)
  (with-current-buffer (get-buffer-create "*Wnn fixed automatic trial*")
    (buffer-disable-undo)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (format "%s: %s\n状態: %s\n完了: %s%s\nアイドル: %s秒 / 最短間隔: %s秒\n直近記録: %s\n"
                      (if wnn-fixed-auto--continuous "固定辞書の自動同期" "固定辞書の自動起動試験")
                      (if wnn-fixed-auto--enabled "有効" "無効") wnn-fixed-auto--reason
                      wnn-fixed-auto--completed
                      (if wnn-fixed-auto--continuous "回" (format " / %s回" wnn-sync-fixed-frequency-trial-cycles))
                      wnn-sync-fixed-frequency-idle-delay wnn-sync-fixed-frequency-interval wnn-fixed-auto--report))
      (insert "\nWnnSync共通スケジューラから起動。待機用タイマーは1本です。\n")
      (insert (if wnn-fixed-auto--continuous
                  "停止: M-x wnn-sync-fixed-frequency-auto-mode。結果: M-x wnn-fixed-catalog-cycle-report。\n"
                "停止: M-x wnn-sync-fixed-frequency-trial-stop。巡回結果: M-x wnn-fixed-catalog-cycle-report。\n"))
      (special-mode))
    (unless (or quiet noninteractive) (display-buffer (current-buffer)))))
(define-minor-mode wnn-sync-fixed-frequency-auto-mode
  "Schedule enrolled fixed dictionaries from the existing ud-frequency timer."
  :global t :lighter nil :group 'wnn-sync-fixed-frequency
  (if wnn-sync-fixed-frequency-auto-mode
      (condition-case failure
          (wnn-sync-fixed-frequency-trial-start t (not (called-interactively-p 'interactive)))
        (error (setq wnn-sync-fixed-frequency-auto-mode nil) (signal (car failure) (cdr failure))))
    (wnn-sync-fixed-frequency-trial-stop)))
(defalias 'wnn-sync-fixed-frequency-auto-status #'wnn-sync-fixed-frequency-trial-status)
(provide 'fixed-frequency-auto-trial)
