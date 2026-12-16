;;; install.el --- Unified WnnSync update -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
(require 'cl-lib)
(require 'json)
(require 'subr-x)
(defvar wnn-ui--bundle nil)
(setq wnn-ui--bundle (file-name-directory (or load-file-name buffer-file-name)))
(defconst wnn-ui--modes '(wnn-sync-auto-mode wnn-sync-frequency-auto-mode
                         wnn-sync-frequency-join-auto-mode wnn-sync-fixed-frequency-auto-mode
                         wnn-sync-ud-audit-auto-mode))
(defconst wnn-ui--schedule '(wnn-sync--auto-next-at wnn-sync--auto-last-reason
                            wnn-fauto--next-at wnn-fauto--reason wnn-fauto--blocked
                            wnn-fjauto--next-at wnn-fjauto--reason wnn-fjauto--blocked
                            wnn-fixed-auto--next-at wnn-fixed-auto--reason wnn-fixed-auto--completed
                            wnn-fixed-auto--report wnn-ua--next-at wnn-ua--reason))
(defvar wnn-sync-fixed-frequency-at-startup)
(defvar wnn-sync-ud-audit-auto-mode nil)
(defvar wnn-sync-ud-audit-at-startup)
(defvar wnn-sync--local-operation)
(declare-function wnn-sync-fixed-frequency-enable "wnn-sync-fixed-frequency")
(defun wnn-ui--busy ()
  (or (cl-some (lambda (v) (and (boundp v) (symbol-value v)))
               '(wnn-sync--running wnn-sync--async-run wnn-sync--rpc-busy wnn-sync--local-operation
                 wnn-sync-frequency-recovery--job wnn-sync-frequency-recovery--startup-job
                 wnn-fexchange--active wnn-fjlife--active wnn-fjauto--handle wnn-fdaily--pending
                 wnn-ua--job wnn-ui-import--job))
      (and (boundp 'wnn-fixed-special-pilot--job)
           (or (plist-get wnn-fixed-special-pilot--job :paused)
               (member (plist-get wnn-fixed-special-pilot--job :status) '("running" "waiting-idle"))))
      (cl-some (lambda (b) (with-current-buffer b
                            (save-restriction (widen)
                              (text-property-not-all (point-min) (point-max) 'egg-backend nil))))
               (buffer-list))))
(defun wnn-ui--python (action)
  (with-temp-buffer
    (let ((status (call-process (or (executable-find "python3") (error "python3がありません"))
                                nil t nil "-I" "-B"
                                (expand-file-name "helpers/setup/package.py" wnn-ui--bundle)
                                "--emacs" (expand-file-name invocation-name invocation-directory)
                                "--action" action)))
      (unless (eql status 0)
        (let ((log (get-buffer-create "*Wnn unified install log*")))
          (copy-to-buffer log (point-min) (point-max)) (display-buffer log))
        (error "統合更新は停止しました。ログと退避を保持しています"))
      (string-trim (buffer-string)))))
(defun wnn-ui--reload (directory)
  (let* ((json-object-type 'alist) (json-array-type 'list)
         (record-file (expand-file-name "manifest.json" directory))
         (record (when (file-exists-p record-file) (json-read-file record-file)))
         (modules (alist-get 'modules record)))
    (unless modules
      ;; 復旧先が旧構成の場合も、依存順を新配布物と共通にする。
      (setq modules (alist-get 'modules (json-read-file (expand-file-name "manifest.json" wnn-ui--bundle)))))
    (add-to-list 'load-path directory)
    (dolist (name modules)
      (let ((file (expand-file-name (concat name ".el") directory)))
        (when (file-readable-p file) (load (file-name-sans-extension file) nil t))))))
(defun wnn-ui--restore (wanted schedule)
  ;; 起動時の自動有効化より、更新前の利用者の有効/無効を優先する。
  (let ((wnn-sync-fixed-frequency-at-startup nil) (wnn-sync-ud-audit-at-startup nil))
    (cl-mapc (lambda (mode enabled) (when (and enabled (not (eq mode 'wnn-sync-fixed-frequency-auto-mode)))
                                    (funcall mode 1))) wnn-ui--modes wanted))
  (when (nth 3 wanted)
    (let ((wnn-sync-fixed-frequency-at-startup t)) (wnn-sync-fixed-frequency-enable)))
  (dolist (entry schedule) (set (car entry) (cdr entry))))
;;;###autoload
(defun wnn-ui--install-synchronously ()
  "Update an enrolled client as one package, preserving its local records."
  (interactive)
  (when (wnn-ui--busy) (user-error "同期・変換・回復処理が終わってから再実行してください"))
  (let ((wanted (mapcar (lambda (v) (and (boundp v) (symbol-value v))) wnn-ui--modes))
        (schedule (mapcar (lambda (v) (cons v (and (boundp v) (symbol-value v)))) wnn-ui--schedule))
        (directory (expand-file-name "~/.elisp/wnn-sync/"))
        job published restored)
    (condition-case failure
        (progn
          (dolist (mode (reverse wnn-ui--modes)) (when (and (fboundp mode) (boundp mode) (symbol-value mode)) (funcall mode -1)))
          (when (wnn-ui--busy) (error "同期の停止完了を確認できません"))
          (setq job (wnn-ui--python "apply") published t)
          (wnn-ui--reload directory)
          (let ((wnn-sync--local-operation t))
            (wnn-ui--restore wanted schedule)
            (setq restored t)
            (wnn-ui--python "commit"))
          (setq published nil))
      ((error quit)
       (when (or published (file-exists-p (locate-user-emacs-file
                                         "wnn-sync/fixed-frequency/installation/unified-pending.json")))
         (setq restored nil)
         (dolist (mode (reverse wnn-ui--modes)) (when (fboundp mode) (funcall mode -1)))
         (wnn-ui--python "rollback")
         (wnn-ui--reload directory))
       (unless restored (wnn-ui--restore wanted schedule))
       (signal (car failure) (cdr failure))))
    (with-current-buffer (get-buffer-create "*Wnn unified setup*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "WnnSync統合更新: 完了\n退避・記録: %s\n\n" job))
        (insert "ud・固定辞書頻度のコードを一括更新。参加ID・学習記録・進捗は保持。\n")
        (insert "辞書RPC・HTTP・起動設定変更なし。元の自動同期設定を復帰しました。\n")
        (special-mode))
      (display-buffer (current-buffer)))
    (list :status 'installed :backup job)))
(defun wnn-ui--prepare-controls (stream report)
  "Prepare local control DBs only; do not use authentication or network IO."
  (let ((log (get-buffer-create "*Wnn web controls setup log*")))
    (with-current-buffer log (erase-buffer))
    (unless (eql 0 (call-process
                    (or (executable-find "python3") (error "python3がありません"))
                    nil log nil "-I" "-B"
                    (expand-file-name "helpers/setup/prepare-controls.py" wnn-ui--bundle)
                    "--apply" "--expected-stream" stream "--output" report))
      (display-buffer log)
      (error "Web対応の準備を停止しました。通常巡回や回復は開始していません。ログを報告してください"))))

;;;###autoload
(defun wnn-sync-prepare-web-controls (stream)
  "Update code and prepare controls in one pause, keeping the enabled modes."
  (interactive "s確認済みの配信stream ID: ")
  (unless (and (stringp stream)
               (string-match-p "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{12\\}\\'" stream))
    (user-error "確認済みの配信stream IDが必要です"))
  (when (wnn-ui--busy)
    (user-error "同期・変換・未完了の回復が終わってから同じstart.elを実行してください"))
  (let* ((wanted (mapcar (lambda (v) (and (boundp v) (symbol-value v))) wnn-ui--modes))
         (schedule (mapcar (lambda (v) (cons v (and (boundp v) (symbol-value v)))) wnn-ui--schedule))
         (base (expand-file-name "~/tmp/codex/"))
         folder report updated prepared failure restore-failure)
    (make-directory base t)
    (setq folder (make-temp-file (expand-file-name "wnn-web-controls-ready-" base) t)
          report (expand-file-name "report.json" folder))
    (set-file-modes folder #o700)
    (unwind-protect
        (condition-case problem
            (progn
              (dolist (mode (reverse wnn-ui--modes))
                (when (and (fboundp mode) (boundp mode) (symbol-value mode)) (funcall mode -1)))
              ;; The ordinary updater sees every mode disabled, so it cannot
              ;; restart a round between code publication and DB preparation.
              (wnn-ui--install-synchronously)
              (setq updated t)
              (wnn-ui--prepare-controls stream report)
              (let* ((json-object-type 'alist) (record (json-read-file report)))
                (unless (and (equal (alist-get 'status record) "ready")
                             (equal (alist-get 'stream_id record) stream)
                             (eq (alist-get 'dictionary_rpc record) json-false)
                             (eq (alist-get 'http record) json-false)
                             (eq (alist-get 'frequency_changed record) json-false))
                  (error "Web対応の完了記録が一致しません。記録を保持しました")))
              (setq prepared t))
          ((error quit) (setq failure problem)))
      (condition-case problem
          (let ((wnn-sync--local-operation t)) (wnn-ui--restore wanted schedule))
        ((error quit) (setq restore-failure problem))))
    (when restore-failure
      (error "準備=%s・更新=%s。自動同期の復帰を確認できません。記録: %s"
             prepared updated folder))
    (when failure (signal (car failure) (cdr failure)))
    (with-current-buffer (get-buffer-create "*Wnn web controls setup*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Web操作の端末準備: ready\nホスト: %s\n記録: %s\n\n" (system-name) report))
        (insert "コード更新と26辞書の制御記録の準備が完了しました。\n")
        (insert "参加ID・学習記録は保持。辞書RPC・HTTP通信・頻度変更なし。元の自動同期設定を復帰。\n")
        (insert "Webからの実操作は、3端末の準備がそろってから有効にします。\n\n")
        (insert "結果送付（WSLターミナル）:\n")
        (insert (format "scp %s skk@www.sakaki.works:/exp/home/skk/tmp/codex/wnn-web-controls-ready-incoming-20261213/%s-%s.json\n"
                        (shell-quote-argument report) (system-name) (file-name-nondirectory folder)))
        (special-mode))
      (display-buffer (current-buffer)))
    (list :status 'ready :report report :modes-restored t)))

(defun wnn-sync-install-client ()
  "Reserve a nonblocking client update, recovering retained fixed writes first."
  (interactive)
  (when (or (timerp (bound-and-true-p wnn-mobile-update--timer))
            (timerp (bound-and-true-p wnn-mobile-async--timer))
            (process-live-p (bound-and-true-p wnn-mobile-repair--process))
            (process-live-p (and (bound-and-true-p wnn-mobile-async--job)
                                 (plist-get wnn-mobile-async--job :process)))
            (memq (bound-and-true-p wnn-mobile-update--state)
                  '(installing recovering loading verifying compiling rolling-back cancelling)))
    (user-error "既に更新中です。M-x wnn-sync-client-update-statusで確認してください"))
  (when (and (eq (bound-and-true-p wnn-mobile-update--state) 'review-required)
             (or (bound-and-true-p wnn-mobile-repair--context)
                 (bound-and-true-p wnn-mobile-async--job)))
    (user-error "前回の更新が確認待ちです。M-x wnn-sync-client-update-statusで記録を確認してください"))
  (dolist (file '("install-intermittent-client.el" "recover-before-mobile-update.el" "install-mobile-client-async.el"))
    (load (expand-file-name file wnn-ui--bundle) nil t))
  (setq wnn-mobile-repair--context nil
        wnn-mobile-update--bundle wnn-ui--bundle
        wnn-mobile-async--action-program nil)
  (wnn-mobile-update-start wnn-ui--bundle)
  (list :status 'queued))

(defun wnn-sync-client-update-status ()
  "Show the retained update state."
  (interactive)
  (if (fboundp 'wnn-mobile-update-status) (wnn-mobile-update-status)
    (message "このEmacsでは更新を予約していません")))
(defun wnn-sync-client-update-cancel ()
  "Cancel the update, retaining publication and recovery journals."
  (interactive)
  (if (and (bound-and-true-p wnn-mobile-async--job)
           (not (eq (plist-get wnn-mobile-async--job :stage) 'done)))
      (wnn-mobile-async-cancel)
    (when (fboundp 'wnn-mobile-update-cancel) (wnn-mobile-update-cancel))))

(provide 'wnn-unified-client-install)
