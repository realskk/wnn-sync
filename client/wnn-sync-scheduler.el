;;; wnn-sync-scheduler.el --- Shared WnnSync wakeups -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Loading is inert.  One replaceable, one-shot timer serves registered tasks.
;; Work timers and network deadlines remain owned by their original engines.
;;; Code:
(require 'cl-lib)
(defvar wnn-sync-scheduler--tasks nil)
(defvar wnn-sync-scheduler--timer nil)
(defvar wnn-sync-scheduler--generation nil)
(defvar wnn-sync-scheduler--dispatching nil)
(defvar wnn-sync-scheduler--watched nil)
(defvar wnn-sync-scheduler--next-wakeup nil)
(defvar wnn-sync-scheduler--wakeups 0)

(defun wnn-sync-scheduler-registered-p (name)
  "Return non-nil when NAME owns a shared scheduler slot."
  (and (assq name wnn-sync-scheduler--tasks) t))
(defun wnn-sync-scheduler--value (symbol fallback)
  (let ((value (and symbol (boundp symbol) (symbol-value symbol))))
    (if (and (numberp value) (>= value 0)) value fallback)))
(defun wnn-sync-scheduler--deadline (task now)
  (let* ((check (plist-get task :check-at))
         (active (funcall (plist-get task :active))))
    (if (or active (plist-get task :dirty)) check
      (max check (wnn-sync-scheduler--value (plist-get task :next) now)))))
(defun wnn-sync-scheduler--cancel ()
  (when (timerp wnn-sync-scheduler--timer) (cancel-timer wnn-sync-scheduler--timer))
  (setq wnn-sync-scheduler--timer nil wnn-sync-scheduler--generation nil
        wnn-sync-scheduler--next-wakeup nil))
(defun wnn-sync-scheduler--arm ()
  (unless wnn-sync-scheduler--dispatching
    (wnn-sync-scheduler--cancel)
    (when wnn-sync-scheduler--tasks
      (let ((now (float-time)) (idle (current-idle-time)) next)
        (dolist (entry wnn-sync-scheduler--tasks)
          (let* ((task (cdr entry))
                 (deadline (wnn-sync-scheduler--deadline task now))
                 (poll (max 1 (wnn-sync-scheduler--value (plist-get task :poll) 15)))
                 (threshold (wnn-sync-scheduler--value (plist-get task :idle) 30)))
            ;; 実行期限まで眠る。入力中/実行中の再確認だけpoll間隔を使う。
            (unless (or (plist-get task :dirty) (funcall (plist-get task :active)))
              (setq deadline (max deadline (+ now (if idle (max 0 (- threshold (float-time idle))) poll)))))
            (setq next (if next (min next deadline) deadline))))
        (setq wnn-sync-scheduler--next-wakeup next
              wnn-sync-scheduler--generation (make-symbol "wnn-scheduler")
              wnn-sync-scheduler--timer
              (run-at-time (max 0.01 (- next now)) nil #'wnn-sync-scheduler--dispatch
                           wnn-sync-scheduler--generation))))))
(defun wnn-sync-scheduler--watch (symbol _value operation _where)
  ;; Watchers only invalidate eligibility; never do IO or run a task on setq.
  (when (memq operation '(set let unlet makunbound))
    (let ((now (float-time)))
      (dolist (entry wnn-sync-scheduler--tasks)
        (let ((task (cdr entry)))
          (when (memq symbol (plist-get task :variables))
            (setf (plist-get task :dirty) t
                  (plist-get task :check-at)
                  (+ now (max 1 (wnn-sync-scheduler--value (plist-get task :poll) 15))))))))
    (wnn-sync-scheduler--arm)))
(defun wnn-sync-scheduler--watchers ()
  (let (wanted)
    (dolist (entry wnn-sync-scheduler--tasks)
      (dolist (variable (plist-get (cdr entry) :variables)) (cl-pushnew variable wanted)))
    (dolist (variable wnn-sync-scheduler--watched)
      (unless (memq variable wanted) (remove-variable-watcher variable #'wnn-sync-scheduler--watch)))
    (dolist (variable wanted)
      (unless (memq variable wnn-sync-scheduler--watched)
        (add-variable-watcher variable #'wnn-sync-scheduler--watch)))
    (setq wnn-sync-scheduler--watched wanted)))
(defun wnn-sync-scheduler-register (name callback token poll next active idle variables)
  "Register NAME without invoking CALLBACK.  Replace old ownership atomically.
POLL/NEXT/IDLE are option/state symbols. ACTIVE is a cheap predicate.
VARIABLES invalidate an otherwise sleeping task when its settings change."
  (wnn-sync-scheduler-unregister name)
  (let ((task (list :callback callback :token token :poll poll :next next :active active
                    :idle idle :variables variables :dirty t
                    :check-at (+ (float-time) (max 1 (wnn-sync-scheduler--value poll 15))))))
    (setq wnn-sync-scheduler--tasks (append wnn-sync-scheduler--tasks (list (cons name task)))))
  (condition-case failure
      (progn (wnn-sync-scheduler--watchers) (wnn-sync-scheduler--arm))
    ((error quit)
     (setq wnn-sync-scheduler--tasks (assq-delete-all name wnn-sync-scheduler--tasks))
     (wnn-sync-scheduler--watchers)
     (condition-case nil (wnn-sync-scheduler--arm) ((error quit) nil))
     (signal (car failure) (cdr failure)))))
(defun wnn-sync-scheduler-unregister (name)
  "Retire NAME, including already queued callbacks, without stopping other tasks."
  (setq wnn-sync-scheduler--tasks (assq-delete-all name wnn-sync-scheduler--tasks))
  (wnn-sync-scheduler--watchers)
  (wnn-sync-scheduler--arm))
(defun wnn-sync-scheduler--dispatch (generation)
  (when (and generation (eq generation wnn-sync-scheduler--generation)
             (not wnn-sync-scheduler--dispatching))
    (setq wnn-sync-scheduler--timer nil wnn-sync-scheduler--generation nil
        wnn-sync-scheduler--next-wakeup nil)
    (cl-incf wnn-sync-scheduler--wakeups)
    (unwind-protect
        (let ((wnn-sync-scheduler--dispatching t))
          (dolist (entry (copy-sequence wnn-sync-scheduler--tasks))
            (let ((task (cdr entry)) (now (float-time)))
              (when (and (eq task (cdr (assq (car entry) wnn-sync-scheduler--tasks)))
                         (<= (wnn-sync-scheduler--deadline task now) now))
                (setf (plist-get task :dirty) nil
                      (plist-get task :check-at)
                      (+ now (max 1 (wnn-sync-scheduler--value (plist-get task :poll) 15))))
                (condition-case failure
                    (funcall (plist-get task :callback) (plist-get task :token))
                  ((error quit)
                   ;; 他機能の起動を失わず、内容を含まないエラー種別だけを通知。
                   (message "WnnSync scheduler %s: %s" (car entry) (car failure))))))))
      (wnn-sync-scheduler--arm))))
;;;###autoload
(defun wnn-sync-scheduler-status ()
  "Report scheduler ownership without RPC, files or credential access."
  (interactive)
  (let ((result (list :timers (if (timerp wnn-sync-scheduler--timer) 1 0)
                      :tasks (mapcar #'car wnn-sync-scheduler--tasks)
                      :wakeups wnn-sync-scheduler--wakeups
                      :next-wakeup wnn-sync-scheduler--next-wakeup)))
    (when (called-interactively-p 'interactive)
      (with-current-buffer (get-buffer-create "*Wnn scheduler*")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (format "WnnSync共通スケジューラ\n待機用タイマー: %s本\n登録: %s\n起動回数: %s\n次の確認: %s\n"
                          (plist-get result :timers) (plist-get result :tasks)
                          (plist-get result :wakeups)
                          (if wnn-sync-scheduler--next-wakeup
                              (format-time-string "%Y-%m-%d %H:%M:%S %Z" wnn-sync-scheduler--next-wakeup)
                            "なし")))
          (insert "\n実行中の非同期処理やHTTP期限の一時タイマーは別です。\n")
          (special-mode))
        (display-buffer (current-buffer))))
    result))
(provide 'wnn-sync-scheduler)
;;; wnn-sync-scheduler.el ends here
