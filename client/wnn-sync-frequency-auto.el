;;; wnn-sync-frequency-auto.el --- Idle-time enrolled ud frequency sync -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Opt-in scheduling for an existing enrollment.  Loading performs no IO.
;; Never initializes state, enrolls words, obtains passwords or changes init.
;;; Code:
(require 'wnn-sync-frequency-resume)
(declare-function wnn-sync-frequency-recovery-request "wnn-sync-frequency-recovery" (&optional owner kind))
(defgroup wnn-sync-frequency-auto nil "Idle-time enrolled ud frequency sync."
  :group 'wnn-sync-frequency-exchange)
(defcustom wnn-sync-frequency-auto-plan-file nil
  "Existing enrollment plan whose original journal and participant are reused."
  :type '(choice (const nil) file) :group 'wnn-sync-frequency-auto)
(defcustom wnn-sync-frequency-auto-interval 900
  "Minimum seconds between completed background attempts."
  :type 'number :group 'wnn-sync-frequency-auto)
(defcustom wnn-sync-frequency-auto-idle-delay 30
  "Idle seconds required before each background stage, including Wnn RPC."
  :type 'number :group 'wnn-sync-frequency-auto)
(defcustom wnn-sync-frequency-auto-timeout 900
  "Overall seconds allowed for one background cycle, including idle waits."
  :type 'number :group 'wnn-sync-frequency-auto)
(defcustom wnn-sync-frequency-auto-poll-seconds 15
  "Seconds between cheap eligibility checks; no RPC or HTTP during polling."
  :type 'number :group 'wnn-sync-frequency-auto)
(defvar wnn-sync-frequency-auto-mode nil)
(defvar wnn-fauto--timer nil)
(defvar wnn-fauto--token nil)
(defvar wnn-fauto--job nil)
(defvar wnn-fauto--run nil)
(defvar wnn-fauto--key nil)
(defvar wnn-fauto--checking nil)
(defvar wnn-fauto--next-at 0)
(defvar wnn-fauto--blocked nil)
(defvar wnn-fauto--reason 'disabled)
(defvar wnn-sync-frequency-auto-last-result nil)
(defvar wnn-sync-frequency-auto-last-success nil)

(defun wnn-fauto--options-valid-p ()
  (and (stringp wnn-sync-frequency-auto-plan-file)
       (file-name-absolute-p wnn-sync-frequency-auto-plan-file)
       (not (file-remote-p wnn-sync-frequency-auto-plan-file))
       (numberp wnn-sync-frequency-auto-interval) (>= wnn-sync-frequency-auto-interval 1)
       (numberp wnn-sync-frequency-auto-idle-delay) (>= wnn-sync-frequency-auto-idle-delay 0)
       (numberp wnn-sync-frequency-auto-timeout) (> wnn-sync-frequency-auto-timeout 0)
       (numberp wnn-sync-frequency-auto-poll-seconds) (>= wnn-sync-frequency-auto-poll-seconds 1)))

(defun wnn-fauto--plan-stamp (file)
  "Pin plan identity, data update time and permissions, excluding atime/ctime.
A repeated chmod to identical permissions need not invalidate a running plan."
  (let ((attributes (file-attributes file 'integer)))
    (unless attributes (error "Frequency plan disappeared"))
    (list (file-truename file) (file-attribute-inode-number attributes)
          (file-attribute-size attributes) (file-attribute-modification-time attributes)
          (file-modes file) (file-attribute-user-id attributes)
          (file-attribute-link-number attributes))))

(defun wnn-fauto--config-key ()
  "Pin non-secret configuration and the immutable plan, without parsing JSON."
  (list wnn-sync-frequency-auto-plan-file
        (wnn-fauto--plan-stamp wnn-sync-frequency-auto-plan-file)
        wnn-sync-server-url wnn-sync-auth-user wnn-sync-source
        wnn-sync-ud-dictionary wnn-sync-receive-backend
        wnn-sync-outbox-directory wnn-sync-progress-file
        wnn-sync-target-lock-program wnn-sync-vocabulary-lock-file
        wnn-sync-frequency-auto-interval wnn-sync-frequency-auto-idle-delay
        wnn-sync-frequency-auto-timeout))

(defun wnn-fauto--owns-run-p ()
  (and wnn-fauto--run (eq wnn-fauto--run wnn-fexchange--active)))

(defun wnn-fauto--vocabulary-tick (original &rest args)
  "Defer only background vocabulary starts while our frequency cycle runs.
Manual registration remains available; its context change stops this cycle."
  (if (wnn-fauto--owns-run-p)
      (setq wnn-sync--auto-last-reason 'frequency-running)
    (apply original args)))

(defun wnn-fauto--completed (token job result)
  "Ignore retired callbacks; retain only redacted status for the current owner."
  (when (eq job wnn-fauto--job)
    (setq wnn-fauto--job nil wnn-fauto--run nil)
    (when (and wnn-sync-frequency-auto-mode (eq token wnn-fauto--token))
      (setq wnn-sync-frequency-auto-last-result (copy-tree result)
            wnn-fauto--reason (plist-get result :status)
            wnn-fauto--next-at (+ (float-time) wnn-sync-frequency-auto-interval))
      (wnn-sync-health-record 'frequency (plist-get result :status) nil
                              (list (cons 'completed (plist-get result :completed))
                                    (cons 'reason (plist-get result :error))))
      (when (eq 'done (plist-get result :status))
        (setq wnn-sync-frequency-auto-last-success (float-time)))
      (when (or (plist-get result :write-review-required)
                (eq 'wnn-sync-frequency-review-required (plist-get result :error)))
        (setq wnn-fauto--blocked t wnn-fauto--reason 'review-required)
        (when (bound-and-true-p wnn-sync-frequency-recovery-at-startup)
          (condition-case failure
              (progn
                (require 'wnn-sync-frequency-recovery)
                (wnn-sync-frequency-recovery-request nil 'ud))
            (error (display-warning 'wnn-sync (concat "ud頻度の回復を保留: " (error-message-string failure)) :warning))))))))

(defun wnn-fauto--stop-owned ()
  (when (wnn-fauto--owns-run-p)
    ;; Existing cancellation completes/aborts one in-flight write safely.
    (wnn-sync-frequency-exchange-cancel)))

(defun wnn-fauto--tick (token)
  "Consider one cycle without acquiring credentials, connecting or displaying UI."
  (when (and wnn-sync-frequency-auto-mode (eq token wnn-fauto--token)
             (not wnn-fauto--checking))
    (let ((wnn-fauto--checking t))
      (condition-case failure
          (let ((idle (current-idle-time)))
            (setq wnn-fauto--reason
                  (cond
                   ((not (wnn-fauto--options-valid-p)) 'invalid-options)
                   (wnn-fauto--blocked 'review-required)
                   ((wnn-fauto--owns-run-p)
                    (unless (equal wnn-fauto--key (wnn-fauto--config-key))
                      (wnn-fauto--stop-owned))
                    'running)
                   ((or wnn-fexchange--active wnn-sync--async-run wnn-sync--running
                        wnn-sync--local-operation wnn-sync--rpc-busy
                        (and (boundp 'wnn-fenroll--job)
                             (eq 'checking (plist-get wnn-fenroll--job :status))))
                    'other-operation)
                   ((or (not idle) (< (float-time idle) wnn-sync-frequency-auto-idle-delay)
                        (input-pending-p)) 'waiting-idle)
                   ((< (float-time) wnn-fauto--next-at) 'waiting-interval)
                   ((not (and wnn-sync-receive-backend (fboundp 'wnn-search-environment)
                              (wnn-search-environment wnn-sync-receive-backend)))
                    'waiting-connection)
                   ((not (wnn-sync--auto-auth-ready-p)) 'authentication-required)
                   (t
                    ;; Set the backoff before any validation can fail.
                    (setq wnn-fauto--next-at (+ (float-time) wnn-sync-frequency-auto-interval)
                          wnn-fauto--key (wnn-fauto--config-key))
                    (wnn-sync-frequency-resume-prepare wnn-sync-frequency-auto-plan-file t)
                    (setq wnn-fauto--job wnn-fresume--job)
                    (let ((job wnn-fauto--job) (key wnn-fauto--key)
                          (wnn-sync-frequency-resume-timeout wnn-sync-frequency-auto-timeout)
                          (wnn-sync-frequency-exchange-idle-delay wnn-sync-frequency-auto-idle-delay))
                      (setf (plist-get job :context-guard)
                            (lambda () (and wnn-sync-frequency-auto-mode
                                            (eq token wnn-fauto--token)
                                            (equal key (wnn-fauto--config-key)))))
                      (wnn-fresume--start
                       t (lambda (finished result) (wnn-fauto--completed token finished result)))
                      (setq wnn-fauto--run wnn-fexchange--active))
                    'running))))
        ((error quit)
         (setq wnn-fauto--reason (car failure)
               wnn-fauto--next-at (+ (float-time)
                                     (if (wnn-fauto--options-valid-p)
                                         wnn-sync-frequency-auto-interval 900)))
         (when (eq 'wnn-sync-frequency-review-required (car failure))
           (setq wnn-fauto--blocked t)))))))

(defun wnn-fauto--shutdown ()
  (wnn-sync-scheduler-unregister 'frequency)
  ;; 統合前の版から単独で読み直した場合も旧timerを残さない。
  (when (timerp wnn-fauto--timer) (cancel-timer wnn-fauto--timer))
  (setq wnn-fauto--timer nil)
  (wnn-fauto--stop-owned)
  (advice-remove 'wnn-sync--auto-tick #'wnn-fauto--vocabulary-tick)
  (remove-hook 'kill-emacs-hook #'wnn-fauto--exit))
(defun wnn-fauto--exit ()
  (setq wnn-sync-frequency-auto-mode nil)
  (wnn-fauto--shutdown))

;;;###autoload
(define-minor-mode wnn-sync-frequency-auto-mode
  "Opt into idle-time synchronization of already enrolled ud frequencies.
Set the original plan, matching C helper and vocabulary lock first.
No state is initialized, no word is enrolled and no password is requested.
Unknown dictionary-write outcomes block future automatic cycles."
  :global t :group 'wnn-sync-frequency-auto :lighter nil
  (wnn-fauto--shutdown)
  (if (not wnn-sync-frequency-auto-mode)
      (setq wnn-fauto--reason 'disabled)
    (unless (wnn-fauto--options-valid-p)
      (setq wnn-sync-frequency-auto-mode nil)
      (user-error "既存計画と頻度同期の間隔・待機時間を確認してください"))
    (when wnn-fexchange--active
      (setq wnn-sync-frequency-auto-mode nil)
      (user-error "実行中の頻度処理を終了してから有効にしてください"))
    (setq wnn-fauto--token (make-symbol "wnn-frequency-auto")
          wnn-fauto--next-at 0 wnn-fauto--blocked nil wnn-fauto--reason 'waiting-idle)
    (condition-case failure
        (progn
          (advice-add 'wnn-sync--auto-tick :around #'wnn-fauto--vocabulary-tick)
          (wnn-sync-scheduler-register
           'frequency #'wnn-fauto--tick wnn-fauto--token
           'wnn-sync-frequency-auto-poll-seconds 'wnn-fauto--next-at #'wnn-fauto--owns-run-p
           'wnn-sync-frequency-auto-idle-delay
           '(wnn-sync-frequency-auto-plan-file wnn-sync-server-url wnn-sync-auth-user wnn-sync-source
             wnn-sync-ud-dictionary wnn-sync-receive-backend wnn-sync-outbox-directory wnn-sync-progress-file
             wnn-sync-target-lock-program wnn-sync-vocabulary-lock-file wnn-sync-frequency-auto-interval
             wnn-sync-frequency-auto-idle-delay wnn-sync-frequency-auto-timeout
             wnn-sync-frequency-auto-poll-seconds wnn-sync--credential))
          (add-hook 'kill-emacs-hook #'wnn-fauto--exit))
      ((error quit)
       (setq wnn-sync-frequency-auto-mode nil)
       (wnn-fauto--shutdown)
       (signal (car failure) (cdr failure))))))

(defun wnn-sync-frequency-auto-status ()
  "Display background status without dictionary, journal, network or secret IO."
  (interactive)
  (let ((result wnn-sync-frequency-auto-last-result))
    (with-current-buffer (get-buffer-create "*Wnn frequency automatic*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "ud頻度の自動同期: %s\n状態: %s\nアイドル: %s秒 / 最短間隔: %s秒\n最終成功: %s\n"
                        (if wnn-sync-frequency-auto-mode "有効" "無効") wnn-fauto--reason
                        wnn-sync-frequency-auto-idle-delay wnn-sync-frequency-auto-interval
                        (wnn-sync--status-time wnn-sync-frequency-auto-last-success)))
        (when result (insert (format "最終結果: %S\n" result)))
        (insert "\n共有済みの語だけが対象です。登録・削除や語彙世代の変化は自動で補正しません。\n")
        (insert "停止: M-x wnn-sync-frequency-auto-mode\n")
        (goto-char (point-min)) (special-mode))
      (unless noninteractive (display-buffer (current-buffer))))))
(provide 'wnn-sync-frequency-auto)
;;; wnn-sync-frequency-auto.el ends here
