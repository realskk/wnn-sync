;;; wnn-sync-frequency-daily.el --- Installed frequency startup -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Code:
(require 'wnn-sync-frequency-auto)
(require 'wnn-sync-vocabulary-lock)
(require 'wnn-sync-word-origin)
(require 'wnn-sync-frequency-join-auto)
(require 'wnn-sync-frequency-recovery)
(defcustom wnn-sync-frequency-join-at-startup nil
  "Enable new-word participation with installed frequency synchronization.
When non-nil, an existing lifecycle journal takes precedence over normal
frequency startup.  No participant or baseline is initialized."
  :type 'boolean :group 'wnn-sync-frequency-state)
(declare-function wnn-sync-fixed-frequency-enable "wnn-sync-fixed-frequency")
(defvar wnn-fdaily--pending nil)
(defvar wnn-fdaily--state nil)
(defvar wnn-fdaily--last-error nil)
(defvar wnn-fdaily--checking nil)
(defvar wnn-fdaily--token nil)
(defvar wnn-fdaily--next-at 0)
(defvar wnn-fdaily--poll 15)
(defvar wnn-fdaily--idle-delay 30)
(defvar wnn-fdaily--restore-options nil "Dynamically supplied recovery startup preferences.")
(defvar wnn-fdaily--pending-options nil "Recovery preferences retained during deferred startup.")

(defun wnn-fdaily--retire-wait ()
  "Retire the startup reservation after activation or a non-transient failure."
  (setq wnn-fdaily--pending nil wnn-fdaily--token nil wnn-fdaily--pending-options nil)
  (remove-hook 'after-load-functions #'wnn-fdaily--activate)
  (wnn-sync-scheduler-unregister 'frequency-startup))

(defun wnn-fdaily--tick (token)
  "Retry a deferred startup without depending on another library load."
  (when (and wnn-fdaily--pending (eq token wnn-fdaily--token)
             (>= (float-time) wnn-fdaily--next-at))
    (let ((idle (current-idle-time)))
      (when (and idle (>= (float-time idle) wnn-fdaily--idle-delay)
                 (not (input-pending-p)))
        (wnn-fdaily--activate)))))

(defun wnn-fdaily--configuration ()
  "Read installed metadata; return (LOCK RECOVERY UD-PENDING) without RPC."
  (unless (and (wnn-fauto--options-valid-p)
               (stringp wnn-sync-target-lock-program)
               (file-executable-p wnn-sync-target-lock-program)
               (or (not wnn-sync-frequency-join-at-startup) (wnn-fjauto--options)))
    (user-error "通常配置の計画とC補助コマンド・参加設定を確認してください"))
  (let* ((plan (wnn-froll--validate (wnn-froll--read wnn-sync-frequency-auto-plan-file)))
         (identity (wnn-froll--identity plan)) (epoch (wnn-fproto--get "epoch_id" plan))
         (state (wnn-sync-frequency-state-read identity epoch))
         (lock (wnn-fproto--get "target_lock" state))
         (journal (wnn-fjlife--path)) recovery)
    (unless (and (equal (system-name) (wnn-fproto--get "source" plan))
                 (equal wnn-sync-source (wnn-fproto--get "source" plan))
                 (equal wnn-sync-server-url (wnn-fproto--get "server_url" plan))
                 (equal wnn-sync-auth-user (wnn-fproto--get "auth_user" plan))
                 (equal (expand-file-name wnn-sync-frequency-state-file)
                        (expand-file-name (wnn-fproto--get "state_file" plan)))
                 (equal wnn-sync-ud-dictionary
                        (wnn-fproto--get "dictionary_path" (wnn-fproto--get "target" plan)))
                 state (eql 4 (wnn-fproto--get "frequency_state_version" state)))
      (user-error "頻度記録の端末・接続先・辞書を確認してください"))
    (when (and wnn-sync-vocabulary-lock-file (not (equal lock wnn-sync-vocabulary-lock-file)))
      (user-error "既存の共有ロックが異なります"))
    (if (file-exists-p journal)
        (progn
          (unless wnn-sync-frequency-join-at-startup
            (user-error "未完了の頻度参加があります。参加の起動設定を確認してください"))
          (let* ((args (wnn-fjlife--args identity epoch lock wnn-sync-frequency-auto-plan-file))
                 (key (wnn-fjlife--key args)))
            (unless (wnn-fjlife--read journal args key)
              (error "Lifecycle disappeared during startup")))
          (setq recovery t))
      (wnn-fjinstall--compatible plan state)
      (unless (eq :null (wnn-fproto--get "pending" state))
        (unless wnn-sync-frequency-recovery-at-startup
          (user-error "未完了の頻度操作を確認してください"))
        (setq recovery 'ud)))
    (list lock recovery (and (eq recovery 'ud) (wnn-fproto--get "pending" state)))))

(defun wnn-fdaily--ud-recovery-kind (lock pending)
  "Select the owner of the durable gate before recovering a pending UD word.
A PREPARED or COMPLETE UD journal can legitimately coexist with a later fixed
write.  Recover that gate first; never clear it or attempt the UD SAVE here."
  (if (not pending) 'ud
    (let ((blocked (wnn-sync-target-lock-call lock (lambda (guard) (funcall guard 'status)))))
      (cond
       ((or (not blocked) (equal blocked (wnn-fproto--get "transaction_id" pending))) 'ud)
       ((member (wnn-fproto--get "phase" pending) '("prepared" "complete")) nil)
       (t (signal 'wnn-sync-frequency-review-required '("UD pending write has a different gate owner")))))))

(defun wnn-fdaily--activate (&optional _file)
  "Validate deferred startup and its recovery owner before enabling modes."
  (let* ((options wnn-fdaily--pending-options)
         (recovery-job (plist-get options :recovery-job))
         (token wnn-fdaily--token)
         (valid (or (not recovery-job) (wnn-sync-frequency-recovery--startup-valid-p recovery-job))))
    (cond
     ((and wnn-fdaily--pending (not valid))
      (wnn-fdaily--retire-wait)
      (wnn-sync-frequency-recovery--startup-finished recovery-job 'deferred "回復後の起動予約が無効です"))
     ((and wnn-fdaily--pending (not wnn-fdaily--checking)
           (cl-every #'fboundp wnn-sync-vocabulary-lock--mutations)
           (not (wnn-fjlife--busy))
           (or (not recovery-job)
               (let ((idle (current-idle-time)))
                 (and idle (>= (float-time idle) wnn-fdaily--idle-delay) (not (input-pending-p))))))
      (let ((stage 'configuration) (retired nil) (wnn-fdaily--checking t)
            (wnn-fdaily--restore-options options)
            (wnn-sync-frequency-join-at-startup
             (if options (plist-get options :join) wnn-sync-frequency-join-at-startup))
            (wnn-sync-fixed-frequency-at-startup
             (if options (plist-get options :fixed) wnn-sync-fixed-frequency-at-startup)))
        (cl-labels ((owned ()
                      (unless (and (eq token wnn-fdaily--token)
                                   (or (not recovery-job)
                                       (wnn-sync-frequency-recovery--startup-valid-p recovery-job)))
                        (error "回復後の起動予約が変わりました")))
                    (retire ()
                      (owned)
                      (wnn-fdaily--retire-wait)
                      (setq retired t)))
          (condition-case failure
              (let* ((configuration (wnn-fdaily--configuration)) (recovery (cadr configuration)))
                (owned)
                (setq wnn-sync-vocabulary-lock-file (car configuration))
                (if (eq recovery 'ud)
                    (progn
                      (setq stage 'target-lock)
                      (let ((kind (wnn-fdaily--ud-recovery-kind (car configuration) (nth 2 configuration))))
                        (owned)
                        (wnn-sync-frequency-recovery-request nil kind)
                        (owned)
                        (setq wnn-fdaily--state (if (eq kind 'ud) 'recovering-ud 'recovering-fixed)
                              wnn-fdaily--last-error nil))
                      (retire))
                  (setq stage 'target-lock)
                  (wnn-sync-vocabulary-lock-enable)
                  (owned)
                  (setq stage 'word-origin)
                  (when wnn-sync-word-origin-recording (wnn-sync-word-origin-enable))
                  (owned)
                  (setq stage 'frequency-start)
                  (if recovery
                      (progn
                        (when wnn-sync-frequency-auto-mode (wnn-sync-frequency-auto-mode -1))
                        (when wnn-sync-auto-mode (wnn-sync-auto-mode -1))
                        (owned)
                        (wnn-sync-frequency-join-auto-mode 1)
                        (owned)
                        (setq wnn-fdaily--state 'recovering))
                    (wnn-sync-frequency-auto-mode 1)
                    (owned)
                    (when wnn-sync-frequency-join-at-startup (wnn-sync-frequency-join-auto-mode 1))
                    (owned)
                    (setq wnn-fdaily--state 'enabled))
                  (owned)
                  (setq wnn-fdaily--last-error nil)
                  (when (locate-library "wnn-sync-fixed-frequency")
                    (condition-case fixed-failure
                        (progn (load "wnn-sync-fixed-frequency" nil t)
                               (owned)
                               (wnn-sync-fixed-frequency-enable))
                      (error
                       (owned)
                       (setq wnn-fdaily--last-error
                             (list :stage 'fixed-frequency :type (car fixed-failure)
                                   :message (error-message-string fixed-failure)))
                       (display-warning 'wnn-sync
                                        (concat "固定辞書頻度の起動を保留: " (error-message-string fixed-failure)) :warning))))
                  (owned)
                  ;; Keep the same intent across a lifecycle recovery, then
                  ;; revalidate ordinary startup after that owner finishes.
                  (unless (and recovery-job (eq wnn-fdaily--state 'recovering))
                    (retire))))
            (wnn-sync-target-lock-busy
             (when (eq token wnn-fdaily--token)
               (if (eq stage 'target-lock)
                   (setq wnn-fdaily--state 'waiting-lock
                         wnn-fdaily--next-at (+ (float-time) wnn-fdaily--poll) wnn-fdaily--last-error nil)
                 (wnn-fdaily--retire-wait)
                 (setq retired t wnn-fdaily--state 'deferred
                       wnn-fdaily--last-error
                       (list :stage stage :type (car failure) :message (error-message-string failure))))))
            ((error quit)
             (when (eq token wnn-fdaily--token)
               (wnn-fdaily--retire-wait)
               (setq retired t wnn-fdaily--state 'deferred
                     wnn-fdaily--last-error
                     (list :stage stage :type (car failure) :message (error-message-string failure)))
               (if (and wnn-sync-frequency-recovery-at-startup
                        (eq (car failure) 'wnn-sync-target-lock-recovery-required)
                        (or (not recovery-job) (wnn-sync-frequency-recovery--startup-valid-p recovery-job)))
                   (condition-case recovery-failure
                       (progn (wnn-sync-frequency-recovery-request) (setq wnn-fdaily--state 'recovering-fixed))
                     (error (display-warning 'wnn-sync
                                             (concat "頻度回復を開始できません: " (error-message-string recovery-failure)) :warning)))
                 (display-warning 'wnn-sync
                                  (concat "Wnn頻度同期の起動を保留: " (error-message-string failure)) :warning))
               (force-mode-line-update t))))
        (when (and recovery-job (or retired (eq token wnn-fdaily--token)))
          (wnn-sync-frequency-recovery--startup-finished
           recovery-job wnn-fdaily--state (plist-get wnn-fdaily--last-error :message)))))))))

;;;###autoload
(defun wnn-sync-frequency-enable ()
  "Reuse installed state and schedule opted-in frequency synchronization.
Configuration belongs in Emacs Lisp.  No participant or journal is created.
A valid lifecycle takes precedence over partial state/plan compatibility;
fixed recovery waits for real idle, existing Tamago connection and cached auth.
Pending UD writes use supervised isolated recovery without shared
connection RPC.
During startup wait for Tamago RPC definitions without connecting, sending
HTTP, requesting secrets, or advancing an unfinished operation."
  (interactive)
  (when (wnn-fjlife--busy)
    (user-error "実行中の登録・同期・Wnn通信を先に終了してください"))
  (let ((configuration (wnn-fdaily--configuration)))
    (setq wnn-sync-vocabulary-lock-file (car configuration)
          wnn-fdaily--pending t wnn-fdaily--state 'waiting-tamago
          wnn-fdaily--token (make-symbol "wnn-frequency-startup")
          wnn-fdaily--pending-options (copy-sequence wnn-fdaily--restore-options)
          wnn-fdaily--next-at 0)
    (add-hook 'after-load-functions #'wnn-fdaily--activate)
    (wnn-sync-scheduler-register
     'frequency-startup #'wnn-fdaily--tick wnn-fdaily--token
     'wnn-fdaily--poll 'wnn-fdaily--next-at (lambda () nil)
     'wnn-fdaily--idle-delay nil)
    (wnn-fdaily--activate)
    wnn-fdaily--state))
(defun wnn-sync-frequency-startup-status ()
  "Report startup failures without accessing files, authentication or RPC."
  (interactive)
  (let ((result (list :state wnn-fdaily--state :failure wnn-fdaily--last-error
                      :ud (list :enabled (and wnn-sync-frequency-auto-mode t)
                                :reason wnn-fauto--reason :last-success wnn-sync-frequency-auto-last-success)
                      :fixed (list :enabled (and (bound-and-true-p wnn-fixed-auto--enabled) t)
                                   :reason (bound-and-true-p wnn-fixed-auto--reason))
                      :scheduler (wnn-sync-scheduler-status)
                      :recovery (wnn-sync-frequency-recovery-status))))
    (when (called-interactively-p 'interactive)
      (with-current-buffer (get-buffer-create "*Wnn frequency startup*")
        (let ((inhibit-read-only t)) (erase-buffer) (pp result (current-buffer)) (special-mode))
        (pop-to-buffer (current-buffer))))
    result))
(provide 'wnn-sync-frequency-daily)
;;; wnn-sync-frequency-daily.el ends here
