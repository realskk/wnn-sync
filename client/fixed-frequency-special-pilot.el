;;; fixed-frequency-special-pilot.el --- One-shot special pilot -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
(require 'cl-lib)
(declare-function wnn-sync-health-record "wnn-sync-health")
(declare-function wnn-sync-health-status "wnn-sync-health")
(require 'json)
(require 'wnn-sync)
(defvar wnn-fixed-special-pilot--root nil)
(defvar wnn-fixed-special-pilot--quiet nil)
(defvar wnn-fixed-special-pilot--daily nil)
(defvar wnn-fixed-catalog-cycle-idle-delay 30)
(defvar wnn-fixed-catalog-cycle-timeout 900)
(defun wnn-fixed-special-pilot--idle-delay (job)
  (or (plist-get job :idle-delay) 30))
(defvar wnn-fixed-special-pilot--job nil)

(defun wnn-fixed-special-pilot--progress-fields (job)
  ;; 実行中の旧jobにも、先頭のconsを替えず表示・停止制御の項目を追加する。
  ;; process propertyとidle callbackは同じjob実体を参照し続ける。
  (dolist (key '(:retryable :folder :round :http-attempt :http-operation :http-stage :http-cause :local-rpc-attempt :last-rpc-phase
                 :launch-timer :stop-requested :eof-sent :restore-error :input-timer :input-paused
                 :wanted :schedule :paused :phase :retries :deadline :process :report :completed))
    (unless (plist-member job key) (nconc job (list key nil))))
  job)

(defun wnn-fixed-catalog-pilot--resume (job)
  (when (and (eq job wnn-fixed-special-pilot--job)
             (equal (plist-get job :status) "running")
             (not (plist-get job :stop-requested))
             (plist-get job :input-paused)
             (process-live-p (plist-get job :process)))
    (process-send-string (plist-get job :process) "resume\n")
    (setf (plist-get job :input-paused) nil
          (plist-get job :input-timer) nil)))

(defun wnn-fixed-catalog-pilot--input ()
  ;; 入力復帰時に一度通知し、30秒idleで再開する。周期ポーリングは追加しない。
  (let ((job wnn-fixed-special-pilot--job))
    (when (and (plist-get job :catalog)
               (equal (plist-get job :status) "running")
               (not (plist-get job :input-paused))
               (process-live-p (plist-get job :process)))
      (process-send-string (plist-get job :process) "pause\n")
      (setf (plist-get job :input-paused) t
            (plist-get job :input-timer)
            (run-with-idle-timer (wnn-fixed-special-pilot--idle-delay job) nil #'wnn-fixed-catalog-pilot--resume job)))))

(defun wnn-fixed-special-pilot--cancel-input (job)
  "Invalidate queued input and launch callbacks before requesting worker exit."
  (wnn-fixed-special-pilot--progress-fields job)
  (dolist (key '(:input-timer :launch-timer))
    (when (timerp (plist-get job key)) (cancel-timer (plist-get job key)))
    (setf (plist-get job key) nil))
  (setf (plist-get job :input-paused) nil)
  (when (eq job wnn-fixed-special-pilot--job)
    (remove-hook 'post-command-hook #'wnn-fixed-catalog-pilot--input)))

(defun wnn-fixed-special-pilot--stop-worker (job)
  "Request a safe worker exit once, retaining journals and completion ownership."
  (wnn-fixed-special-pilot--progress-fields job)
  (setf (plist-get job :status) "stopping")
  (wnn-fixed-special-pilot--cancel-input job)
  (let ((process (plist-get job :process)))
    (when (and process (process-live-p process) (not (plist-get job :eof-sent)))
      (setf (plist-get job :eof-sent) t)
      (process-send-eof process))))

(defconst wnn-fixed-special-pilot--modes
  '(wnn-sync-auto-mode wnn-sync-frequency-auto-mode wnn-sync-frequency-join-auto-mode))
(defconst wnn-fixed-special-pilot--schedule
  '(wnn-sync--auto-next-at wnn-sync--auto-last-reason wnn-fauto--next-at wnn-fauto--reason
    wnn-fauto--blocked wnn-fjauto--next-at wnn-fjauto--reason wnn-fjauto--blocked))

(defun wnn-fixed-special-pilot--json (file)
  (let ((json-object-type 'alist) (json-array-type 'list) (json-key-type 'symbol))
    (json-read-file file)))

(defvar wnn-fixed-special-pilot--activation-proof nil)
(defun wnn-fixed-special-pilot--verify-file (root entry)
  (let* ((name (symbol-name (car entry))) (path (expand-file-name name root)))
    (unless (and (not (file-symlink-p path)) (file-regular-p path)
                 (file-in-directory-p path root)
                 (equal (cdr entry) (with-temp-buffer
                                      (insert-file-contents-literally path)
                                      (secure-hash 'sha256 (current-buffer)))))
      (error "Pilot file differs: %s" name))))
(defun wnn-fixed-special-pilot--verify ()
  (let* ((root wnn-fixed-special-pilot--root)
         (file (expand-file-name "manifest.json" root))
         (digest (with-temp-buffer (insert-file-contents-literally file) (secure-hash 'sha256 (current-buffer))))
         (manifest (alist-get 'files (wnn-fixed-special-pilot--json file))))
    (unless (and root manifest) (error "Pilot manifest required"))
    ;; A private, dynamically scoped, single-use proof from the installer.
    ;; Its callback runs immediately after incrementally verifying every file.
    (if (equal wnn-fixed-special-pilot--activation-proof (list root digest))
        (setq wnn-fixed-special-pilot--activation-proof nil)
      (dolist (entry manifest) (wnn-fixed-special-pilot--verify-file root entry)))))

(defun wnn-fixed-special-pilot--busy ()
  (or (and (fboundp 'wnn-fjlife--busy) (wnn-fjlife--busy))
      (cl-some (lambda (symbol) (and (boundp symbol) (symbol-value symbol)))
               '(wnn-fjlife--active wnn-fjauto--handle wnn-fdaily--pending wnn-fauto--checking
                 wnn-fjauto--checking wnn-sync--auto-checking))
      (cl-some (lambda (buffer)
                 (with-current-buffer buffer
                   (save-restriction
                     (widen)
                     (text-property-not-all (point-min) (point-max) 'egg-backend nil))))
               (buffer-list))))

(defun wnn-fixed-special-pilot--restore (job)
  (cl-mapc (lambda (mode enabled) (when enabled (funcall mode 1)))
           wnn-fixed-special-pilot--modes (plist-get job :wanted))
  (dolist (entry (plist-get job :schedule)) (set (car entry) (cdr entry))))

(defun wnn-fixed-special-pilot--backlog (result)
  "Count only the last round per dictionary. Leave partial and old reports unknown."
  (ignore-errors
    (let ((rows (alist-get 'dictionaries result)) (pending 0) (held 0) (send 0))
      (when (and (equal (alist-get 'status result) "done") (= (length rows) 26))
        (catch 'unknown
          (dolist (row rows)
            (let* ((round (alist-get 'round (car (last (alist-get 'rounds row)))))
                   (total (alist-get 'inbox_remaining round))
                   (disabled (alist-get 'disabled_held round))
                   (out (alist-get 'send_remaining round)))
              (unless (and (natnump total) (natnump disabled) (<= disabled total) (natnump out))
                (throw 'unknown nil))
              (setq pending (+ pending (- total disabled))
                    held (+ held disabled) send (+ send out))))
          (list (cons 'pending pending) (cons 'held held) (cons 'outgoing send)))))))

(defun wnn-fixed-special-pilot-report (&optional quiet force-display)
  (interactive)
  (let ((job wnn-fixed-special-pilot--job))
    (unless job (user-error "試験はまだ開始していません"))
    (with-current-buffer (get-buffer-create "*Wnn fixed special pilot*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "固定辞書%sの頻度共有: %s\nホスト: %s\n段階: %s\n記録: %s\n\n"
                        (if (plist-get job :catalog) "26辞書" "special")
                        (plist-get job :status) (system-name) (plist-get job :phase) (plist-get job :report)))
        (insert (if (plist-get job :catalog)
                    "固定26辞書を順に共有します。入力復帰時は次の処理境界で延期します。\n"
                  "specialの26語だけを日常用の参加ID・収集基準で共有します。\n"))
        (when (plist-get job :catalog)
          (insert (format "完了辞書: %s / 26、処理中: %s\n"
                          (or (plist-get job :completed) 0) (or (plist-get job :dictionary) "準備中")))
          (insert (format "作業先: %s\n" (or (plist-get job :folder) "開始時に作成"))))
        (when (equal (plist-get job :phase) "waiting-idle")
          (insert "入力操作を検知したため待機中です。30秒アイドルになると続きから再開します。\n"))
        (when (plist-get job :round)
          (insert (format "現在の辞書の処理巡: %s\n" (plist-get job :round))))
        (when (equal (plist-get job :phase) "local-rpc-retry")
          (insert (format "ローカル接続一覧の読取再試行: 失敗%s回、最大3回 / 最終到達: %s\n"
                          (plist-get job :local-rpc-attempt) (or (plist-get job :last-rpc-phase) "接続完了前"))))
        (when (equal (plist-get job :phase) "http-retry")
          (insert (format "HTTP再試行: %s / %s / %s（失敗%s回、最大3回）\n"
                          (plist-get job :http-operation) (plist-get job :http-stage)
                          (plist-get job :http-cause) (plist-get job :http-attempt))))
        (when (plist-get job :maintenance)
          (insert (if (plist-get job :daily)
                      "通常の定期同期です。送信待ちが多い辞書はアイドル中に最大3回追加処理し、残件は次の周期へ保持します。\n"
                    "通常一巡の試験です。各辞書一回で区切り、残件は次回へ保持します。\n")))
        (insert (if (plist-get job :daily)
                    "アイドル条件を満たすと開始し、以後も既存タイマーから定期起動します。\n"
                  "入力を30秒止めると開始。繰返し用タイマーは追加しません。\n"))
        (insert "辞書・頻度の退避と要求IDを保持します。作業ディレクトリは削除しないでください。\n")
        (insert "通常の自動同期は試験中だけ停止し、安全な完了後に復帰します。\n")
        (insert "失敗した場合はこのEmacsを終了せず、表示を報告してください。\n")
        (let ((report (plist-get job :report)))
          (when (and report (file-readable-p report))
            (let* ((result (wnn-fixed-special-pilot--json report))
                   (rounds (alist-get 'rounds result)) (repeated (alist-get 'repeated result))
                   (requests (alist-get 'request_count result)))
              (when (plist-get job :catalog)
                (setq requests 0)
                (dolist (dictionary (alist-get 'dictionaries result))
                  (let ((count (alist-get 'request_count dictionary)))
                    (setq requests (and requests (integerp count) (+ requests count))))
                  (setq rounds (append rounds (alist-get 'rounds dictionary))
                        repeated (append repeated (alist-get 'repeated dictionary))))
                (when (equal (alist-get 'status result) "done")
                  (insert (format "完了: %s辞書\n" (length (alist-get 'dictionaries result))))))
              (if (equal (alist-get 'status result) "done")
                  (insert (format "\n共有した語数: %s / 累積送信記録: %s\n"
                                  (alist-get 'words result)
                                  (if (integerp requests) (format "%d件" requests) "集計保留")))
                (insert "\n途中で停止したため最終集計は未完了です。保存済みの記録は保持しています。\n"))
              (let ((failure (alist-get 'http_failure result)) (current (alist-get 'current result)))
                (when failure
                  (insert (format "HTTP停止箇所: %s / %s / %s\n"
                                  (alist-get 'operation failure) (alist-get 'phase failure) (alist-get 'cause failure))))
                (when current
                  (insert (format "保存済み進捗: %s / 処理巡%s / 初期取得位置%s\n"
                                  (alist-get 'dictionary current) (alist-get 'round current)
                                  (or (alist-get 'initial_cursor current) "この巡の受信前")))))
              (let ((failure (alist-get 'last_local_rpc_failure result)))
                (when failure
                  (insert (format "ローカル一覧の直近失敗: %s回 / 最終到達: %s\n"
                                  (alist-get 'attempt failure) (or (alist-get 'last_completed_phase failure) "接続完了前")))))
              (when (alist-get 'error result) (insert (format "停止理由: %s\n" (alist-get 'error result))))
              (when (equal (alist-get 'status result) "done")
                (insert (format "%s: %s回 / 再実行: %s回\n"
                                (if (plist-get job :maintenance) "通常処理" "初回処理")
                                (length rounds) (length repeated)))
                (when (plist-get job :maintenance)
                  (let ((counts (wnn-fixed-special-pilot--backlog result)))
                    (when counts
                      (insert (format "送信待ち: %d件 / 受信済みの反映待ち: %d件 / 使用禁止で保留: %d件\n"
                                      (alist-get 'outgoing counts) (alist-get 'pending counts) (alist-get 'held counts)))))
                  (insert (format "残件: %s\n" (if (eq t (alist-get 'cycle_complete result)) "なし" "あり（次回へ保持）")))))
              ;; incompleteは上限だけでなく、読み取り失敗による未照合も含む。
              (dolist (dictionary (alist-get 'dictionaries result))
                (let ((last-round (alist-get 'round (car (last (alist-get 'rounds dictionary))))))
                  (when (alist-get 'error last-round)
                    (insert (format "延期: %s / %s / %s（未照合を次回へ保持）\n"
                                    (alist-get 'dictionary dictionary)
                                    (alist-get 'phase last-round) (alist-get 'error last-round))))))
              (insert (format "退避/記録の作業先: %s\n"
                              (or (alist-get 'folder (alist-get 'backup result)) (plist-get job :folder))))
              (insert "\n結果送付（WSLターミナル）:\n")
              (insert (format "scp %s skk@www.sakaki.works:/exp/home/skk/tmp/codex/%s/%s-%s.json\n"
                              report (if (plist-get job :catalog) "wnn-fixed-catalog-incoming-20261208" "wnn-fixed-special-incoming-20261208")
                              (system-name) (file-name-nondirectory (directory-file-name (file-name-directory report)))))))))
      (special-mode)
      (unless (or quiet (and (not force-display) (plist-get job :quiet)
                             (not (called-interactively-p 'interactive))))
        (display-buffer (current-buffer))))
    (list :status (plist-get job :status) :report (plist-get job :report))))

(defun wnn-fixed-special-pilot--filter (process data)
  (let ((job (process-get process 'job)))
    (if (null job)
        (process-put process 'early-output (concat (process-get process 'early-output) data))
    (wnn-fixed-special-pilot--progress-fields job)
    (setf (plist-get job :pending) (concat (plist-get job :pending) data))
    (condition-case nil
        (let (newline)
          (when (> (length (plist-get job :pending)) 65536) (error "Oversized pilot output"))
          (while (setq newline (string-match "\n" (plist-get job :pending)))
            (let* ((line (substring (plist-get job :pending) 0 newline))
                   (json-object-type 'alist) (json-key-type 'symbol) (reply (json-read-from-string line)))
              (setf (plist-get job :pending) (substring (plist-get job :pending) (1+ newline)))
              (setf (plist-get job :phase) (alist-get 'phase reply))
              (when (equal (alist-get 'phase reply) "local-rpc-retry")
                (setf (plist-get job :local-rpc-attempt) (alist-get 'attempt reply)
                      (plist-get job :last-rpc-phase) (alist-get 'last_completed_phase reply)))
              (when (equal (alist-get 'phase reply) "http-retry")
                (setf (plist-get job :http-attempt) (alist-get 'attempt reply)
                      (plist-get job :http-operation) (alist-get 'operation reply)
                      (plist-get job :http-stage) (alist-get 'stage reply)
                      (plist-get job :http-cause) (alist-get 'cause reply)))
              (when (alist-get 'number reply) (setf (plist-get job :round) (alist-get 'number reply)))
              (when (alist-get 'dictionary reply) (setf (plist-get job :dictionary) (alist-get 'dictionary reply)))
              (when (alist-get 'completed reply) (setf (plist-get job :completed) (alist-get 'completed reply)))
              (when (alist-get 'folder reply) (setf (plist-get job :folder) (alist-get 'folder reply)))
              (when (alist-get 'report reply) (setf (plist-get job :report) (alist-get 'report reply))))))
      (error (setf (plist-get job :phase) "invalid-worker-output") (delete-process process)))
    ;; 表示済みバッファだけを更新する。再表示やフォーカス移動は行わない。
    (when (and (eq job wnn-fixed-special-pilot--job)
               (get-buffer "*Wnn fixed special pilot*"))
      (wnn-fixed-special-pilot-report t)))))

(defun wnn-fixed-special-pilot--health-reason (result)
  "Report a known local timeout only for the current pending dictionary."
  (or (ignore-errors
        (let* ((last (alist-get 'last_round result))
               (name (alist-get 'dictionary last))
               (app (alist-get 'application_result (alist-get 'round last))))
          (and (equal (alist-get 'error result) "Pending application retained")
               (stringp name) (equal name (alist-get 'dictionary (alist-get 'current result)))
               (equal (alist-get 'status app) "retry")
               (equal (alist-get 'phase app) "await-quiesced-save")
               (equal (alist-get 'failure_stage app) "open-or-write")
               (equal (alist-get 'error_type app) "TimeoutError")
               (equal (alist-get 'error app) "Snapshot helper deadline")
               "local-inspect-timeout")))
      (alist-get 'error_type result)))

(defun wnn-fixed-special-pilot--sentinel (process _event)
  (unless (process-live-p process)
    (let* ((job (process-get process 'job))
           (file (plist-get job :report))
           (result (and file (file-readable-p file)
                        (condition-case nil (wnn-fixed-special-pilot--json file) (error nil)))))
      (when (timerp (plist-get job :deadline)) (cancel-timer (plist-get job :deadline)))
      (wnn-fixed-special-pilot--cancel-input job)
      (setf (plist-get job :status) "failed")
      (wnn-fixed-special-pilot--progress-fields job)
      (let ((success (and (eq (process-status process) 'exit) (= (process-exit-status process) 0)
                          (equal (alist-get 'status result) "done")))
            (isolated (and (plist-get job :daily)
                           (eq (process-status process) 'exit) (= (process-exit-status process) 1)
                           (equal (alist-get 'status result) "failed")
                           (eq t (alist-get 'same_server result))
                           (equal (alist-get 'safety_scope result) "clear-target-and-terminal-local-write-journals")
                           (member (alist-get 'isolated result) '("checkpoint" "authentication"))))
            (retryable (and (eq (process-status process) 'exit) (= (process-exit-status process) 1)
                            (equal (alist-get 'status result) "failed")
                            (eq t (alist-get 'retryable result)))))
        (when (and (eq job wnn-fixed-special-pilot--job)
                   (or success retryable isolated) (eq t (alist-get 'safe_to_restore result)))
          (condition-case failure
              (progn
                (when (and isolated (equal (alist-get 'isolated result) "authentication"))
                  (wnn-sync-forget-password)
                  (setq retryable t))
                (wnn-fixed-special-pilot--restore job)
                (setf (plist-get job :paused) nil (plist-get job :retryable) retryable)
                (when success
                  (setf (plist-get job :status) "done")
                  (when (plist-get job :catalog)
                    (setf (plist-get job :completed) (length (alist-get 'dictionaries result))
                          (plist-get job :dictionary) "全完了" (plist-get job :round) nil))))
            ((error quit)
             (setf (plist-get job :phase) "restore-error"
                   (plist-get job :restore-error) (car failure))))))
      (when (eq (process-get process 'job) wnn-fixed-special-pilot--job)
        (when (and (plist-get job :daily) (plist-get job :catalog) (fboundp 'wnn-sync-health-record))
          (wnn-sync-health-record 'fixed
           (if (equal (plist-get job :status) "done") 'done 'failed) file
           (append (wnn-fixed-special-pilot--backlog result)
            (list (cons 'completed (or (plist-get job :completed) 0))
                 (cons 'words (alist-get 'words result))
                 (cons 'reason (wnn-fixed-special-pilot--health-reason result))
                 (cons 'remaining (cond ((not (equal (plist-get job :status) "done")) "unknown")
                                        ((eq t (alist-get 'cycle_complete result)) "no")
                                        ((eq json-false (alist-get 'cycle_complete result)) "yes")
                                        (t "unknown")))))))
        ;; Diagnostic rendering must not suppress completion ownership cleanup.
        (condition-case nil
            (wnn-fixed-special-pilot-report)
          ((error quit) (message "固定辞書の結果表示を更新できませんでした。停止状態と記録を保持しています")))))))

(defun wnn-fixed-special-pilot--launch-ready (job)
  (condition-case failure
      (catch 'waiting-auth
        (unless (eq job wnn-fixed-special-pilot--job) (error "Different pilot job"))
        (wnn-fixed-special-pilot--progress-fields job)
        (when (wnn-fixed-special-pilot--busy) (user-error "既存同期が実行中です。終了後にstartを再実行してください"))
        (unless (wnn-sync--auto-auth-ready-p)
          ;; Credentials can expire after eligibility and before the idle callback.
          ;; No worker or mode mutation has occurred; return to the shared scheduler.
          (if (or (plist-get job :paused) (plist-get job :process))
              (user-error "M-x wnn-sync-nowで認証してください")
            (setf (plist-get job :status) "waiting-auth"
                  (plist-get job :phase) "waiting-auth")
            (throw 'waiting-auth nil)))
        (unless (plist-get job :paused)
          (setf (plist-get job :wanted) (mapcar (lambda (mode) (and (boundp mode) (symbol-value mode) t))
                                              wnn-fixed-special-pilot--modes))
          (setf (plist-get job :schedule) (mapcar (lambda (symbol) (cons symbol (and (boundp symbol) (symbol-value symbol))))
                                                wnn-fixed-special-pilot--schedule))
          ;; Own restoration before the first mutating mode call, including quit.
          (setf (plist-get job :paused) t)
          (dolist (mode (reverse wnn-fixed-special-pilot--modes)) (when (fboundp mode) (funcall mode -1))))
        (setf (plist-get job :status) "running")
        (let ((process (make-process :name "wnn-fixed-special-pilot" :filter #'wnn-fixed-special-pilot--filter :buffer nil :stderr (get-buffer-create " *Wnn fixed pilot stderr*") :connection-type 'pipe
                                     :coding 'utf-8-unix :noquery t
                                     :command (append (list (executable-find "python3") "-I" "-B"
                                                    (expand-file-name (if (plist-get job :catalog)
                                                                          "tools/fixed-frequency-catalog-pilot.py"
                                                                        "tools/fixed-frequency-special-pilot.py")
                                                                      wnn-fixed-special-pilot--root))
                                                      (when (plist-get job :maintenance)
                                                        (if (plist-get job :daily) (list "--maintenance" "--daily")
                                                          (list "--maintenance")))))))
          (setf (plist-get job :process) process)
          (process-put process 'job job)
          (when (process-get process 'early-output)
            (wnn-fixed-special-pilot--filter process (process-get process 'early-output))
            (process-put process 'early-output nil))
          (set-process-filter process #'wnn-fixed-special-pilot--filter)
          (set-process-sentinel process #'wnn-fixed-special-pilot--sentinel)
          (setf (plist-get job :deadline) (run-at-time (if (plist-get job :maintenance) (plist-get job :timeout) (if (plist-get job :catalog) 7200 300)) nil (lambda ()
                         (when (and (eq job wnn-fixed-special-pilot--job) (process-live-p process))
                           (wnn-fixed-special-pilot--stop-worker job)))))
          (when (plist-get job :catalog) (add-hook 'post-command-hook #'wnn-fixed-catalog-pilot--input))
          ;; 認証は一度だけpipeへ渡す。argv/env/ファイルへ保存しない。
          (let ((debug-on-error nil) (debug-on-signal nil))
            (process-send-string process (concat (json-encode `((password . ,(cdr wnn-sync--credential)))) "\n")))))
    ((error quit)
     (setf (plist-get job :status) "failed" (plist-get job :phase) (format "%s" (car failure)))
     (let ((process (plist-get job :process)))
       (if (and process (process-live-p process))
           (delete-process process)
         (when (and (not process) (plist-get job :paused))
           (condition-case restore-failure
               (progn (wnn-fixed-special-pilot--restore job)
                      (setf (plist-get job :paused) nil))
             ((error quit)
              (setf (plist-get job :phase) "restore-error"
                    (plist-get job :restore-error) (car restore-failure)))))))))
  (wnn-fixed-special-pilot-report))

(defun wnn-fixed-special-pilot--launch-later (job)
  "Recheck ownership after a delayed callback; never replay missed timer ticks."
  (when (and (eq job wnn-fixed-special-pilot--job)
             (equal (plist-get job :status) "waiting-idle")
             (not (plist-get job :stop-requested)))
    (if (and (current-idle-time)
             (>= (float-time (current-idle-time)) (wnn-fixed-special-pilot--idle-delay job))
             (not (input-pending-p)))
        (wnn-fixed-special-pilot--launch job)
      (setf (plist-get job :launch-timer)
            (run-with-idle-timer (wnn-fixed-special-pilot--idle-delay job) nil
                                 #'wnn-fixed-special-pilot--launch job)))))

(defun wnn-fixed-special-pilot--launch (job)
  (when (and (eq job wnn-fixed-special-pilot--job)
             (equal (plist-get job :status) "waiting-idle")
             (not (plist-get job :stop-requested)))
    (wnn-fixed-special-pilot--progress-fields job)
    (setf (plist-get job :launch-timer) nil)
    (if (wnn-fixed-special-pilot--busy)
        (progn
          (setf (plist-get job :phase) "waiting-existing-sync"
                (plist-get job :retries) (1+ (or (plist-get job :retries) 0)))
          (if (>= (plist-get job :retries) 30)
              (progn (setf (plist-get job :status) "failed") (wnn-fixed-special-pilot-report))
            (setf (plist-get job :launch-timer)
                  (run-at-time 2 nil #'wnn-fixed-special-pilot--launch-later job))))
      (wnn-fixed-special-pilot--launch-ready job))))

(defun wnn-fixed-special-pilot-start (&optional catalog maintenance)
  (interactive)
  (when (or (member (plist-get wnn-fixed-special-pilot--job :status) '("waiting-idle" "running"))
            (let ((p (plist-get wnn-fixed-special-pilot--job :process))) (and p (process-live-p p))))
    (user-error "試験は実行中です"))
  (wnn-fixed-special-pilot--verify)
  (let* ((profile (wnn-fixed-special-pilot--json (expand-file-name (concat (system-name) "/profile.json")
           (if wnn-fixed-special-pilot--daily (locate-user-emacs-file "wnn-sync/fixed-frequency/client/")
             wnn-fixed-special-pilot--root))))
         (job (list :status "waiting-idle" :phase "ready" :report nil :process nil :pending "" :wanted nil :schedule nil :deadline nil :paused nil :retryable nil :retries 0
                    :daily wnn-fixed-special-pilot--daily :quiet wnn-fixed-special-pilot--quiet :folder nil :round nil :idle-delay (if maintenance wnn-fixed-catalog-cycle-idle-delay 30)
                    :timeout (if maintenance wnn-fixed-catalog-cycle-timeout 7200) :maintenance maintenance :catalog catalog :input-paused nil :input-timer nil :launch-timer nil :stop-requested nil :eof-sent nil :completed 0 :dictionary nil)))
    (unless (and (equal (alist-get 'server_url profile) wnn-sync-server-url)
                 (equal (alist-get 'auth_user profile) wnn-sync-auth-user)
                 (equal (alist-get 'source profile) (system-name)))
      (user-error "既存の同期接続先と一致しません"))
    (unless (wnn-sync--auto-auth-ready-p) (user-error "M-x wnn-sync-nowで認証してください"))
    (when (plist-get wnn-fixed-special-pilot--job :paused)
      (setf (plist-get job :wanted) (plist-get wnn-fixed-special-pilot--job :wanted)
            (plist-get job :schedule) (plist-get wnn-fixed-special-pilot--job :schedule)
            (plist-get job :paused) t))
    (setq wnn-fixed-special-pilot--job job)
    (setf (plist-get job :launch-timer)
          (run-with-idle-timer (wnn-fixed-special-pilot--idle-delay job) nil #'wnn-fixed-special-pilot--launch job))
    (wnn-fixed-special-pilot-report)))
(defun wnn-fixed-catalog-pilot-start ()
  (interactive)
  (wnn-fixed-special-pilot-start t))
(defalias 'wnn-fixed-catalog-pilot-report #'wnn-fixed-special-pilot-report)
(defun wnn-fixed-catalog-cycle-start ()
  "初回完了済みの26辞書を一回ずつ処理する。定期タイマーは追加しない。"
  (interactive)
  (wnn-fixed-special-pilot-start t t))
(defun wnn-fixed-catalog-cycle-report ()
  "Show the live cycle, or persistent observations after an Emacs restart."
  (interactive)
  (if wnn-fixed-special-pilot--job
      (wnn-fixed-special-pilot-report nil t)
    (require 'wnn-sync-health)
    (call-interactively #'wnn-sync-health-status)))
(provide 'fixed-frequency-special-pilot)
