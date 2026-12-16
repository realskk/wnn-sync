;;; install-intermittent-client.el --- Bounded idle update reservation -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
(require 'cl-lib)
(defvar wnn-mobile-update--root nil)
(defvar wnn-mobile-update--bundle nil)
(defvar wnn-mobile-update--timer nil)
(defvar wnn-mobile-update--deadline nil)
(defvar wnn-mobile-update--state nil)
(defvar wnn-mobile-update--detail nil)
(defvar wnn-mobile-update--result nil)
(defvar wnn-mobile-repair--context nil)

(defun wnn-mobile-update-status ()
  "Display this update's state, without dictionary or HTTP operations."
  (interactive)
  (with-current-buffer (get-buffer-create "*Wnn mobile update*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (format "WnnSync統合更新: %s\n\n" wnn-mobile-update--state))
      (when wnn-mobile-update--detail (insert wnn-mobile-update--detail "\n\n"))
      (when (fboundp 'wnn-mobile-repair--summary)
        (insert (format "確認結果: %S\n\n" (wnn-mobile-repair--summary))))
      (when wnn-mobile-update--result (insert (format "結果: %S\n\n" wnn-mobile-update--result)))
      (insert "waiting-idle: 30秒入力を止めると再確認します。\n")
      (insert "waiting-operation: 実行中の同期を待っています（最長30分）。\n")
      (insert "installed: 更新済み。以後は通常の共通スケジューラで動作します。\n")
      (insert "review-required: 記録を保持して停止。この表示と更新ログを報告してください。\n")
      (insert (if (bound-and-true-p wnn-mobile-async--job)
                  "compiling/loading/verifying: 入力を妨げないよう、小分けに更新中です。\n停止: M-x wnn-sync-client-update-cancel\n"
                "停止: M-x wnn-sync-client-update-cancel\n"))
      (special-mode))
    (display-buffer (current-buffer))))

(defun wnn-mobile-update--schedule ()
  ;; A temporary one-shot wait only; no additional permanent periodic timer.
  (setq wnn-mobile-update--timer (run-at-time 5 nil #'wnn-mobile-update--tick)))

(defun wnn-mobile-update--pending-owner-p ()
  (or (bound-and-true-p wnn-sync-frequency-recovery--job)
      (bound-and-true-p wnn-sync-frequency-recovery--startup-job)
      (and (bound-and-true-p wnn-fdaily--pending)
           (eq (bound-and-true-p wnn-fdaily--state) 'deferred))
      (and (boundp 'wnn-fixed-special-pilot--job)
           (plist-get wnn-fixed-special-pilot--job :paused)
           (not (process-live-p (plist-get wnn-fixed-special-pilot--job :process)))
           (not (member (plist-get wnn-fixed-special-pilot--job :status) '("running" "waiting-idle"))))))

(defun wnn-mobile-update--tick ()
  (setq wnn-mobile-update--timer nil)
  (when (memq wnn-mobile-update--state '(waiting-idle waiting-operation))
    (condition-case problem
        (let ((idle (current-idle-time)))
          (cond
           ((>= (float-time) wnn-mobile-update--deadline)
            (setq wnn-mobile-update--state 'review-required
                  wnn-mobile-update--detail "30分以内に更新条件がそろいませんでした。同期記録は変更していません。")
            (wnn-mobile-update-status))
           ((wnn-mobile-update--pending-owner-p)
            (if (fboundp 'wnn-mobile-repair--handle-pending)
                (wnn-mobile-repair--handle-pending)
              (setq wnn-mobile-update--state 'review-required
                    wnn-mobile-update--detail "未完了反映または回復予約があります。通常の更新で上書きせず停止しました。未完了記録の回復を先に行います。")
              (wnn-mobile-update-status)))
           ((or (not idle) (< (float-time idle) 30) (input-pending-p))
            (setq wnn-mobile-update--state 'waiting-idle)
            (wnn-mobile-update--schedule))
           ((wnn-ui--busy)
            (setq wnn-mobile-update--state 'waiting-operation)
            (wnn-mobile-update--schedule))
           (t
            (setq wnn-mobile-update--state 'installing)
            (unless wnn-mobile-repair--context
              (setq wnn-mobile-repair--context
                    (list :owner (bound-and-true-p wnn-fixed-special-pilot--job)
                          :key (wnn-mobile-repair--key) :recovered t
                          :wanted (mapcar (lambda (mode) (and (boundp mode) (symbol-value mode) t)) wnn-ui--modes))))
            (wnn-mobile-async-start))))
      ((error quit)
       (setq wnn-mobile-update--state 'review-required
             wnn-mobile-update--detail (error-message-string problem))
       (wnn-mobile-update-status)))))

(defun wnn-mobile-update-cancel ()
  "Cancel only the waiting update reservation; do not cancel dictionary work."
  (interactive)
  (when (eq wnn-mobile-update--state 'installing) (user-error "更新処理中です。完了を待ってください"))
  (when (timerp wnn-mobile-update--timer) (cancel-timer wnn-mobile-update--timer))
  (when (fboundp 'wnn-mobile-repair--cancel) (wnn-mobile-repair--cancel))
  (setq wnn-mobile-update--timer nil wnn-mobile-update--state 'cancelled)
  (wnn-mobile-update-status))

(defun wnn-mobile-update-start (root)
  "Reserve one verified standard update; recover retained writes before publication."
  (when (or (timerp wnn-mobile-update--timer) (memq wnn-mobile-update--state '(installing recovering)))
    (user-error "更新を予約済みです。M-x wnn-mobile-update-statusで確認してください"))
  (setq wnn-mobile-update--root (file-name-as-directory (expand-file-name root)))
  (setq wnn-mobile-update--bundle
        (file-name-as-directory (or wnn-mobile-update--bundle
                                   (expand-file-name "client/" wnn-mobile-update--root))))
  (unless (equal (file-truename wnn-mobile-update--bundle) (file-truename wnn-ui--bundle))
    (error "読み込んだ更新入口と配布物が一致しません"))
  (setq wnn-mobile-update--state 'waiting-idle wnn-mobile-update--detail nil
        wnn-mobile-update--result nil wnn-mobile-update--deadline (+ (float-time) 1800))
  (wnn-mobile-update--schedule)
  (wnn-mobile-update-status))
