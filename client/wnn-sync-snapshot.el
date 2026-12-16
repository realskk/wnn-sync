;;; wnn-sync-snapshot.el --- Collect saved ud for initial merge -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Development helper; loading this file does not contact any server.
(require 'cl-lib)
(require 'json)
(declare-function wnn-sync--receive-context "wnn-sync" ())
(declare-function wnn-sync--tamago-target "wnn-sync" (env))
(declare-function wnn-sync--tamago-save "wnn-sync" (env info))
;; Keep the active client's definitions/advice when collecting from live Emacs.
(unless (featurep 'wnn-sync)
  (load-file (expand-file-name "wnn-sync.el"
                              (file-name-directory (or load-file-name buffer-file-name)))))

(defun wnn-sync-snapshot--hash (file)
  "Return the SHA256 of the literal bytes of FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

(defun wnn-sync-snapshot--dtoa ()
  "Locate dtoa without invoking a shell."
  (or (executable-find "dtoa")
      (cl-find-if #'file-executable-p
                  '("/usr/local/bin/Wnn4/dtoa" "/usr/sbin/dtoa" "/usr/bin/dtoa"))
      (user-error "dtoaがありません。辞書は変更していません")))

(defun wnn-sync-snapshot--copy (source destination)
  "Copy SOURCE and verify its bytes stayed stable during the copy."
  (let ((before (wnn-sync-snapshot--hash source)))
    (copy-file source destination nil t)
    (set-file-modes destination #o600)
    (unless (and (equal before (wnn-sync-snapshot--hash destination))
                 (equal before (wnn-sync-snapshot--hash source)))
      (error "辞書が収集中に変化しました。収集をやり直してください"))
    `(("source_path" . ,source) ("file" . ,(file-name-nondirectory destination))
      ("sha256" . ,before))))

(defun wnn-sync-snapshot--collect (target body frequency save)
  "Call SAVE, copy BODY and FREQUENCY, then export only the copied body.
TARGET describes the already resolved local jserver.  FREQUENCY is nil
when the dictionary has no external frequency file.  No word changes or
synchronization occur.  The manifest is written only after all checks pass."
  (unless (member (alist-get "server_host" target nil nil #'equal)
                  '("localhost" "127.0.0.1" "::1"))
    (user-error "収集は同じホスト上のjserverだけに対応します"))
  (unless (and (file-name-absolute-p body) (file-readable-p body)
               (or (null frequency)
                   (and (file-name-absolute-p frequency) (file-readable-p frequency))))
    (user-error "辞書または頻度ファイルを通常権限で読めません"))
  (let* ((program (wnn-sync-snapshot--dtoa))
         (base (expand-file-name "~/tmp/codex/")) folder files manifest)
    (make-directory base t)
    (setq folder (make-temp-file (expand-file-name "wnn-sync-29-" base) t))
    (set-file-modes folder #o700)
    (funcall save)
    (push (wnn-sync-snapshot--copy body (expand-file-name "ud" folder)) files)
    (when frequency
      (push (wnn-sync-snapshot--copy frequency (expand-file-name "frequency" folder)) files))
    ;; The local FreeWnn implementation uses -n for no sorting and -s for
    ;; serial numbers.  Some old manual pages have these descriptions swapped.
    ;; Do not pass frequency files: dtoa would ADD their frequencies to the body.
    (let* ((coding-system-for-read 'no-conversion)
           (coding-system-for-write 'no-conversion)
           (stderr (expand-file-name "dtoa.stderr" folder))
           (output (expand-file-name "ud.euc-jp" folder)))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (unless (eql 0 (call-process program nil (list t stderr) nil
                                     "-n" "-s" (expand-file-name "ud" folder)))
          (error "dtoaに失敗しました。未完了の退避先: %s" folder))
        (when (= 0 (buffer-size)) (error "dtoaの出力が空です: %s" folder))
        (write-region (point-min) (point-max) output nil 'silent))
      (set-file-modes output #o600)
      (set-file-modes stderr #o600)
      (setq manifest
            `(("snapshot_version" . 1)
              ("created_at" . ,(format-time-string "%Y-%m-%dT%H:%M:%S%z"))
              ("host" . ,(system-name)) ("emacs_version" . ,emacs-version)
              ("target" . ,target) ("saved_before_copy" . t)
              ("files" . ,(vconcat (nreverse files)))
              ("export" . (("file" . "ud.euc-jp") ("encoding" . "EUC-JP")
                            ("sha256" . ,(wnn-sync-snapshot--hash output))
                            ("program" . ,program) ("arguments" . ["-n" "-s" "ud"])
                            ("frequency_scope" . "dictionary-body-only")))
              ("external_frequency" . ,(if frequency t :json-false))
              ("consistent_across_files" . :json-false)
              ("purpose" . "initial-merge-review-only"))))
    ;; Check the body again after export.  The live source may change after
    ;; this snapshot; the captured files, rather than live files, are the input.
    (dolist (file (append (alist-get "files" manifest nil nil #'equal) nil))
      (unless (equal (alist-get "sha256" file nil nil #'equal)
                     (wnn-sync-snapshot--hash
                      (expand-file-name (alist-get "file" file nil nil #'equal) folder)))
        (error "退避ファイルが変化しました: %s" folder)))
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file (expand-file-name "manifest.json" folder)
        (insert (json-encode manifest) "\n")))
    (set-file-modes (expand-file-name "manifest.json" folder) #o600)
    folder))

;;;###autoload
(defun wnn-sync-snapshot ()
  "Save and collect the connected local ud for step 29; do not sync."
  (interactive)
  (let* ((context (wnn-sync--receive-context))
         (env (car context)) (info (cadr context))
         (target (wnn-sync--tamago-target env))
         (folder (wnn-sync-snapshot--collect
                  target (aref info 9)
                  (when (>= (aref info 2) 0) (aref info 10))
                  (lambda () (wnn-sync--tamago-save env info)))))
    (with-current-buffer (get-buffer-create "*Wnn snapshot*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "29の収集: 完了\n日時: %s\nホスト: %s\n退避先: %s\n\n"
                        (format-time-string "%Y-%m-%d %H:%M:%S %Z") (system-name) folder))
        (insert "登録・削除・送受信・進捗の更新はしていません。\n")
        (insert "バイナリudと読み出し結果を保存しました。統合はまだ行いません。\n")
        (insert "操作記録・認証情報は収集していません。\n")
        (when (>= (aref info 2) 0)
          (insert "注意: 外部頻度は別に退避しました。表示用データへ合算していません。\n"))
        (goto-char (point-min)) (special-mode))
      (pop-to-buffer (current-buffer)))
    folder))

(provide 'wnn-sync-snapshot)
;;; wnn-sync-snapshot.el ends here
