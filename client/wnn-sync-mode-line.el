;;; wnn-sync-mode-line.el --- One indicator for all automatic sync -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;;; Code:
(defvar wnn-sync-mode-line--visible t)
(defun wnn-sync-mode-line--text ()
  "Show a warning even when a failure stopped every automatic mode."
  (cond
   ((memq (bound-and-true-p wnn-sync-frequency-recovery--state)
          '(waiting-idle other-operation waiting-connection waiting-retry running)) " WnnSync~")
   ((or (eq (bound-and-true-p wnn-fdaily--state) 'deferred)
        (eq (bound-and-true-p wnn-fauto--reason) 'authentication-required)
        (eq (bound-and-true-p wnn-fixed-auto--reason) 'authentication-required)
        (bound-and-true-p wnn-fdaily--last-error)
        (bound-and-true-p wnn-fauto--blocked)
        (bound-and-true-p wnn-fjauto--blocked)
        (let ((job (bound-and-true-p wnn-fixed-special-pilot--job)))
          (and (plist-get job :paused)
               (not (member (plist-get job :status) '("running" "waiting-idle" "stopping")))))
        (eq (bound-and-true-p wnn-fixed-auto--reason) 'review-required)
        (eq (bound-and-true-p wnn-sync-frequency-recovery--state) 'review-required)) " WnnSync!")
   ((or (bound-and-true-p wnn-sync-auto-mode)
        (bound-and-true-p wnn-sync-frequency-auto-mode)
        (bound-and-true-p wnn-sync-frequency-join-auto-mode)
        (bound-and-true-p wnn-sync-fixed-frequency-auto-mode)) " WnnSync")))
;; Remove legacy entries too, for sessions updated without restarting Emacs.
(dolist (name '(wnn-sync-auto-mode wnn-sync-frequency-auto-mode
               wnn-sync-frequency-join-auto-mode wnn-sync-mode-line--visible))
  (setq minor-mode-alist (assq-delete-all name minor-mode-alist)))
(push '(wnn-sync-mode-line--visible (:eval (wnn-sync-mode-line--text))) minor-mode-alist)
(force-mode-line-update t)
(provide 'wnn-sync-mode-line)
