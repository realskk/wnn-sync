;;; wnn-sync-frequency-join-auto.el --- Opt-in new-word participation scheduler -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Loading is inert.  Explicit mode starts cheap eligibility polling.  Each
;; eligible attempt recovers a saved lifecycle or enrolls at most one new word.
;; No settings/init edits, automatic authentication, or state initialization.
;;; Code:
(require 'wnn-sync-frequency-join-lifecycle)
(defgroup wnn-sync-frequency-join-auto nil "New-word frequency participation."
  :group 'wnn-sync-frequency-state)
(defcustom wnn-sync-frequency-join-auto-idle-delay 30
  "Idle seconds required before every local stage of a background join."
  :type 'number :group 'wnn-sync-frequency-join-auto)
(defcustom wnn-sync-frequency-join-auto-interval 900
  "Minimum seconds after a completed or failed single-word attempt."
  :type 'number :group 'wnn-sync-frequency-join-auto)
(defcustom wnn-sync-frequency-join-auto-poll-seconds 15
  "Seconds between lightweight scheduler checks."
  :type 'number :group 'wnn-sync-frequency-join-auto)
(defcustom wnn-sync-frequency-join-auto-timeout 900
  "Overall seconds allowed for a join attempt, including idle/HTTP waits."
  :type 'number :group 'wnn-sync-frequency-join-auto)
(defvar wnn-fjauto--timer nil)
(defvar wnn-fjauto--token nil)
(defvar wnn-fjauto--checking nil)
(defvar wnn-fjauto--handle nil)
(defvar wnn-fjauto--config nil)
(defvar wnn-fjauto--next-at 0)
(defvar wnn-fjauto--deadline nil)
(defvar wnn-fjauto--blocked nil)
(defvar wnn-fjauto--reason 'disabled)
(defvar wnn-sync-frequency-join-auto-last-result nil)
(defvar wnn-sync-frequency-join-auto-mode nil)

(defun wnn-fjauto--options ()
  (and (stringp wnn-sync-frequency-auto-plan-file)
       (file-name-absolute-p wnn-sync-frequency-auto-plan-file)
       (not (file-remote-p wnn-sync-frequency-auto-plan-file))
       (stringp wnn-sync-frequency-join-lifecycle-file)
       (file-name-absolute-p wnn-sync-frequency-join-lifecycle-file)
       (not (file-remote-p wnn-sync-frequency-join-lifecycle-file))
       (numberp wnn-sync-frequency-join-auto-idle-delay)
       (>= wnn-sync-frequency-join-auto-idle-delay 0)
       (numberp wnn-sync-frequency-join-auto-interval)
       (>= wnn-sync-frequency-join-auto-interval 1)
       (numberp wnn-sync-frequency-join-auto-poll-seconds)
       (>= wnn-sync-frequency-join-auto-poll-seconds 1)
       (numberp wnn-sync-frequency-join-auto-timeout)
       (> wnn-sync-frequency-join-auto-timeout 0)))

(defun wnn-fjauto--key ()
  "Non-secret options only; no file stat, JSON, RPC or secret access."
  (let ((context (wnn-fjoin-client--context-key)))
    ;; The C lock wrapper binds one option while readiness is rechecked inside
    ;; a runner.  Normalize only our verified lock; real option changes differ.
    (when (and wnn-fjauto--handle wnn-fjauto--config
               (functionp wnn-sync-vocabulary-lock--guard)
               (equal wnn-sync-vocabulary-lock--held-file
                      (nth 2 (plist-get wnn-fjauto--handle :args)))
               (equal (nth 7 context) wnn-sync-vocabulary-lock--held-file))
      (setf (nth 7 context) (nth 7 (nth 2 wnn-fjauto--config))))
    (list wnn-sync-frequency-auto-plan-file wnn-sync-frequency-join-lifecycle-file
          context wnn-sync-frequency-join-auto-idle-delay
          wnn-sync-frequency-join-auto-interval wnn-sync-frequency-join-auto-poll-seconds
          wnn-sync-frequency-join-auto-timeout)))

(defun wnn-fjauto--idle ()
  (let ((idle (current-idle-time)))
    (and idle (>= (float-time idle) wnn-sync-frequency-join-auto-idle-delay)
         (not (input-pending-p)))))

(defun wnn-fjauto--foreign ()
  (or wnn-sync--running wnn-sync--async-run wnn-sync--rpc-busy
      wnn-sync--local-operation wnn-fexchange--active
      wnn-fjmanage--active wnn-fjrunner--active wnn-fjoin-client--active
      wnn-fjoin-session--active
      (and wnn-fjlife--active
           (plist-get (plist-get wnn-fjlife--active :manager) :active))
      (and (boundp 'wnn-fenroll--job)
           (eq 'checking (plist-get wnn-fenroll--job :status)))))

(defun wnn-fjauto--stop-owned ()
  (when wnn-fjauto--handle
    (when (eq wnn-fjauto--handle wnn-fjlife--active)
      (wnn-sync-frequency-join-lifecycle-stop wnn-fjauto--handle))
    (setq wnn-sync-frequency-join-auto-last-result
          (wnn-sync-frequency-join-lifecycle-status wnn-fjauto--handle)
          wnn-fjauto--handle nil wnn-fjauto--deadline nil)))

(defun wnn-fjauto--ready (token key)
  (and wnn-sync-frequency-join-auto-mode (eq token wnn-fjauto--token)
       (equal key (wnn-fjauto--key)) (wnn-fjauto--idle)
       (or (not wnn-fjauto--deadline) (< (float-time) wnn-fjauto--deadline))
       (not (or wnn-sync--running wnn-sync--async-run wnn-sync--rpc-busy
                wnn-sync--local-operation wnn-fexchange--active))))

(defun wnn-fjauto--begin (token)
  "Validate actual target, then resume intent first or start one lifecycle."
  (let* ((plan (wnn-froll--validate (wnn-froll--read wnn-sync-frequency-auto-plan-file)))
         (identity (wnn-froll--identity plan)) (epoch (wnn-fjoin--get "epoch_id" plan))
         (state (wnn-sync-frequency-state-read identity epoch))
         (lock (wnn-fjoin--get "target_lock" state))
         (key wnn-fjauto--config)
         (frequency-next (and wnn-sync-frequency-auto-mode wnn-fauto--next-at))
         (ready (lambda () (wnn-fjauto--ready token key))))
    (unless (and state
                 (equal (expand-file-name wnn-sync-frequency-state-file)
                        (expand-file-name (wnn-fjoin--get "state_file" plan))))
      (error "Installed enrollment plan/state differs"))
    (wnn-sync--with-local-operation
      (let* ((wnn-sync--rpc-busy t) (context (wnn-sync--receive-context)))
        (unless (equal (wnn-sync--tamago-target (car context)) (wnn-fjoin--get "target" identity))
          (error "Existing Tamago target differs from enrollment"))))
    ;; A timer/callback may have run during validation.  Recheck before pausing.
    (unless (and (funcall ready) (not (wnn-fjauto--foreign)))
      (error "Eligibility changed during join preparation"))
    (setq wnn-fjauto--deadline (+ (float-time) wnn-sync-frequency-join-auto-timeout)
          wnn-fjauto--handle
          (if (file-exists-p (wnn-fjlife--path))
              (wnn-sync-frequency-join-lifecycle-resume
               identity epoch lock wnn-sync-frequency-auto-plan-file nil ready)
            (wnn-sync-frequency-join-lifecycle-start
             identity epoch lock wnn-sync-frequency-auto-plan-file nil nil ready)))
    ;; Pause/resume must not reset a not-yet-due normal full-frequency scan.
    (setf (plist-get (plist-get wnn-fjauto--handle :manager) :frequency-not-before)
          frequency-next)))

(defun wnn-fjauto--settle-lock-wait-p (handle failure)
  "Allow lock contention only after confirmed completion and mode restoration."
  (and (eq (car failure) 'wnn-sync-target-lock-busy) handle
       (let ((status (wnn-sync-frequency-join-lifecycle-status handle)))
         (and (not (plist-get status :active))
              (eq (plist-get status :phase) 'done)
              (not (plist-get status :error))
              (eq t (plist-get status :vocabulary-restoration))
              (eq t (plist-get status :frequency-restoration))))))

(defun wnn-fjauto--tick (token)
  "Only eligible work performs IO; waiting and active polling remain cheap."
  (when (and wnn-sync-frequency-join-auto-mode (eq token wnn-fjauto--token)
             (not wnn-fjauto--checking))
    (let ((wnn-fjauto--checking t))
      (condition-case failure
          (cond
           (wnn-fjauto--blocked nil)
           ((not (wnn-fjauto--options))
            (setq wnn-fjauto--blocked t wnn-fjauto--reason 'invalid-options)
            (wnn-fjauto--stop-owned))
           ((not (equal wnn-fjauto--config (wnn-fjauto--key)))
            (setq wnn-fjauto--blocked t wnn-fjauto--reason 'configuration-changed)
            (wnn-fjauto--stop-owned))
           (wnn-fjauto--handle
            (let* ((handle wnn-fjauto--handle)
                   (status (wnn-sync-frequency-join-lifecycle-status handle)))
              (cond
               ((and (plist-get status :active) (>= (float-time) wnn-fjauto--deadline))
                (wnn-fjauto--stop-owned)
                (setq wnn-fjauto--reason 'timeout
                      wnn-fjauto--next-at (+ (float-time) wnn-sync-frequency-join-auto-interval)))
               ((plist-get status :active) (setq wnn-fjauto--reason 'running))
               ((not (wnn-fjauto--idle)) (setq wnn-fjauto--reason 'waiting-idle))
               (t
                (setq wnn-sync-frequency-join-auto-last-result
                      (wnn-sync-frequency-join-lifecycle-settle handle)
                      wnn-fjauto--handle nil wnn-fjauto--deadline nil
                      wnn-fjauto--next-at (+ (float-time) wnn-sync-frequency-join-auto-interval)
                      wnn-fjauto--reason (plist-get status :phase))
                (wnn-sync-health-record 'join
                 (if (and (eq (plist-get wnn-sync-frequency-join-auto-last-result :phase) 'done)
                          (not (plist-get wnn-sync-frequency-join-auto-last-result :error))
                          (not (plist-get wnn-sync-frequency-join-auto-last-result :intent-retained))) 'done 'failed)
                 nil (list (cons 'reason (plist-get wnn-sync-frequency-join-auto-last-result :error))))
                (when (eq 'wnn-sync-frequency-review-required (plist-get status :error))
                  (setq wnn-fjauto--blocked t wnn-fjauto--reason 'review-required))))))
           ((wnn-fjauto--foreign) (setq wnn-fjauto--reason 'other-operation))
           ((not (wnn-fjauto--idle)) (setq wnn-fjauto--reason 'waiting-idle))
           ((< (float-time) wnn-fjauto--next-at) (setq wnn-fjauto--reason 'waiting-interval))
           ((not (and wnn-sync-receive-backend (fboundp 'wnn-search-environment)
                      (wnn-search-environment wnn-sync-receive-backend)))
            (setq wnn-fjauto--reason 'waiting-connection))
           ((not (wnn-sync--auto-auth-ready-p)) (setq wnn-fjauto--reason 'authentication-required))
           (t
            (setq wnn-fjauto--next-at (+ (float-time) wnn-sync-frequency-join-auto-interval))
            (wnn-fjauto--begin token)
            (setq wnn-fjauto--reason 'running)))
        ((error quit)
         (setq wnn-fjauto--reason (car failure)
               wnn-fjauto--next-at
               (+ (float-time) (if (and (numberp wnn-sync-frequency-join-auto-interval)
                                       (>= wnn-sync-frequency-join-auto-interval 1))
                                  wnn-sync-frequency-join-auto-interval 900)))
         ;; A busy lock before archiving a completed/restored lifecycle is
         ;; transient. Keep this same owner and journal for the next poll.
         ;; Other archive/configuration failures still require review.
         (if (wnn-fjauto--settle-lock-wait-p wnn-fjauto--handle failure)
             (setq wnn-fjauto--reason 'waiting-lock
                   wnn-fjauto--next-at (+ (float-time) wnn-sync-frequency-join-auto-poll-seconds))
           (when (or wnn-fjauto--handle
                     (eq (car failure) 'wnn-sync-frequency-review-required))
             (setq wnn-fjauto--blocked t))))))))

(defun wnn-fjauto--shutdown ()
  (wnn-sync-scheduler-unregister 'join)
  ;; 統合前の版から単独で読み直した場合も旧timerを残さない。
  (when (timerp wnn-fjauto--timer) (cancel-timer wnn-fjauto--timer))
  (setq wnn-fjauto--timer nil)
  (remove-hook 'kill-emacs-hook #'wnn-fjauto--exit)
  (wnn-fjauto--stop-owned))

(defun wnn-fjauto--exit ()
  (setq wnn-sync-frequency-join-auto-mode nil)
  (wnn-fjauto--shutdown))

;;;###autoload
(define-minor-mode wnn-sync-frequency-join-auto-mode
  "Opt into single-word enrollment/recovery after idle and cached authentication.
Reuses installed plan, participant, shared lock and durable lifecycle intent.
No connection, authentication or journal initialization occurs on enable."
  :global t :group 'wnn-sync-frequency-join-auto :lighter nil
  (wnn-fjauto--shutdown)
  (if (not wnn-sync-frequency-join-auto-mode)
      (setq wnn-fjauto--reason 'disabled)
    (unless (wnn-fjauto--options)
      (setq wnn-sync-frequency-join-auto-mode nil)
      (user-error "既存計画と新規語参加の間隔・待機時間を確認してください"))
    (setq wnn-fjauto--token (make-symbol "wnn-join-auto")
          wnn-fjauto--next-at 0 wnn-fjauto--blocked nil
          wnn-fjauto--config (wnn-fjauto--key) wnn-fjauto--reason 'waiting-idle)
    (condition-case failure
        (progn
          (wnn-sync-scheduler-register
           'join #'wnn-fjauto--tick wnn-fjauto--token
           'wnn-sync-frequency-join-auto-poll-seconds 'wnn-fjauto--next-at
           (lambda () wnn-fjauto--handle) 'wnn-sync-frequency-join-auto-idle-delay
           '(wnn-sync-frequency-auto-plan-file wnn-sync-frequency-join-lifecycle-file
             wnn-sync-frequency-state-file wnn-sync-word-origin-directory wnn-sync-frequency-join-directory
             wnn-sync-server-url wnn-sync-auth-user wnn-sync-source wnn-sync-ud-dictionary
             wnn-sync-receive-backend wnn-sync-outbox-directory wnn-sync-progress-file
             wnn-sync-target-lock-program wnn-sync-vocabulary-lock-file
             wnn-sync-frequency-join-auto-idle-delay wnn-sync-frequency-join-auto-interval
             wnn-sync-frequency-join-auto-poll-seconds wnn-sync-frequency-join-auto-timeout
             wnn-sync--credential))
          (add-hook 'kill-emacs-hook #'wnn-fjauto--exit))
      ((error quit)
       (setq wnn-sync-frequency-join-auto-mode nil)
       (wnn-fjauto--shutdown)
       (signal (car failure) (cdr failure))))))

(defun wnn-sync-frequency-join-auto-status ()
  "Return and optionally display bounded state; never perform file IO or RPC."
  (interactive)
  (let ((status (list :enabled (and wnn-sync-frequency-join-auto-mode t)
                      :state wnn-fjauto--reason
                      :cycle (and wnn-fjauto--handle
                                  (wnn-sync-frequency-join-lifecycle-status wnn-fjauto--handle))
                      :last-result wnn-sync-frequency-join-auto-last-result)))
    (when (called-interactively-p 'interactive)
      (with-current-buffer (get-buffer-create "*Wnn new-word participation*")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (format "新規語の頻度参加: %s\n状態: %s\nアイドル: %s秒 / 最短間隔: %s秒\n"
                          (if wnn-sync-frequency-join-auto-mode "有効" "無効")
                          wnn-fjauto--reason wnn-sync-frequency-join-auto-idle-delay
                          wnn-sync-frequency-join-auto-interval))
          (insert (format "一周期一語。未完了記録があれば再開を優先。\n結果: %S\n"
                          wnn-sync-frequency-join-auto-last-result))
          (goto-char (point-min)) (special-mode))
        (display-buffer (current-buffer))))
    status))

(provide 'wnn-sync-frequency-join-auto)
;;; wnn-sync-frequency-join-auto.el ends here
