;;; wnn-sync-build.el --- Build local native helpers -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
(defconst wnn-sync-build--directory (file-name-directory (or load-file-name buffer-file-name)))
(defvar wnn-sync-build--process nil)
;;;###autoload
(defun wnn-sync-build-helpers ()
  "Build C helpers asynchronously before enabling synchronization.
No dictionary operations, authentication, HTTP, sudo or participant creation."
  (interactive)
  (when (and wnn-sync-build--process (process-live-p wnn-sync-build--process))
    (user-error "補助プログラムをビルド中です"))
  (when (catch 'active
          (dolist (mode '(wnn-sync-auto-mode wnn-sync-frequency-auto-mode
                         wnn-sync-frequency-join-auto-mode wnn-sync-fixed-frequency-auto-mode
                         wnn-sync-ud-audit-auto-mode))
            (when (and (boundp mode) (symbol-value mode)) (throw 'active t))))
    (user-error "ビルド前に自動同期を停止してください"))
  (let ((python (executable-find "python3"))
        (buffer (get-buffer-create "*WnnSync helper build*")))
    (unless python (user-error "python3が必要です"))
    (with-current-buffer buffer (let ((inhibit-read-only t)) (erase-buffer))
                         (setq buffer-read-only nil))
    (setq wnn-sync-build--process
          (make-process :name "wnn-sync-build" :buffer buffer :connection-type 'pipe
                        :command (list python "-I" "-B" (expand-file-name "build-helpers.py" wnn-sync-build--directory)
                                  "--data-directory" (expand-file-name (locate-user-emacs-file "wnn-sync/"))
                                  "--platform" system-configuration)
                        :sentinel
                        (lambda (process _event)
                          (when (memq (process-status process) '(exit signal))
                            (with-current-buffer (process-buffer process)
                              (let ((inhibit-read-only t))
                                (goto-char (point-max))
                                (insert (format "\nBuild exit: %s\n" (process-exit-status process)))))
                            (display-buffer (process-buffer process))))))
    (display-buffer buffer)))
(provide 'wnn-sync-build)
