;;; wnn-sync-vault.el --- Opt-in local credential reuse -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-2.0-or-later
;;; Code:
(require 'cl-lib)
(require 'subr-x)
(defvar wnn-sync-mode)
(defvar wnn-sync--credential)
(defvar wnn-sync-server-url)
(defvar wnn-sync-auth-user)
(declare-function wnn-sync--endpoint "wnn-sync")
(declare-function wnn-sync--auto-auth-ready-p "wnn-sync")
(declare-function wnn-sync--remember-secret "wnn-sync")
(defcustom wnn-sync-vault-gpg-fingerprint nil
  "Full fingerprint of your own encryption key. Nil uses Windows DPAPI on WSL."
  :type '(choice (const nil) string) :group 'wnn-sync)
(defvar wnn-sync-vault--process nil)
(defvar wnn-sync-vault--state nil)
(defvar wnn-sync-vault--entered nil)
(defvar wnn-sync-vault--capture nil)
(declare-function wnn-sync-forget-password "wnn-sync")
(defvar wnn-sync-vault--suppressed nil)
(defconst wnn-sync-vault--powershell
  "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe")
(defun wnn-sync-vault--scope ()
  (wnn-sync--endpoint)
  (secure-hash 'sha256 (encode-coding-string
                        (concat wnn-sync-server-url "\0" wnn-sync-auth-user) 'utf-8-unix)))
(defun wnn-sync-vault--file ()
  (let ((file (expand-file-name
               (locate-user-emacs-file (concat "wnn-sync/credentials/" (wnn-sync-vault--scope) ".enc")))))
    (when (or (file-remote-p file) (file-symlink-p file)
              (file-symlink-p (directory-file-name (file-name-directory file))))
      (error "Local credential file required"))
    file))
(defun wnn-sync-vault--command (save scope)
  (cond
   (wnn-sync-vault-gpg-fingerprint
    (unless (string-match-p "\\`[[:xdigit:]]\\{40\\}\\(?:[[:xdigit:]]\\{24\\}\\)?\\'"
                            wnn-sync-vault-gpg-fingerprint)
      (user-error "GnuPGの完全な鍵指紋を指定してください"))
    (append (list (or (executable-find "gpg") (error "GnuPG required"))
                  "--no-options" "--batch" "--no-tty" "--pinentry-mode" "error"
                  "--no-auto-key-retrieve" "--output" "-")
            (if save (list "--recipient" wnn-sync-vault-gpg-fingerprint "--encrypt")
              '("--decrypt"))))
   ((file-executable-p wnn-sync-vault--powershell)
    ;; Only the scoped ID and fixed program text appear in argv.
    (list wnn-sync-vault--powershell "-NoProfile" "-NonInteractive" "-Command"
          (concat "$ErrorActionPreference='Stop'; Add-Type -AssemblyName System.Security;"
                  "$b=[Convert]::FromBase64String([Console]::ReadLine());"
                  "$e=[Text.Encoding]::ASCII.GetBytes('" scope "');"
                  "$r=[Security.Cryptography.ProtectedData]::" (if save "Protect" "Unprotect")
                  "($b,$e,[Security.Cryptography.DataProtectionScope]::CurrentUser);"
                  "[Console]::Write([Convert]::ToBase64String($r))")))
   (t nil)))
(defun wnn-sync-vault--cancel ()
  (let ((old wnn-sync-vault--process))
    (setq wnn-sync-vault--process nil)
    (when old
      (setq wnn-sync-vault--state 'cancelled)
      (when (process-live-p old) (delete-process old)))))
(defun wnn-sync-vault--publish (file bytes)
  (let ((dir (file-name-directory file)) tmp)
    (unless (file-directory-p dir)
      (make-directory dir t)
      (set-file-modes dir #o700))
    (unless (and (equal (file-attribute-user-id (file-attributes dir 'integer)) (user-uid))
                 (zerop (logand #o077 (file-modes dir))))
      (error "Private credential directory required"))
    (unwind-protect
        (let ((coding-system-for-write 'no-conversion)
              (write-region-annotate-functions nil))
          (setq tmp (make-temp-file (expand-file-name ".encrypted-" dir)))
          (set-file-modes tmp #o600)
          (write-region bytes nil tmp nil 'silent)
          (rename-file tmp file t))
      (when (and tmp (file-exists-p tmp)) (delete-file tmp)))))
(defun wnn-sync-vault--accept (scope bytes)
  (unless (and (bound-and-true-p wnn-sync-mode)
               (equal scope (wnn-sync-vault--scope))
               (not (equal scope wnn-sync-vault--suppressed))
               (not (wnn-sync--auto-auth-ready-p))
               (string-prefix-p (concat scope "\0") bytes) (> (length bytes) 65))
    (error "Credential scope changed"))
  (wnn-sync--remember-secret
   (lambda (&rest _) (decode-coding-string (substring bytes 65) 'utf-8-unix))
   (wnn-sync--endpoint) nil))
(defun wnn-sync-vault--run (save)
  (let* ((scope (wnn-sync-vault--scope)) (file (wnn-sync-vault--file))
         (command (wnn-sync-vault--command save scope))
         (windows (equal (car command) wnn-sync-vault--powershell))
         (default-directory (expand-file-name "~/"))
         (output "") timer p)
    (unless command (user-error "端末用の暗号化方式が未設定です"))
    (let ((input
           (if save
               (progn
                 (unless (wnn-sync--auto-auth-ready-p) (user-error "先に認証してください"))
                 (encode-coding-string (concat scope "\0" (cdr wnn-sync--credential)) 'utf-8-unix))
             (unless (and (file-regular-p file)
                          (< (file-attribute-size (file-attributes file)) 65536)
                          (zerop (logand #o077 (file-modes file))))
               (error "Invalid credential file"))
             (with-temp-buffer
               (set-buffer-multibyte nil)
               (insert-file-contents-literally file)
               (buffer-string)))))
      (wnn-sync-vault--cancel)
      (setq p
            (make-process
             :name "wnn-sync-vault" :buffer nil :noquery t :command command
             :connection-type 'pipe :coding 'binary :stderr (make-pipe-process :name "wnn-vault-errors" :noquery t
                                        :buffer nil :filter #'ignore :sentinel #'ignore)
             :filter (lambda (proc data)
                       (if (> (+ (length output) (length data)) 131072)
                           (delete-process proc)
                         (setq output (concat output data))))
             :sentinel
             (lambda (proc _)
               (when (memq (process-status proc) '(signal exit))
                 (when timer (cancel-timer timer))
                 (when (eq proc wnn-sync-vault--process)
                   (setq wnn-sync-vault--process nil)
                   (condition-case nil
                       (progn
                         (unless (and (eq (process-status proc) 'exit)
                                      (zerop (process-exit-status proc)) (> (length output) 0)
                                      (equal scope (wnn-sync-vault--scope))
                                      (equal file (wnn-sync-vault--file)))
                           (error "Credential unavailable"))
                         (let ((bytes (if windows (base64-decode-string output) output)))
                           (unless (< 0 (length bytes) 65536) (error "Invalid credential size"))
                           (if save
                               (progn (wnn-sync-vault--publish file bytes)
                                      (setq wnn-sync-vault--suppressed nil)
                                      (message "WnnSync: この端末に暗号化して保存しました"))
                             (wnn-sync-vault--accept scope bytes)))
                         (setq wnn-sync-vault--state (if save 'saved 'loaded)))
                     (error (setq wnn-sync-vault--state (if save 'save-failed 'locked))
                            (message "WnnSync: 認証情報の%sに失敗。M-x wnn-sync-health-status で確認してください"
                                     (if save "保存" "読出し")))))
                 (setq output "")))))
      (setq wnn-sync-vault--process p wnn-sync-vault--state (if save 'saving 'loading)
            timer (run-at-time 15 nil (lambda () (when (process-live-p p) (delete-process p)))))
      (condition-case nil
          (progn
            (process-send-string p (if windows (concat (base64-encode-string input t) "\n") input))
            (process-send-eof p))
        ((error quit)
         (wnn-sync-vault--cancel)
         (error "Credential helper unavailable")))
      nil)))
(defun wnn-sync-vault--startup ()
  (condition-case nil
      (when (and (not wnn-sync-vault--process)
                 (not (wnn-sync--auto-auth-ready-p))
                 (not (equal (wnn-sync-vault--scope) wnn-sync-vault--suppressed))
                 (file-exists-p (wnn-sync-vault--file)))
        (wnn-sync-vault--run nil))
    (error (setq wnn-sync-vault--state 'locked))))
(defun wnn-sync-vault--offer (result)
  (condition-case nil
      (when (and wnn-sync-vault--entered (eq (plist-get result :phase) 'complete)
                 (memq (plist-get result :status) '(done incomplete))
                 (eq wnn-sync-vault--entered (cdr wnn-sync--credential))
                 (wnn-sync--auto-auth-ready-p)
                 (wnn-sync-vault--command t (wnn-sync-vault--scope))
                 (yes-or-no-p (format "WnnSync %s (%s) のパスワードをこの端末に暗号化して%sか？ "
                                      wnn-sync-server-url wnn-sync-auth-user
                                      (if (file-exists-p (wnn-sync-vault--file)) "上書きします" "保存します"))))
        (wnn-sync-vault--run t))
    ((error quit) (setq wnn-sync-vault--state 'save-failed))))
;;;###autoload
(defun wnn-sync-delete-saved-password ()
  "Delete the current endpoint's encrypted local copy after confirmation."
  (interactive)
  (let ((file (wnn-sync-vault--file)))
    (when (yes-or-no-p (format "WnnSync %s (%s) の端末内の保存値を削除しますか？ "
                               wnn-sync-server-url wnn-sync-auth-user))
      (wnn-sync-forget-password)
      (when (file-exists-p file) (delete-file file))
      (setq wnn-sync-vault--state 'deleted))))
(defun wnn-sync-unlock-password ()
  "Retry reading a previously saved local password without starting a sync."
  (interactive)
  (unless (bound-and-true-p wnn-sync-mode) (user-error "WnnSyncを有効にしてください"))
  (when (wnn-sync--auto-auth-ready-p) (user-error "認証情報は取得済みです"))
  (setq wnn-sync-vault--suppressed nil)
  (wnn-sync-vault--run nil))

(provide 'wnn-sync-vault)
;;; wnn-sync-vault.el ends here
