;;; wnn-sync-ud-import.el --- Confirmed import of existing ud words -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Loading does not start requests, timers, recovery or dictionary operations.
;;; Code:
(require 'wnn-sync-ud-audit)
(require 'wnn-sync-vocabulary-lock)

(defvar wnn-ui-import--directory nil "Private test directory override.")
(defvar wnn-ui-import--job nil)
(defvar wnn-ui-import--token nil)
(defvar wnn-ui-import--next-at 0)
(defvar wnn-ui-import--poll 2)
(defvar wnn-ui-import--idle 30)
(defvar wnn-ui-import--result nil)
(defvar wnn-ui-import--last-stage nil)
(define-error 'wnn-sync-ud-import-auth-required "Authenticate with wnn-sync-now before import")
(define-error 'wnn-sync-ud-import-receive-required "Receive shared vocabulary before import")
(declare-function wnnrpc-hinshi-number "egg/wnnrpc" (proc name))

(defun wnn-ui-import--file (&optional create)
  (let ((root (file-name-as-directory
               (expand-file-name (or wnn-ui-import--directory
                                     (locate-user-emacs-file "wnn-sync/ud-audit/imports/"))))))
    (when (file-remote-p root) (error "Import journal must be local"))
    (when (and create (not (file-directory-p root)))
      (make-directory root t) (set-file-modes root #o700))
    (when (file-exists-p root) (wnn-ua--private (directory-file-name root) t))
    (expand-file-name "active.json" root)))

(defun wnn-ui-import--validate (journal)
  (wnn-sync--object journal '("version" "identity" "phase" "expected_operation_id" "serial" "record"))
  (let* ((record (wnn-ua--get "record" journal)) (identity (wnn-ua--get "identity" journal))
         (phase (wnn-ua--get "phase" journal)) (serial (wnn-ua--get "serial" journal))
         (version (wnn-ua--get "outbox_version" record)))
    (wnn-sync--object identity '("source" "server_url" "auth_user" "dictionary_path" "backend" "local_target"))
    (dolist (key '("source" "server_url" "auth_user" "dictionary_path" "backend"))
      (wnn-sync--text (wnn-ua--get key identity) key 4096))
    (wnn-sync--validate-local-target (wnn-ua--get "local_target" identity))
    (wnn-sync--validate-record record)
    (unless (and (eql 1 (wnn-ua--get "version" journal))
                 (eq :null (wnn-ua--get "expected_operation_id" journal))
                 (integerp serial) (>= serial 0)
                 (member phase '("prepared" "saved" "accepted" "published" "conflict"))
                 (eql version (if (member phase '("accepted" "published")) 3 2))
                 (equal "saved" (wnn-ua--get "local_state" record))
                 (equal "add" (wnn-ua--get "operation" (wnn-ua--get "change" record)))
                 (equal (wnn-ua--get "source" identity)
                        (wnn-ua--get "source" (wnn-ua--get "change" record)))
                 (equal (wnn-ua--get "dictionary_path" identity)
                        (wnn-ua--get "dictionary_path" (wnn-ua--get "local_target" record)))
                 (equal (wnn-ua--get "local_target" identity) (wnn-ua--get "local_target" record))
                 (or (= version 2)
                     (equal (wnn-ua--get "server_url" identity)
                            (wnn-ua--get "server_url" (wnn-ua--get "server_receipt" record)))))
      (error "Invalid ud import journal")))
  journal)

(defun wnn-ui-import--decode (file)
  (let* ((journal (wnn-ua--read file wnn-sync--max-record-bytes))
         (record (wnn-ua--get "record" journal)) (receipt (wnn-ua--get "server_receipt" record)))
    ;; Core version-3 receipts use Lisp nil for their two nullable fields.
    (when (equal "pending" (wnn-ua--get "status" receipt))
      (dolist (key '("application_operation_id" "application_operation"))
        (when (eq :null (wnn-ua--get key receipt))
          (setf (alist-get key receipt nil nil #'equal) nil))))
    (wnn-ui-import--validate journal)))

(defun wnn-ui-import--encode (journal)
  (let* ((encoded (copy-tree journal))
         (receipt (wnn-ua--get "server_receipt" (wnn-ua--get "record" encoded))))
    (when (equal "pending" (wnn-ua--get "status" receipt))
      (dolist (key '("application_operation_id" "application_operation"))
        (setf (alist-get key receipt nil nil #'equal) :null)))
    encoded))

(defun wnn-ui-import--read ()
  (let ((file (wnn-ui-import--file)))
    (when (or (file-exists-p file) (file-symlink-p file))
      (wnn-ui-import--decode file))))

(defun wnn-sync-ud-import-pending-words (&optional excluded-id)
  "Return this identity's pending import word, excluding EXCLUDED-ID if given.
Read only one bounded journal; do not resume work or scan old archives."
  (let* ((journal (wnn-ui-import--read)) (record (wnn-ua--get "record" journal))
         (change (wnn-ua--get "change" record)))
    (when (and journal (equal (wnn-ua--identity) (wnn-ua--get "identity" journal))
               (member (wnn-ua--get "phase" journal) '("prepared" "saved" "accepted"))
               (not (equal excluded-id (wnn-ua--get "operation_id" change))))
      (list (wnn-ua--get "word" change)))))

(defun wnn-ui-import--write (journal previous)
  "Replace only the journal PREVIOUS that this step actually examined."
  (wnn-ui-import--validate journal)
  (let ((file (wnn-ui-import--file t)) (create-lockfiles t) acquired)
    (when (file-locked-p file) (error "Import journal is in use"))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'ask-user-about-lock)
                     (lambda (&rest _) (error "Import journal is in use"))))
            (lock-file file))
          (setq acquired (eq t (file-locked-p file)))
          (unless acquired (error "Import journal lock not acquired"))
          (unless (equal previous (wnn-ui-import--read)) (error "Import journal changed"))
          (wnn-ua--write file (wnn-ui-import--encode journal)))
      (when acquired (unlock-file file)))))

(defun wnn-ui-import--phase (journal phase &optional record)
  (let ((updated (copy-tree journal)))
    (setf (alist-get "phase" updated nil nil #'equal) phase)
    (when record (setf (alist-get "record" updated nil nil #'equal) record))
    (wnn-ui-import--write updated journal)
    updated))

(defun wnn-ui-import--identity (journal)
  (unless (equal (wnn-ua--identity) (wnn-ua--get "identity" journal))
    (error "Import settings or local connection changed"))
  (wnn-sync--endpoint))

(defun wnn-ui-import--unshared (journal)
  "Check local pending work and effective history; never guess an absent entry."
  (let* ((record (wnn-ua--get "record" journal)) (word (wnn-ua--get "word" (wnn-ua--get "change" record)))
         (options (plist-get (wnn-ua--context
                              (wnn-ua--get "local_target" record)
                              (wnn-ua--get "operation_id" (wnn-ua--get "change" record))) :options)))
    (when (or (cl-find word (wnn-ua--get "latest_operations" options)
                       :key (lambda (item) (wnn-ua--get "word" item)) :test #'equal)
              (cl-find word (wnn-ua--get "pending_words" options) :test #'equal)
              (cl-some (lambda (item) (equal word (wnn-ua--get "word" (wnn-ua--get "change" item))))
                       (wnn-sync-outbox-records)))
      (error "Word already has history or a local operation; audit again"))
    options))

(defun wnn-ui-import--local (journal save)
  "Verify the original entry, optionally SAVE; never add, delete or set learning."
  (wnn-ui-import--identity journal)
  (unless (and (stringp wnn-sync-vocabulary-lock-file)
               (file-name-absolute-p wnn-sync-vocabulary-lock-file))
    (error "Configured shared vocabulary lock required"))
  (wnn-sync-vocabulary-lock--unit
   (lambda ()
     (let* ((record (wnn-ua--get "record" journal))
            (context (wnn-sync--recovery-context record wnn-sync-receive-backend))
            (env (car context)) (info (cadr context))
            (word (wnn-ua--get "word" (wnn-ua--get "change" record)))
            (hinshi (wnnrpc-hinshi-number (aref env 0) (wnn-ua--get "part_of_speech" word))))
       (unless (and (integerp hinshi) (>= hinshi 0)) (error "Unknown part of speech"))
       (cl-labels ((entry ()
                     (let ((matches (wnn-sync--tamago-matches
                                     env (aref info 0) (wnn-ua--get "reading" word)
                                     (wnn-ua--get "surface" word) hinshi)))
                       (unless (and (= 1 (length matches))
                                    (eql (aref (car matches) 1) (wnn-ua--get "serial" journal))
                                    (integerp (aref (car matches) 3)) (>= (aref (car matches) 3) 0))
                         (error "Existing local word changed, duplicated or disabled"))
                       (copy-sequence (car matches)))))
         (let ((before (entry)))
           (when save
             (wnn-sync--tamago-save env info)
             (unless (equal before (entry)) (error "Local word changed during save")))))))))

(defun wnn-ui-import--publish (journal)
  "Only an accepted, durable receipt can become an ordinary outbox record."
  (wnn-ui-import--identity journal)
  (unless (equal "accepted" (wnn-ua--get "phase" journal)) (error "Import is not accepted"))
  (let* ((record (wnn-ua--get "record" journal))
         (id (wnn-ua--get "operation_id" (wnn-ua--get "change" record)))
         (file (expand-file-name (concat id ".json") (wnn-sync--directory))))
    (if (or (file-exists-p file) (file-symlink-p file))
        (let ((existing (wnn-sync--read-record file)))
          (unless (and (eql 3 (wnn-ua--get "outbox_version" existing))
                       (equal "saved" (wnn-ua--get "local_state" existing))
                       (equal (wnn-ua--get "change" record) (wnn-ua--get "change" existing))
                       (equal (wnn-ua--get "local_target" record) (wnn-ua--get "local_target" existing))
                       (equal (wnn-ua--get "server_url" (wnn-ua--get "identity" journal))
                              (wnn-ua--get "server_url" (wnn-ua--get "server_receipt" existing))))
            (error "Import outbox operation differs")))
      (wnn-sync--write-new record))
    (wnn-ui-import--phase journal "published")))

(defun wnn-ui-import--finish (job result)
  (when (eq job wnn-ui-import--job)
    (setq wnn-ui-import--job nil wnn-ui-import--result result
          wnn-ui-import--last-stage (plist-get job :phase))
    (when (eq wnn-sync--running job) (setq wnn-sync--running nil))
    (wnn-sync-scheduler-unregister 'ud-import)
    (when (plist-get job :request) (wnn-sync--request-cancel (plist-get job :request)))
    (message "ud語彙の取込み: %s。記録: %s" result (wnn-ui-import--file))))

(defun wnn-ui-import--current-p (job)
  (and (eq job wnn-ui-import--job) (eq job wnn-sync--running)
       (< (float-time) (plist-get job :deadline))
       (equal (wnn-ua--identity) (plist-get job :identity))))

(defun wnn-ui-import--failure-result (failure)
  "Describe actionable conditions without exposing raw transport errors."
  (pcase (car failure)
    ('wnn-sync-ud-import-auth-required 'authentication-required)
    ('wnn-sync-ud-import-receive-required 'receive-required)
    (_ 'retained)))

(defun wnn-ui-import--conflict-p (buffer)
  "Accept only the explicit precondition conflict, not an arbitrary HTTP 409."
  (with-current-buffer buffer
    (goto-char (point-min))
    (when (and (looking-at "HTTP/[0-9.]+ 409\\(?: \\|$\\)")
               (< (buffer-size) wnn-sync--max-record-bytes)
               (re-search-forward "\r?\n\r?\n" nil t))
      (let ((start (point)) (case-fold-search t))
        (save-excursion
          (goto-char (point-min))
          (unless (re-search-forward "^Content-Type:[ \t]*application/json\\(?:[; \t\r]\\|$\\)" start t)
            (error "Expected conflict JSON")))
        (let* ((json-object-type 'alist) (json-key-type 'string) (json-false :false)
               (body (json-read)))
          (skip-chars-forward " \t\r\n")
          (unless (eobp) (error "Trailing conflict JSON"))
          (wnn-sync--object body '("error" "persisted" "applied"))
          (and (equal "import_precondition_changed" (wnn-ua--get "error" body))
               (eq :false (wnn-ua--get "persisted" body))
               (eq :false (wnn-ua--get "applied" body))))))))

(defun wnn-ui-import--http-result (job kind after status buffer)
  (when (eq job wnn-ui-import--job)
    (condition-case failure
        (progn
          (unless (wnn-ui-import--current-p job) (error "Retired import callback"))
          (unless (eq status 'response) (error "Import transport incomplete"))
          (let ((journal (wnn-ui-import--read)))
            (unless (equal (plist-get job :journal) journal) (error "Import journal changed"))
            (if (eq kind 'probe)
                (let ((page (wnn-sync--feed-response buffer after 1)))
                  (unless (and (eq :false (wnn-ua--get "has_more" page))
                               (= after (wnn-ua--get "latest_sequence" page))
                               (= 0 (length (wnn-ua--get "records" page))))
                    (signal 'wnn-sync-ud-import-receive-required nil))
                  (setf (plist-get job :phase) 'save))
              (if (wnn-ui-import--conflict-p buffer)
                  (progn (wnn-ui-import--phase journal "conflict")
                         (wnn-ui-import--finish job 'conflict))
                (let* ((reply (wnn-sync--response buffer (wnn-ua--get "record" journal)))
                       (record (wnn-sync--with-server-reply
                                (wnn-ua--get "record" journal) reply
                                (wnn-ua--get "server_url" (wnn-ua--get "identity" journal)))))
                  ;; Persist before publishing.  Even pending/superseded is an accepted ID.
                  (setf (plist-get job :journal) (wnn-ui-import--phase journal "accepted" record)
                        (plist-get job :phase) 'publish))))))
      ((error quit) (wnn-ui-import--finish job (wnn-ui-import--failure-result failure))))))

(defun wnn-ui-import--request (job kind &optional after)
  (unless (wnn-sync--auto-auth-ready-p) (signal 'wnn-sync-ud-import-auth-required nil))
  (let* ((journal (plist-get job :journal)) (identity (wnn-ua--get "identity" journal))
         (server (wnn-ua--get "server_url" identity))
         (callback (apply-partially #'wnn-ui-import--http-result job kind after))
         (json-null :null))
    (setf (plist-get job :phase) 'http)
    (setf (plist-get job :request)
          (if (eq kind 'probe)
              (wnn-sync--get (format "%schanges?after=%d&limit=1" server after)
                             (cdr wnn-sync--credential) callback)
            (wnn-sync--post (concat server "changes/import")
                            `(("change" . ,(wnn-ua--get "change" (wnn-ua--get "record" journal)))
                              ("expected_operation_id" . :null))
                            (cdr wnn-sync--credential) callback)))))

(defun wnn-ui-import--tick (token)
  (let ((job wnn-ui-import--job))
    (when (and job (eq token wnn-ui-import--token))
      (condition-case failure
          (progn
            (unless (and (< (float-time) (plist-get job :deadline))
                         (equal (plist-get job :identity) (wnn-ua--identity)))
              (error "Import expired or settings changed"))
            (let ((idle (current-idle-time)))
              (cond
               ((or (not idle) (< (float-time idle) wnn-ui-import--idle) (input-pending-p))
                ;; Unknown HTTP results stay in the journal for explicit same-ID resume.
                (unless (eq 'queued (plist-get job :phase)) (wnn-ui-import--finish job 'input-returned)))
               ((eq 'queued (plist-get job :phase))
                (unless (or wnn-ua--job (wnn-ua--busy-p))
                  (setq wnn-sync--running job)
                  (let ((journal (wnn-ui-import--read)))
                    (wnn-ui-import--identity journal)
                    (setf (plist-get job :journal) journal)
                    (pcase (wnn-ua--get "phase" journal)
                      ("prepared"
                       (let ((options (wnn-ui-import--unshared journal)))
                         (wnn-ui-import--request job 'probe (wnn-ua--get "applied_sequence" options))))
                      ("saved" (setf (plist-get job :phase) 'send))
                      ("accepted" (setf (plist-get job :phase) 'publish))
                      (_ (error "Import already completed or needs a new confirmation"))))))
               ((not (wnn-ui-import--current-p job)) (error "Import owner changed"))
               ((eq 'save (plist-get job :phase))
                (let ((journal (plist-get job :journal)))
                  (wnn-ui-import--unshared journal)
                  (wnn-ui-import--local journal t)
                  (setf (plist-get job :journal) (wnn-ui-import--phase journal "saved")
                        (plist-get job :phase) 'send)))
               ((eq 'send (plist-get job :phase))
                (wnn-ui-import--local (plist-get job :journal) nil)
                (wnn-ui-import--request job 'send))
               ((eq 'publish (plist-get job :phase))
                (wnn-ui-import--publish (plist-get job :journal))
                (wnn-ui-import--finish job 'published)))))
        ((error quit) (wnn-ui-import--finish job (wnn-ui-import--failure-result failure)))))))

;;;###autoload
(defun wnn-sync-ud-import-resume ()
  "Resume the durable import with its original operation ID; no implicit prompt."
  (interactive)
  (when wnn-ui-import--job (user-error "取込み処理が既に予約されています"))
  (let ((journal (wnn-ui-import--read)))
    (unless journal (user-error "再開する取込み記録がありません"))
    (when (member (wnn-ua--get "phase" journal) '("published" "conflict"))
      (user-error "完了または競合した記録です。statusで確認してください"))
    (wnn-ui-import--identity journal)
    (setq wnn-ui-import--token (make-symbol "ud-import")
          wnn-ui-import--job (list :phase 'queued :journal journal :request nil
                                   :identity (wnn-ua--get "identity" journal)
                                   :deadline (+ (float-time) 300)))
    (condition-case failure
        (wnn-sync-scheduler-register 'ud-import #'wnn-ui-import--tick wnn-ui-import--token
                                     'wnn-ui-import--poll 'wnn-ui-import--next-at
                                     (lambda () (and wnn-ui-import--job t)) 'wnn-ui-import--idle nil)
      ((error quit) (setq wnn-ui-import--job nil) (signal (car failure) (cdr failure))))
    (message "ud語彙の取込みを予約しました。30秒入力を止めると開始します")))

;;;###autoload
(defun wnn-sync-ud-import-cancel ()
  "Stop pending work, preserving the journal and any uncertain request ID."
  (interactive)
  (when wnn-ui-import--job (wnn-ui-import--finish wnn-ui-import--job 'cancelled)))

;;;###autoload
(defun wnn-sync-ud-import-status ()
  "Display local import state only; never send, save, recover or request auth."
  (interactive)
  (let* ((journal (wnn-ui-import--read)) (record (wnn-ua--get "record" journal))
         (result (list :phase (wnn-ua--get "phase" journal)
                       :running (and wnn-ui-import--job t)
                       :last-result wnn-ui-import--result
                       :last-stage wnn-ui-import--last-stage
                       :delivery (wnn-ua--get "delivery_state" record)
                       :operation-id (wnn-ua--get "operation_id" (wnn-ua--get "change" record))
                       :frequency-enrollment 'not-completed)))
    (when (called-interactively-p 'interactive) (message "%S" result))
    result))

;;;###autoload
(defun wnn-sync-ud-import-at-point ()
  "Confirm the selected unshared candidate; preserve local learning and serial."
  (interactive)
  (unless (derived-mode-p 'wnn-sync-ud-audit-list-mode) (user-error "ud点検一覧から実行してください"))
  (when (or wnn-ui-import--job wnn-ua--job (wnn-ua--busy-p))
    (user-error "点検・同期・変換が終わってから実行してください"))
  (let* ((result wnn-ua--list-result) (identity (wnn-ua--identity))
         (row (cl-find (tabulated-list-get-id) (wnn-ua--get "rows" result)
                       :key (lambda (item) (wnn-ua--get "serial" item)) :test #'eql))
         (word (wnn-ua--get "word" row)) (previous (wnn-ui-import--read)))
    (unless (and row (equal identity (wnn-ua--get "identity" result))
                 (eq t (wnn-ua--get "shared_state_verified" result))
                 (equal "unshared-candidate" (wnn-ua--get "status" row)))
      (user-error "共有側照合済みの未共有候補を選んでください"))
    (when (and previous (not (member (wnn-ua--get "phase" previous) '("published" "conflict"))))
      (user-error "前の取込み記録があります。resume/statusで確認してください"))
    (unless (yes-or-no-p
             (format "%s → %s（%s）を %s へ語彙共有しますか？ 辞書保存を行います。既存頻度の共有参加は別途です: "
                     (wnn-ua--get "reading" word) (wnn-ua--get "surface" word)
                     (wnn-ua--get "part_of_speech" word) wnn-sync-server-url))
      (user-error "取込みを取り消しました"))
    ;; Recheck after the prompt: it can run arbitrary Lisp and process filters.
    (unless (equal identity (wnn-ua--identity)) (user-error "設定が変わりました"))
    (let* ((record `(("outbox_version" . 2) ("local_state" . "saved") ("delivery_state" . "pending")
                     ("local_target" . ,(wnn-ua--get "local_target" identity))
                     ("change" . (("schema_version" . 2) ("operation_id" . ,(wnn-sync--uuid))
                                  ("source" . ,(wnn-ua--get "source" identity)) ("operation" . "add")
                                  ("occurred_at" . ,(wnn-sync--timestamp)) ("word" . ,word)))))
           (journal `(("version" . 1) ("identity" . ,identity) ("phase" . "prepared")
                      ("expected_operation_id" . :null) ("serial" . ,(wnn-ua--get "serial" row))
                      ("record" . ,record))))
      (wnn-ui-import--validate journal)
      (wnn-ui-import--unshared journal)
      (when previous
        (let ((archive (expand-file-name
                        (concat (wnn-ua--get "operation_id" (wnn-ua--get "change" (wnn-ua--get "record" previous))) ".json")
                        (file-name-directory (wnn-ui-import--file)))))
          (if (file-exists-p archive)
              (unless (equal previous (wnn-ui-import--decode archive))
                (error "Archived import differs"))
            (wnn-ua--write archive (wnn-ui-import--encode previous)))))
      (wnn-ui-import--write journal previous)
      (wnn-sync-ud-import-resume))))

(provide 'wnn-sync-ud-import)
;;; wnn-sync-ud-import.el ends here
