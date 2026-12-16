;;; wnn-sync-vocabulary-lock.el --- Opt-in ud writer coordination -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Loading this module changes no advice, settings, connection or files.
;;; Code:
(require 'wnn-sync)
(require 'wnn-sync-target-lock)
(defgroup wnn-sync-vocabulary-lock nil
  "Coordinate the sync client's ud writers with frequency application."
  :group 'wnn-sync)
(defcustom wnn-sync-vocabulary-lock-file nil
  "Precreated local target lock shared with the frequency writer and Web API.
Nil is not a fallback: explicit enable requires an absolute configured path."
  :type '(choice (const nil) file) :group 'wnn-sync-vocabulary-lock)
(defvar wnn-sync-vocabulary-lock--guard nil)
(defvar wnn-sync-vocabulary-lock--held-file nil)
(defconst wnn-sync-vocabulary-lock--units
  '(wnn-sync--tamago-register wnn-sync-recover-local-operation
    wnn-sync--progress-run-one))
(defconst wnn-sync-vocabulary-lock--mutations
  '(wnnrpc-add-word wnnrpc-delete-word wnnrpc-write-file))

(defun wnn-sync-vocabulary-lock--check ()
  "Require a live helper and no unresolved frequency transaction."
  (funcall wnn-sync-vocabulary-lock--guard)
  (when (funcall wnn-sync-vocabulary-lock--guard 'status)
    (signal 'wnn-sync-target-lock-recovery-required nil)))

(defun wnn-sync-vocabulary-lock--unit (original &rest arguments)
  "Hold the configured target before the unit's existing private journal lock.
Registration includes its local dictionary/POS menus, but never its HTTP send.
Contention returns immediately; no retry, lock stealing or pending reset."
  (let ((wnn-sync--local-operation t) (wnn-sync--rpc-busy t))
    (if wnn-sync-vocabulary-lock--guard
        (progn
          (unless (equal wnn-sync-vocabulary-lock--held-file
                         wnn-sync-vocabulary-lock-file)
            (signal 'wnn-sync-target-lock-error '("Nested target changed")))
          (wnn-sync-vocabulary-lock--check)
          (prog1 (apply original arguments) (wnn-sync-vocabulary-lock--check)))
      (wnn-sync-target-lock-call
       wnn-sync-vocabulary-lock-file
       (lambda (guard)
         (let ((wnn-sync-vocabulary-lock--guard guard)
               (wnn-sync-vocabulary-lock--held-file wnn-sync-vocabulary-lock-file))
           (wnn-sync-vocabulary-lock--check)
           (prog1 (apply original arguments) (wnn-sync-vocabulary-lock--check))))))))

(defun wnn-sync-vocabulary-lock--mutation (original &rest arguments)
  "Check the helper immediately around RPCs within a guarded vocabulary unit.
Other Tamago callers, including ordinary conversion, are outside this scope."
  (if (not wnn-sync-vocabulary-lock--guard)
      (apply original arguments)
    (wnn-sync-vocabulary-lock--check)
    (prog1 (apply original arguments) (wnn-sync-vocabulary-lock--check))))

(defun wnn-sync-vocabulary-lock-enable ()
  "Explicitly guard this sync client's local registration, recovery and receive.
Configure the matching Web writers separately before frequency writes.
This does not guard direct C commands or arbitrary Tamago registration calls."
  (interactive)
  (unless (and (stringp wnn-sync-vocabulary-lock-file)
               (file-name-absolute-p wnn-sync-vocabulary-lock-file)
               (not (file-remote-p wnn-sync-vocabulary-lock-file)))
    (user-error "共有ロックの絶対パスを設定してください"))
  (when (or wnn-sync--async-run wnn-sync--running wnn-sync--local-operation
            wnn-sync--rpc-busy)
    (user-error "登録・同期・Wnn通信が終わってから有効化してください"))
  (dolist (function (append wnn-sync-vocabulary-lock--units
                            wnn-sync-vocabulary-lock--mutations))
    (unless (fboundp function) (error "Missing writer function: %s" function)))
  ;; Probe the actual helper/path/gate before changing any advice.
  (wnn-sync-vocabulary-lock--unit (lambda () t))
  (wnn-sync-vocabulary-lock-install-guards))

(defun wnn-sync-vocabulary-lock-install-guards ()
  "Guard existing writers while an unresolved frequency gate blocks startup.
This installs only advice, never acquires or clears a gate."
  (dolist (function (append wnn-sync-vocabulary-lock--units wnn-sync-vocabulary-lock--mutations))
    (unless (fboundp function) (error "Missing writer function: %s" function)))
  (dolist (function wnn-sync-vocabulary-lock--units)
    (unless (advice-member-p #'wnn-sync-vocabulary-lock--unit function)
      (advice-add function :around #'wnn-sync-vocabulary-lock--unit)))
  (dolist (function wnn-sync-vocabulary-lock--mutations)
    (unless (advice-member-p #'wnn-sync-vocabulary-lock--mutation function)
      (advice-add function :around #'wnn-sync-vocabulary-lock--mutation)))
  t)
(provide 'wnn-sync-vocabulary-lock)
;;; wnn-sync-vocabulary-lock.el ends here
