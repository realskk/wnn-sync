;;; wnn-sync-setup.el --- One explicit startup entry -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-2.0-or-later
;;; Code:
(require 'wnn-sync)
(require 'wnn-sync-runtime)
(require 'wnn-sync-frequency-daily)
(require 'wnn-sync-fixed-frequency)
(defcustom wnn-sync-startup-services '(vocabulary frequency join fixed)
  "Services requested by `wnn-sync-mode'. Existing enrollment is required.
No participant, baseline or credentials are created by this option."
  :type '(set (const vocabulary) (const frequency) (const join) (const fixed) (const audit))
  :group 'wnn-sync)
(defvar wnn-sync-startup-error nil)
(defconst wnn-sync-setup--modes
  '(wnn-sync-auto-mode wnn-sync-frequency-auto-mode wnn-sync-frequency-join-auto-mode
    wnn-sync-fixed-frequency-auto-mode wnn-sync-ud-audit-auto-mode))
(defun wnn-sync-setup--stop ()
  "Stop scheduling; existing cancellation owners retain unfinished writes."
  (when (fboundp 'wnn-fdaily--retire-wait) (wnn-fdaily--retire-wait))
  (dolist (mode (reverse wnn-sync-setup--modes))
    (when (and (fboundp mode) (boundp mode) (symbol-value mode)) (funcall mode -1))))
(defun wnn-sync-setup--start ()
  "Set portable defaults and request only already-enrolled services."
  (unless (and (stringp wnn-sync-server-url) (stringp wnn-sync-auth-user)
               (stringp wnn-sync-ud-dictionary))
    (user-error "接続先・認証ユーザー・udの場所を設定してください"))
  (unless wnn-sync-source (setq wnn-sync-source (system-name)))
  (unless wnn-sync-frequency-auto-plan-file
    (setq wnn-sync-frequency-auto-plan-file (locate-user-emacs-file "wnn-sync/frequency/plan.json")))
  (unless wnn-sync-target-lock-program
    (let ((existing (locate-user-emacs-file "wnn-sync/bin/wnn-dic-lock")))
      ;; Existing lifecycle records pin the enrolled helper path. Code updates
      ;; must not silently replace that identity with a new build path.
      (setq wnn-sync-target-lock-program
            (if (file-executable-p existing) existing
              (wnn-sync-runtime-path "bin/wnn-dic-lock")))))
  (when (wnn-sync-runtime-package-p)
    ;; Check readiness before registering a background service.
    (wnn-sync-runtime-path "fixed-frequency/"))
  (wnn-sync-enable)
  (when (memq 'vocabulary wnn-sync-startup-services)
    (unless wnn-sync-auto-mode (wnn-sync-auto-mode 1)))
  (setq wnn-sync-frequency-join-at-startup (and (memq 'join wnn-sync-startup-services) t)
        wnn-sync-fixed-frequency-at-startup (and (memq 'fixed wnn-sync-startup-services) t))
  (when (memq 'frequency wnn-sync-startup-services)
    (if (file-readable-p wnn-sync-frequency-auto-plan-file)
        (unless (or wnn-fdaily--pending wnn-sync-frequency-auto-mode)
          (wnn-sync-frequency-enable))
      (setq wnn-sync-startup-error 'enrollment-required)
      (display-warning 'wnn-sync "頻度共有は未参加です。既存の参加記録を確認してください。M-x wnn-sync-setup")))
  (when (memq 'audit wnn-sync-startup-services)
    (wnn-sync-ud-audit-auto-mode 1)))
;;;###autoload
(define-minor-mode wnn-sync-mode
  "Enable configured WnnSync services with one common scheduler.
Loading the package alone does nothing. Authentication, dictionary placement
and first enrollment remain explicit. Disabling retains all local records."
  :global t :group 'wnn-sync :lighter nil
  (setq wnn-sync-startup-error nil)
  (if (not wnn-sync-mode) (progn (wnn-sync-vault--cancel) (wnn-sync-setup--stop))
    (condition-case failure
        (progn (wnn-sync-setup--start) (wnn-sync-vault--startup))
      (error
       (setq wnn-sync-mode nil wnn-sync-startup-error (car failure))
       (wnn-sync-setup--stop)
       (signal (car failure) (cdr failure))))))
;;;###autoload
(defun wnn-sync-setup ()
  "Show local setup readiness. Never build, connect, enroll or change settings."
  (interactive)
  (with-current-buffer (get-buffer-create "*WnnSync setup*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert "WnnSync 導入状況（確認のみ）\n\n")
      (insert (format "コード: %s\n状態: %s\n" wnn-sync-runtime--library
                      (locate-user-emacs-file "wnn-sync/")))
      (insert (format "C補助: %s\n"
                      (condition-case nil (wnn-sync-runtime-path "fixed-frequency/")
                        (error "未準備。M-x wnn-sync-build-helpers"))))
      (insert (format "頻度参加記録: %s\n"
                      (if (file-readable-p (or wnn-sync-frequency-auto-plan-file
                                               (locate-user-emacs-file "wnn-sync/frequency/plan.json")))
                          "あり（整合性の検証は有効化時）" "なし。コード導入とは別に参加が必要")))
      (insert "\n設定後: M-x wnn-sync-mode。認証: M-x wnn-sync-now。運用状況: M-x wnn-sync-health-status。\n")
      (special-mode))
    (display-buffer (current-buffer))))
(provide 'wnn-sync-setup)
;;; wnn-sync-setup.el ends here
