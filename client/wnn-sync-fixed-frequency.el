;;; wnn-sync-fixed-frequency.el --- Installed fixed frequency startup -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
(require 'wnn-sync-frequency-auto)
(defgroup wnn-sync-fixed-frequency nil "Fixed dictionary frequency sharing." :group 'wnn-sync)
(defcustom wnn-sync-fixed-frequency-at-startup t
  "Enable installed fixed-frequency sharing after ud-frequency scheduling starts."
  :type 'boolean :group 'wnn-sync-fixed-frequency)
(defconst wnn-fixed-frequency--library-directory
  (file-name-directory (or load-file-name buffer-file-name)))
(defconst wnn-fixed-frequency--release-directory "fixed-frequency/runtime/")
(declare-function wnn-sync-fixed-frequency-auto-mode "fixed-frequency-auto-trial")
(defvar wnn-fixed-auto--enabled)
(defvar wnn-fixed-special-pilot--job)
(defvar wnn-fixed-special-pilot--root)
(defvar wnn-fixed-special-pilot--daily)
(defvar wnn-fixed-frequency--pending nil)

(defun wnn-fixed-frequency--activate (&rest _)
  "Wait for the existing ud scheduler; loading never connects or requests secrets."
  (when (and wnn-fixed-frequency--pending wnn-sync-frequency-auto-mode
             (wnn-sync-scheduler-registered-p 'frequency))
    (setq wnn-fixed-frequency--pending nil)
    (advice-remove 'wnn-sync-frequency-auto-mode #'wnn-fixed-frequency--activate)
    (unless (and (boundp 'wnn-fixed-auto--enabled) wnn-fixed-auto--enabled)
      (wnn-sync-fixed-frequency-auto-mode 1))))

;;;###autoload
(defun wnn-sync-fixed-frequency-enable ()
  "Load the installed runtime and enable sharing when its ud scheduler is ready."
  (interactive)
  (when wnn-sync-fixed-frequency-at-startup
    (unless (and (boundp 'wnn-fixed-auto--enabled) wnn-fixed-auto--enabled)
      (when (and (boundp 'wnn-fixed-special-pilot--job)
                 (or (member (plist-get wnn-fixed-special-pilot--job :status) '("running" "waiting-idle"))
                     (plist-get wnn-fixed-special-pilot--job :paused)))
        (user-error "前の固定辞書処理を終了・回復してから通常起動してください"))
      (let* ((unified (expand-file-name "helpers/fixed-frequency/" wnn-fixed-frequency--library-directory))
             (root (if (file-directory-p unified) unified
                     (expand-file-name wnn-fixed-frequency--release-directory wnn-fixed-frequency--library-directory)))
             (lisp (if (file-directory-p unified) wnn-fixed-frequency--library-directory
                     (expand-file-name "tools/" root))))
        (load (expand-file-name "fixed-frequency-special-pilot" lisp) nil t)
        (load (expand-file-name "fixed-frequency-auto-trial" lisp) nil t)
        (setq wnn-fixed-special-pilot--root root wnn-fixed-special-pilot--daily t))
      (setq wnn-fixed-frequency--pending t)
      (advice-add 'wnn-sync-frequency-auto-mode :after #'wnn-fixed-frequency--activate)
      (wnn-fixed-frequency--activate))))
(provide 'wnn-sync-fixed-frequency)
