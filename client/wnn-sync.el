;;; wnn-sync.el --- Local operation outbox for FreeWnn -*- lexical-binding: t; -*-

;; Copyright (C) 2026 realskk
;; Author: realskk
;; URL: https://github.com/realskk/wnn-sync
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Version: 0.14.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: languages, convenience
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 2 of the License, or
;; (at your option) any later version. See COPYING for the full license.
;; This program is distributed WITHOUT ANY WARRANTY.

;;; Commentary:
;; Persist operations and explicitly send one via authenticated HTTPS.
;; Loading does not send requests or hook Tamago.  Explicit local registration
;; uses Tamago UI helpers without changing its functions or existing bindings.
;; One operation is one UTF-8 JSON file.  Only the "change" member is destined
;; for the HTTP API; the other members are local bookkeeping.
;; UUIDs identify operations; they are not credentials.
;; Loading this library does not install global key bindings.

;;; Code:
(defconst wnn-sync--library-directory
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory of this relocatable WnnSync package.")
(add-to-list 'load-path wnn-sync--library-directory)

(require 'cl-lib)
(autoload 'wnn-sync-mode "wnn-sync-setup" "Start configured WnnSync services." t)
(autoload 'wnn-sync-setup "wnn-sync-setup" "Show setup readiness." t)
(autoload 'wnn-sync-build-helpers "wnn-sync-build" "Build native WnnSync helpers." t)
(require 'wnn-sync-scheduler)
(require 'wnn-sync-health)
(require 'json)
(require 'subr-x)
(require 'tabulated-list)
(require 'auth-source)
(require 'url)
(require 'url-http)
(require 'gnutls)

(defgroup wnn-sync nil
  "Record and synchronize FreeWnn dictionary operations."
  :group 'applications
  :prefix "wnn-sync-")
(defconst wnn-sync-version "0.14.0")
(require 'wnn-sync-vault)

(defvar wnn-sync--async-run nil "Current asynchronous synchronization, if any.")
(defvar wnn-sync--local-operation nil "Non-nil during a foreground operation.")
(defvar wnn-sync--background-owner nil "Dynamically supplied automatic run owner.")
(defvar wnn-sync--quiet nil "Suppress routine receive messages in background work.")
(defvar wnn-sync--rpc-busy nil "Dynamically true during an observed Tamago RPC.")

(defmacro wnn-sync--with-local-operation (&rest body)
  "Run BODY without allowing asynchronous dictionary work to overlap it.
Preempt an outstanding async request, but refuse reentry during its local
commit unit.  Nested foreground operations are allowed."
  (declare (indent 0) (debug t))
  `(progn
     (wnn-sync--preempt-async)
     (let ((wnn-sync--local-operation t)) ,@body)))

(defcustom wnn-sync-outbox-directory
  (locate-user-emacs-file "wnn-sync/outbox/")
  "Dedicated local directory containing pending operation JSON files.
Use a private directory on the local filesystem, not a TRAMP location."
  :type 'directory
  :group 'wnn-sync)

(defcustom wnn-sync-source nil
  "Host identifier recorded in new operations.
When nil, use `system-name'.  Changing it does not alter existing records."
  :type '(choice (const :tag "Use system-name" nil) string)
  :group 'wnn-sync)

(defconst wnn-sync--max-record-bytes 65536)
(defconst wnn-sync--uuid-regexp
  "[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}")
(defvar wnn-sync--id-counter 0)

(defun wnn-sync--uuid ()
  "Generate a fresh version-4-shaped operation UUID, not an auth token."
  (let ((hex (substring
              (secure-hash 'sha256
                           (format "%S:%s:%s:%s:%s"
                                   (current-time) (emacs-pid) (system-name)
                                   (random) (cl-incf wnn-sync--id-counter)))
              0 32)))
    (aset hex 12 ?4)
    (aset hex 16 (aref "89ab" (% (string-to-number (substring hex 16 17) 16) 4)))
    (format "%s-%s-%s-%s-%s"
            (substring hex 0 8) (substring hex 8 12) (substring hex 12 16)
            (substring hex 16 20) (substring hex 20 32))))

(defun wnn-sync--uuid-p (value)
  (and (stringp value)
       (string-match-p (concat "\\`" wnn-sync--uuid-regexp "\\'") value)))

(defun wnn-sync--timestamp ()
  "Return the operation time as UTC with six fractional digits."
  (format-time-string "%Y-%m-%dT%H:%M:%S.%6NZ" nil t))

(defun wnn-sync--timestamp-p (value)
  (and
   (stringp value)
   (string-match-p
    "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}T[0-9]\\{2\\}:[0-9]\\{2\\}:[0-9]\\{2\\}\\.[0-9]\\{6\\}Z\\'"
    value)
   (condition-case nil
       (let ((time (encode-time
                    (string-to-number (substring value 17 19))
                    (string-to-number (substring value 14 16))
                    (string-to-number (substring value 11 13))
                    (string-to-number (substring value 8 10))
                    (string-to-number (substring value 5 7))
                    (string-to-number (substring value 0 4)) t)))
         (equal (substring value 0 19)
                (format-time-string "%Y-%m-%dT%H:%M:%S" time t)))
     (error nil))))

(defun wnn-sync--object (object keys)
  "Check that OBJECT has exactly KEYS, rejecting duplicate JSON keys."
  (unless (and (listp object) (= (length object) (length keys))
               (cl-every (lambda (pair)
                           (and (consp pair) (stringp (car pair))
                                (member (car pair) keys)))
                         object)
               (cl-every (lambda (key)
                           (= 1 (cl-count key object :key #'car :test #'equal)))
                         keys))
    (error "Invalid or duplicate JSON object keys"))
  object)

(defun wnn-sync--text (value label limit)
  "Validate VALUE as a bounded Unicode string for LABEL."
  (unless (and (stringp value) (> (length value) 0) (<= (length value) limit)
               (cl-every (lambda (char)
                           (and (>= char 32) (/= char 127) (<= char #x10ffff)
                                (not (<= #xd800 char #xdfff))))
                         value))
    (error "Invalid %s" label))
  value)

(defun wnn-sync--validate-record (record &optional expected-id)
  "Validate RECORD and, when supplied, its filename EXPECTED-ID."
  (let ((version (alist-get "outbox_version" record nil nil #'equal))
        (state (alist-get "local_state" record nil nil #'equal)))
    (unless (memq version '(1 2 3)) (error "Unsupported outbox version"))
    (wnn-sync--object
     record (append '("outbox_version" "change" "local_state" "delivery_state")
                    (when (memq version '(2 3)) '("local_target"))
                    (when (eql version 3) '("server_receipt"))))
    (unless (if (eql version 1) (equal state "unconfirmed")
              (member state '("unconfirmed" "saved")))
      (error "Unsupported local state"))
    (when (memq version '(2 3))
      (wnn-sync--validate-local-target (alist-get "local_target" record nil nil #'equal))
      (unless (equal (alist-get "operation" (alist-get "change" record nil nil #'equal)
                                nil nil #'equal) "add")
        (error "Tamago local records support registration only"))))
  (if (eql (alist-get "outbox_version" record nil nil #'equal) 3)
      (wnn-sync--validate-receipt record)
    (unless (equal (alist-get "delivery_state" record nil nil #'equal) "pending")
      (error "Unsupported delivery state")))
  (let* ((change (alist-get "change" record nil nil #'equal))
         (_ (wnn-sync--object change '("schema_version" "operation_id" "source"
                                      "operation" "occurred_at" "word")))
         (id (alist-get "operation_id" change nil nil #'equal))
         (word (alist-get "word" change nil nil #'equal)))
    (unless (eql (alist-get "schema_version" change nil nil #'equal) 2)
      (error "Unsupported change schema"))
    (unless (and (wnn-sync--uuid-p id) (or (null expected-id) (equal id expected-id)))
      (error "Operation ID is invalid or does not match filename"))
    (unless (member (alist-get "operation" change nil nil #'equal) '("add" "delete"))
      (error "Unsupported operation"))
    (wnn-sync--text (alist-get "source" change nil nil #'equal) "source" 255)
    (unless (wnn-sync--timestamp-p (alist-get "occurred_at" change nil nil #'equal))
      (error "Invalid UTC operation timestamp"))
    (wnn-sync--object word '("dictionary" "reading" "surface" "part_of_speech"))
    (unless (equal (alist-get "dictionary" word nil nil #'equal) "ud")
      (error "Only ud is supported"))
    (dolist (key '("reading" "surface" "part_of_speech"))
      (wnn-sync--text (alist-get key word nil nil #'equal) key 255)))
  record)

(defun wnn-sync--directory ()
  (when (file-remote-p wnn-sync-outbox-directory)
    (error "The outbox must be local; no network access is performed"))
  (file-name-as-directory (expand-file-name wnn-sync-outbox-directory)))

(defun wnn-sync--ensure-directory ()
  (let ((directory (wnn-sync--directory)))
    (unless (file-directory-p directory)
      (make-directory directory t)
      (set-file-modes directory #o700))
    (when (/= 0 (logand #o077 (file-modes directory)))
      (error "Outbox directory must be private (0700): %s" directory))
    directory))

(defun wnn-sync--write-new (record &optional previous)
  "Write RECORD using a temporary file in the same directory.
With PREVIOUS, update only a matching record's local state or server receipt.
The operation and local target are immutable.  Without PREVIOUS, never
overwrite an existing operation file.
A successful return
means the temporary file was written and renamed, not that a dictionary changed.
This is not a guarantee against filesystem or hardware power-loss behavior."
  (wnn-sync--validate-record record)
  (let* ((directory (wnn-sync--ensure-directory))
         (change (alist-get "change" record nil nil #'equal))
         (id (alist-get "operation_id" change nil nil #'equal))
         (target (expand-file-name (concat id ".json") directory))
         (json-encoding-pretty-print t)
         (content (concat (json-encode record) "\n"))
         temporary)
    (if previous
        (let ((expected (copy-tree previous)))
          (wnn-sync--validate-record previous)
          (cond
           ((and (eql (alist-get "outbox_version" previous nil nil #'equal) 2)
                 (equal (alist-get "local_state" previous nil nil #'equal) "unconfirmed"))
            (setf (alist-get "local_state" expected nil nil #'equal) "saved"))
           ((and (memq (alist-get "outbox_version" previous nil nil #'equal) '(2 3))
                 (equal (alist-get "local_state" previous nil nil #'equal) "saved")
                 (eql (alist-get "outbox_version" record nil nil #'equal) 3))
            (setf (alist-get "outbox_version" expected nil nil #'equal) 3
                  (alist-get "delivery_state" expected nil nil #'equal)
                  (alist-get "delivery_state" record nil nil #'equal)
                  (alist-get "server_receipt" expected nil nil #'equal)
                  (alist-get "server_receipt" record nil nil #'equal)))
           (t (error "Invalid record state transition")))
          (unless (and (equal record expected)
                       (equal previous (wnn-sync--read-record target)))
            (error "Operation changed; refusing local state update")))
      (when (or (file-exists-p target) (file-symlink-p target))
        (error "Operation file already exists: %s" target)))
    (when (> (string-bytes (encode-coding-string content 'utf-8-unix))
             wnn-sync--max-record-bytes)
      (error "Outbox record is too large"))
    (unwind-protect
        (progn
          (setq temporary (make-temp-file (expand-file-name ".pending-" directory)
                                          nil ".tmp"))
          (set-file-modes temporary #o600)
          (let ((coding-system-for-write 'utf-8-unix)
                (write-region-inhibit-fsync nil))
            (write-region content nil temporary nil 'silent))
          (rename-file temporary target (not (null previous)))
          (setq temporary nil))
      (when (and temporary (file-exists-p temporary))
        (delete-file temporary)))
    record))

(defun wnn-sync-outbox-enqueue (operation reading surface part-of-speech &optional local-target)
  "Record OPERATION for READING, SURFACE and PART-OF-SPEECH in ud.
OPERATION is \"add\" or \"delete\".  Return the persisted local record.
With LOCAL-TARGET, create a version-2 Tamago record; otherwise preserve the
version-1 manual record format.  No HTTP, registration, or save is performed."
  (wnn-sync--with-local-operation
   (let ((record
          `(("outbox_version" . 1)
            ("change" . (("schema_version" . 2)
                         ("operation_id" . ,(wnn-sync--uuid))
                         ("source" . ,(or wnn-sync-source (system-name)))
                         ("operation" . ,operation)
                         ("occurred_at" . ,(wnn-sync--timestamp))
                         ("word" . (("dictionary" . "ud") ("reading" . ,reading)
                                    ("surface" . ,surface)
                                    ("part_of_speech" . ,part-of-speech)))))
            ("local_state" . "unconfirmed")
            ("delivery_state" . "pending"))))
     ;; Backquoted constant pairs must not be mutated across operations.
     (setq record (copy-tree record))
     (when local-target
       (setf (alist-get "outbox_version" record nil nil #'equal) 2)
       (setq record (append record (list (cons "local_target" local-target)))))
     (wnn-sync--write-new record))))

(defun wnn-sync--read-record (path)
  (when (file-symlink-p path)
    (error "Outbox record must not be a symlink"))
  (let ((attributes (file-attributes path)))
    (unless (and attributes (null (file-attribute-type attributes))
                 (<= (file-attribute-size attributes) wnn-sync--max-record-bytes))
      (error "Outbox record is not a bounded regular file")))
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents path))
    (goto-char (point-min))
    (let* ((json-object-type 'alist) (json-key-type 'string)
           (json-array-type 'vector)
           (record (json-read)))
      (skip-chars-forward " \t\r\n")
      (unless (eobp) (error "Trailing data after JSON record"))
      (wnn-sync--validate-record record (file-name-base path)))))

(defun wnn-sync-outbox-records ()
  "Read all records, newest first.  Do not create or modify any files.
Report a broken record instead of silently dropping it.  Temporary .tmp files
are ignored; no automatic repair or deletion is attempted."
  (let ((directory (wnn-sync--directory)) records)
    (when (file-directory-p directory)
      (dolist (path (directory-files directory t "\\.json\\'"))
        (condition-case error-data
            (push (wnn-sync--read-record path) records)
          (error (error "Cannot read %s: %s" path (error-message-string error-data))))))
    (sort records
          (lambda (a b)
            (let* ((ac (alist-get "change" a nil nil #'equal))
                   (bc (alist-get "change" b nil nil #'equal))
                   (atime (alist-get "occurred_at" ac nil nil #'equal))
                   (btime (alist-get "occurred_at" bc nil nil #'equal)))
              (if (equal atime btime)
                  (string> (alist-get "operation_id" ac nil nil #'equal)
                           (alist-get "operation_id" bc nil nil #'equal))
                (string> atime btime)))))))

;;;###autoload
(defun wnn-sync-record-operation (operation reading surface part-of-speech)
  "Interactively record an operation only; do not register or send the word."
  (interactive
   (list (completing-read "操作（記録のみ）: " '("add" "delete") nil t)
         (read-string "読み: ") (read-string "表記: ") (read-string "品詞: " "名詞")))
  (let* ((record (wnn-sync-outbox-enqueue operation reading surface part-of-speech))
         (change (alist-get "change" record nil nil #'equal)))
    (message "操作を記録しました（辞書変更・送信なし）: %s"
             (alist-get "operation_id" change nil nil #'equal))
    record))

(defvar wnn-sync-outbox-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    map))
;; Update the existing map as well when reloading after an earlier version.
(define-key wnn-sync-outbox-mode-map (kbd "g") #'wnn-sync-outbox-refresh)
(define-key wnn-sync-outbox-mode-map (kbd "RET") #'wnn-sync-outbox-show-record)
(define-key wnn-sync-outbox-mode-map (kbd "s") #'wnn-sync-outbox-send)
(define-key wnn-sync-outbox-mode-map (kbd "r") #'wnn-sync-outbox-recover)

(define-derived-mode wnn-sync-outbox-mode tabulated-list-mode "Wnn-Outbox"
  "Display records; g refreshes, RET shows JSON, s sends, r recovers locally."
  (setq tabulated-list-format
        [("操作日時 (UTC)" 27 t) ("操作" 6 t) ("読み" 18 t)
         ("表記" 18 t) ("品詞" 14 t) ("ローカル" 12 t) ("送信" 10 t)
         ("操作ID" 36 t)])
  (setq tabulated-list-padding 1)
  (tabulated-list-init-header))

(defun wnn-sync-outbox-refresh ()
  "Read and redisplay the local outbox."
  (interactive)
  (let (entries)
    (dolist (record (wnn-sync-outbox-records))
      (let* ((change (alist-get "change" record nil nil #'equal))
             (word (alist-get "word" change nil nil #'equal))
             (id (alist-get "operation_id" change nil nil #'equal)))
        (push (list id (vector
                        (alist-get "occurred_at" change nil nil #'equal)
                        (if (equal (alist-get "operation" change nil nil #'equal) "add")
                            "登録" "削除")
                        (alist-get "reading" word nil nil #'equal)
                        (alist-get "surface" word nil nil #'equal)
                        (alist-get "part_of_speech" word nil nil #'equal)
                        (if (equal (alist-get "local_state" record nil nil #'equal) "saved")
                            "保存済み" "未確認")
                        (wnn-sync--delivery-label record) id))
              entries)))
    (setq tabulated-list-entries (nreverse entries))
    (tabulated-list-print t)))

(defun wnn-sync-outbox-show-record ()
  "Show the selected record as JSON without evaluating it."
  (interactive)
  (let ((id (tabulated-list-get-id)))
    (unless id (user-error "この行には操作がありません"))
    (let* ((path (expand-file-name (concat id ".json") (wnn-sync--directory)))
           (record (wnn-sync--read-record path))
           (json-encoding-pretty-print t))
      (with-current-buffer (get-buffer-create "*Wnn operation*")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (json-encode record) "\n")
          (goto-char (point-min))
          (special-mode))
        (display-buffer (current-buffer))))))

;;;###autoload
(defun wnn-sync-outbox-list ()
  "Display local records.  Use s to explicitly send the selected operation."
  (interactive)
  (let ((buffer (get-buffer-create "*Wnn outbox*")))
    (with-current-buffer buffer
      (wnn-sync-outbox-mode)
      (wnn-sync-outbox-refresh))
    (pop-to-buffer buffer)))


(defcustom wnn-sync-server-url nil
  "HTTPS application base URL ending in /, without credentials or query."
  :type '(choice (const nil) string) :group 'wnn-sync)
(defcustom wnn-sync-auth-user nil
  "HTTP Basic login.  Store passwords in auth-source, not this option."
  :type '(choice (const nil) string) :group 'wnn-sync)
(defcustom wnn-sync-request-timeout 20
  "Maximum seconds allowed for one HTTP request."
  :type 'number :group 'wnn-sync)
(define-error 'wnn-sync-send-error "Wnn HTTPS send failed; operation retained")

(defun wnn-sync--endpoint ()
  "Validate configuration before accessing credentials or the network."
  (unless (and (stringp wnn-sync-server-url)
               (string-prefix-p "https://" wnn-sync-server-url)
               (string-suffix-p "/" wnn-sync-server-url)
               (not (string-match-p "[?#[:space:][:cntrl:]\\\\]" wnn-sync-server-url)))
    (user-error "Set wnn-sync-server-url to an HTTPS base URL ending in /"))
  (let ((url (url-generic-parse-url wnn-sync-server-url)))
    (unless (and (equal (url-type url) "https") (url-host url)
                 (not (string-empty-p (url-host url)))
                 (not (url-user url)) (not (url-password url)) (not (url-target url)))
      (user-error "URL must not contain credentials or a fragment"))
    (unless (and (stringp wnn-sync-auth-user) (> (length wnn-sync-auth-user) 0)
                 (not (string-match-p "[:[:cntrl:]]" wnn-sync-auth-user)))
      (user-error "Set wnn-sync-auth-user to the HTTP authentication login"))
    (unless (and (numberp wnn-sync-request-timeout) (> wnn-sync-request-timeout 0))
      (user-error "Request timeout must be positive"))
    url))

(defun wnn-sync--secret (url prompt)
  "Get an auth-source secret for URL, optionally allowing a password PROMPT."
  (let* ((entry (car (auth-source-search
                      :host (url-host url) :port (number-to-string (url-port url))
                      :user wnn-sync-auth-user :require '(:secret) :max 1 :create nil)))
         (secret (plist-get entry :secret))
         (value (if (functionp secret) (funcall secret) secret)))
    (unless value
      (if prompt
          (progn
            (setq value (read-passwd "Wnn同期のHTTPパスワード: "))
            (when wnn-sync-vault--capture (setq wnn-sync-vault--entered value)))
        (user-error "No auth-source password; use an interactive send command")))
    (unless (and (stringp value) (> (length value) 0)) (user-error "Empty password"))
    value))


(cl-defstruct (wnn-sync--request (:constructor wnn-sync--make-request))
  "One asynchronous HTTP request.  Never store credentials or raw errors."
  active buffer timer callback deadline)

(defun wnn-sync--request-dispose-buffer (buffer)
  "Stop BUFFER's process and discard its private response."
  (when (buffer-live-p buffer)
    (let ((process (get-buffer-process buffer)))
      (when (process-live-p process) (delete-process process)))
    (when (buffer-live-p buffer) (kill-buffer buffer))))

(defun wnn-sync--request-finish (request status)
  "Finish REQUEST once with redacted STATUS, then discard its resources.
The callback receives (STATUS BUFFER).  BUFFER is available only for
`response' and only during the callback, which must parse or copy it.
HTTP status and JSON validation remain the caller's responsibility.
Callback failures are replaced with a generic error to avoid exposing secrets."
  (when (wnn-sync--request-active request)
    (setf (wnn-sync--request-active request) nil)
    (let ((timer (wnn-sync--request-timer request))
          (buffer (wnn-sync--request-buffer request))
          (callback (wnn-sync--request-callback request)))
      (setf (wnn-sync--request-timer request) nil
            (wnn-sync--request-callback request) nil)
      (when timer (cancel-timer timer))
      (unwind-protect
          (condition-case nil
              (funcall callback status (and (eq status 'response) buffer))
            (error (error "Wnn asynchronous HTTP callback failed")))
        (wnn-sync--request-dispose-buffer buffer)
        (setf (wnn-sync--request-buffer request) nil)))))

(defun wnn-sync--request-cancel (request)
  "Cancel REQUEST, notifying its callback once with `cancelled'.
Cancellation does not establish whether a server accepted a POST."
  (wnn-sync--request-finish request 'cancelled))

(defun wnn-sync--retrieve-async (endpoint callback)
  "Start ENDPOINT without waiting and return a cancellable request handle.
CALLBACK receives (STATUS BUFFER) once.  STATUS is `response',
`transport-error', `timeout', `cancelled' or `start-error'.  Raw URL errors
are never forwarded.  A response buffer lives only during CALLBACK.
The caller supplies request method, body and authentication using the same
dynamic URL bindings as `wnn-sync--retrieve'.  This function never prompts.
Cached responses or start failures can notify CALLBACK before this returns."
  (unless (functionp callback) (error "Invalid HTTP callback"))
  (let ((url (and (stringp endpoint) (url-generic-parse-url endpoint))))
    (unless (and url (equal (url-type url) "https") (url-host url)
                 (not (string-empty-p (url-host url)))
                 (not (url-user url)) (not (url-password url))
                 (not (url-target url))
                 (not (string-match-p "[[:space:][:cntrl:]\\\\]" endpoint))
                 (numberp wnn-sync-request-timeout) (> wnn-sync-request-timeout 0))
      (user-error "Invalid asynchronous HTTPS endpoint or timeout")))
  (let ((request (wnn-sync--make-request
                  :active t :callback callback
                  :deadline (+ (float-time) wnn-sync-request-timeout)))
        (url-asynchronous t)
        (url-request-noninteractive t) (url-max-redirections 0)
        (url-http-attempt-keepalives nil) (url-privacy-level 'paranoid)
        (url-debug nil) (gnutls-verify-error t) (network-security-level 'high))
    (condition-case nil
        (progn
          (setf (wnn-sync--request-timer request)
                (run-at-time wnn-sync-request-timeout nil
                             #'wnn-sync--request-finish request 'timeout))
          (let ((buffer
                 (url-retrieve
                  endpoint
                  (lambda (status)
                    (if (wnn-sync--request-active request)
                        (progn
                          (setf (wnn-sync--request-buffer request) (current-buffer))
                          (let ((failure (plist-get status :error)))
                            (wnn-sync--request-finish
                             request
                             (cond
                              ;; After sleep, the HTTP callback can run before
                              ;; an overdue timer.  Wall time still wins.
                              ((>= (float-time) (wnn-sync--request-deadline request)) 'timeout)
                              ((and failure (not (eq (car-safe (cdr-safe failure)) 'http)))
                               'transport-error)
                              (t 'response)))))
                      ;; A response after cancellation must never reach a consumer.
                      (wnn-sync--request-dispose-buffer (current-buffer))))
                  nil t t)))
            (if (wnn-sync--request-active request)
                (if (buffer-live-p buffer)
                    (setf (wnn-sync--request-buffer request) buffer)
                  (wnn-sync--request-finish request 'start-error))
              (wnn-sync--request-dispose-buffer buffer))))
      (quit (wnn-sync--request-cancel request) (signal 'quit nil))
      (error
       (if (wnn-sync--request-active request)
           (wnn-sync--request-finish request 'start-error)
         (error "Wnn asynchronous HTTP callback failed"))))
    request))

(defun wnn-sync--retrieve (endpoint)
  "Retrieve ENDPOINT asynchronously, waiting up to the configured timeout.
Stop unfinished processes and remove their buffers on timeout or quit."
  (let ((url-asynchronous t) buffer done completed)
    (unwind-protect
        (progn
          (setq buffer (url-retrieve endpoint (lambda (&rest _) (setq done t)) nil t t))
          (unless (buffer-live-p buffer) (error "No response buffer"))
          (let ((deadline (+ (float-time) wnn-sync-request-timeout)))
            (while (and (not done) (< (float-time) deadline))
              (accept-process-output nil 0.05))
            (unless done (error "Request timed out")))
          (setq completed t)
          buffer)
      (unless completed
        (when (buffer-live-p buffer)
          (let ((process (get-buffer-process buffer)))
            (when process (delete-process process)))
          (kill-buffer buffer))))))

(defun wnn-sync--post (endpoint change secret &optional callback)
  "POST CHANGE with SECRET; return a buffer or nil.
With CALLBACK, return a request handle instead of waiting for a response.
Verify certificates, refuse redirects, and inhibit cookies."
  (let ((url-request-method "POST")
        (url-request-data (encode-coding-string (json-encode change) 'utf-8-unix))
        (url-request-extra-headers
         (list (cons "Content-Type" "application/json; charset=utf-8")
               (cons "Accept" "application/json")
               (cons "Authorization"
                     (concat "Basic " (base64-encode-string
                                      (encode-coding-string
                                       (concat wnn-sync-auth-user ":" secret)
                                       'utf-8-unix) t)))))
        (url-request-noninteractive t) (url-max-redirections 0)
        (url-http-attempt-keepalives nil) (url-privacy-level 'paranoid)
        (url-debug nil) (gnutls-verify-error t) (network-security-level 'high))
    (if callback (wnn-sync--retrieve-async endpoint callback)
      (wnn-sync--retrieve endpoint))))

(defun wnn-sync--same-change-p (a b)
  "Compare validated changes A and B independent of object key order."
  (and (cl-every (lambda (key) (equal (alist-get key a nil nil #'equal)
                                    (alist-get key b nil nil #'equal)))
                 '("schema_version" "operation_id" "source" "operation" "occurred_at"))
       (let ((aw (alist-get "word" a nil nil #'equal))
             (bw (alist-get "word" b nil nil #'equal)))
         (cl-every (lambda (key) (equal (alist-get key aw nil nil #'equal)
                                      (alist-get key bw nil nil #'equal)))
                   '("dictionary" "reading" "surface" "part_of_speech")))))

(defun wnn-sync--response (buffer record)
  "Check response BUFFER against saved RECORD and return decoded JSON."
  (with-current-buffer buffer
    (goto-char (point-min))
    (unless (looking-at "HTTP/[0-9.]+ \\([0-9]\\{3\\}\\)\\(?: \\|$\\)")
      (error "Missing HTTP status"))
    (let ((code (string-to-number (match-string 1)))
          (case-fold-search t))
      (when (memq code '(401 403)) (wnn-sync-forget-password))
      (unless (memq code '(200 202))
        (signal 'wnn-sync-send-error (list (format "HTTP %d; operation retained" code))))
      (unless (re-search-forward "\r?\n\r?\n" nil t) (error "Missing headers"))
      (let ((body-start (point)))
        (save-excursion
          (goto-char (point-min))
          (unless (re-search-forward
                   "^Content-Type:[ \t]*application/json\\(?:[; \t\r]\\|$\\)"
                   body-start t)
            (error "Expected application/json")))
        (when (> (- (point-max) body-start) wnn-sync--max-record-bytes)
          (error "Response too large"))
        (let* ((json-object-type 'alist) (json-key-type 'string)
               (json-array-type 'vector) (json-false :false) (json-null :null)
               (reply (let ((text (decode-coding-string
                                   (buffer-substring-no-properties body-start (point-max))
                                   'utf-8-unix)))
                        (with-temp-buffer
                          (insert text)
                          (goto-char (point-min))
                          (prog1 (json-read)
                            (skip-chars-forward " \t\r\n")
                            (unless (eobp) (error "Trailing response data"))))))
               (_ (wnn-sync--object
                   reply (if (assoc "error" reply)
                             '("status" "persisted" "applied" "record" "application" "error")
                           '("status" "persisted" "applied" "record" "application"))))
               (status (alist-get "status" reply nil nil #'equal))
               (remote (alist-get "record" reply nil nil #'equal))
               (change (alist-get "change" remote nil nil #'equal))
               (application (alist-get "application" reply nil nil #'equal))
               (aid (alist-get "operation_id" application nil nil #'equal))
               (original (alist-get "change" record nil nil #'equal))
               (candidate (copy-tree record)))
          (wnn-sync--object remote '("sequence" "recorded_at" "change"))
          (unless (and (integerp (alist-get "sequence" remote nil nil #'equal))
                       (> (alist-get "sequence" remote nil nil #'equal) 0))
            (error "Invalid server sequence"))
          (setf (alist-get "change" candidate nil nil #'equal) change)
          (wnn-sync--validate-record candidate)
          (unless (and (eq (alist-get "persisted" reply nil nil #'equal) t)
                       (wnn-sync--same-change-p change original))
            (error "Reply does not confirm original operation"))
          (cond
           ((and (= code 202) (equal status "pending")
                 (eq (alist-get "applied" reply nil nil #'equal) :false)
                 (equal (alist-get "status" application nil nil #'equal) "pending")
                 (eq aid :null)
                 (equal (alist-get "error" reply nil nil #'equal) "application_incomplete"))
            (wnn-sync--object application '("operation_id" "status")))
           ((and (= code 200) (member status '("applied" "superseded"))
                 (equal (alist-get "status" application nil nil #'equal) "saved")
                 (wnn-sync--uuid-p aid) (not (assoc "error" reply))
                 (member (alist-get "operation" application nil nil #'equal) '("add" "delete"))
                 (if (equal status "applied")
                     (and (equal aid (alist-get "operation_id" original nil nil #'equal))
                          (equal (alist-get "operation" application nil nil #'equal)
                                 (alist-get "operation" original nil nil #'equal))
                          (eq (alist-get "applied" reply nil nil #'equal) t))
                   (and (not (equal aid (alist-get "operation_id" original nil nil #'equal)))
                        (eq (alist-get "applied" reply nil nil #'equal) :false))))
            (wnn-sync--object application '("operation_id" "operation" "status")))
           (t (error "Inconsistent application status")))
          reply)))))

;;;###autoload
(defun wnn-sync-send-operation (operation-id &optional prompt)
  "Send saved OPERATION-ID once; return a validated server reply.
With PROMPT, ask for a missing auth-source password.  Persist a checked reply
for Tamago records; retain version-1 manual trials unchanged.  Never delete
a record.  Retry with the same ID after pending or an unknown outcome."
  (interactive
   (list (completing-read
          "送信する操作ID: "
          (mapcar (lambda (record)
                    (alist-get "operation_id" (alist-get "change" record nil nil #'equal)
                               nil nil #'equal))
                  (wnn-sync-outbox-records)) nil t) t))
  (wnn-sync--with-local-operation
   (unless (wnn-sync--uuid-p operation-id) (user-error "Invalid operation ID"))
   (let* ((record (wnn-sync--read-record
                   (expand-file-name (concat operation-id ".json") (wnn-sync--directory))))
          (_ (when (and (memq (alist-get "outbox_version" record nil nil #'equal) '(2 3))
			(not (equal (alist-get "local_state" record nil nil #'equal) "saved")))
               (user-error "ローカル登録・保存の結果が未確認です。先に回復確認が必要です")))
          (url (wnn-sync--endpoint))
          (server-url wnn-sync-server-url)
          (secret (wnn-sync--secret url prompt))
          buffer)
     (unwind-protect
         (condition-case error-data
             (progn
               (setq buffer (wnn-sync--post
                             (concat server-url "changes")
                             (alist-get "change" record nil nil #'equal) secret))
               (unless (buffer-live-p buffer) (error "No response"))
               (let* ((reply (wnn-sync--response buffer record))
                      (status (alist-get "status" reply nil nil #'equal)))
                 (wnn-sync--record-server-reply record reply server-url)
                 (message "Wnn同期: %s（操作記録は保持）"
                          (cond ((equal status "applied") "サーバー側で反映・保存済み")
				((equal status "superseded") "サーバー側の新しい操作を保存済み")
				(t "履歴受付済み・辞書反映未完了。同じIDを再送してください")))
                 reply))
           (wnn-sync-send-error (signal (car error-data) (cdr error-data)))
           (error
            ;; Do not echo transport errors which could contain credentials.
            (signal 'wnn-sync-send-error
                    '("Response unconfirmed; operation retained; retry the same ID"))))
       (when (buffer-live-p buffer) (kill-buffer buffer))))))

(defun wnn-sync-outbox-send ()
  "Send the selected outbox row once, explicitly."
  (interactive)
  (let ((id (tabulated-list-get-id)))
    (unless id (user-error "この行には操作がありません"))
    (wnn-sync-send-operation id t)))


(defcustom wnn-sync-ud-dictionary nil
  "Exact server-side path of the ud dictionary used by Tamago.
Set this per host.  A dictionary comment or basename alone is not enough."
  :type '(choice (const nil) string) :group 'wnn-sync)

;; Tamago is optional until the explicit registration command is invoked.
(defvar egg-mode-hook)
(defvar its-select-func-alist)
(defvar its-select-func-default-alist)
(defvar egg-last-method-name)
(declare-function egg-separate-languages "egg" (string &optional lang))
(declare-function egg-get-language "egg" (pos &optional string))
(declare-function egg-get-message "egg" (id))
(declare-function read-multilingual-string "egg" (prompt &optional initial method))
(declare-function egg-assign-backend "egg-cnv" (string &optional nth))
(declare-function egg-get-current-backend "egg-cnv" (backend))
(declare-function wnn-get-environment "egg/wnn" (backend))
(declare-function wnn-dictionary-select "egg/wnn" (env))
(declare-function wnn-hinshi-select "egg/wnn" (env dic))
(declare-function wnn-dict-name "egg/wnn" (dic))
(declare-function wnnrpc-hinshi-number "egg/wnnrpc" (proc name))
(declare-function wnnrpc-get-dictionary-info "egg/wnnrpc" (env dic))
(declare-function wnnrpc-search-word-in-dictionary "egg/wnnrpc" (env dic yomi))
(declare-function wnnrpc-add-word "egg/wnnrpc" (env dic yomi kanji comment hinshi freq))
(declare-function wnnrpc-write-file "egg/wnnrpc" (env fid filename))

(defun wnn-sync--validate-local-target (target)
  "Validate the stable server and dictionary identity in TARGET."
  (wnn-sync--object target '("dictionary_path" "server_host" "server_service" "environment"))
  (dolist (key '("dictionary_path" "server_host" "server_service" "environment"))
    (wnn-sync--text (alist-get key target nil nil #'equal) key 4096))
  (unless (string-prefix-p "/" (alist-get "dictionary_path" target nil nil #'equal))
    (error "Local dictionary path must be absolute")))

(defun wnn-sync--mark-local-saved (record)
  "Atomically replace RECORD with its local saved state, keeping its change."
  (unless (and (eql (alist-get "outbox_version" record nil nil #'equal) 2)
               (equal (alist-get "local_state" record nil nil #'equal) "unconfirmed"))
    (error "Only an unconfirmed Tamago registration can be marked saved"))
  (let ((updated (copy-tree record)))
    (setf (alist-get "local_state" updated nil nil #'equal) "saved")
    (wnn-sync--write-new updated record)))

(defun wnn-sync--tamago-check-text (value label)
  "Reject input that cannot round-trip through the Japanese Wnn encoding."
  (setq value (substring-no-properties value))
  (wnn-sync--text value label 255)
  (unless (equal value (decode-coding-string
                        (encode-coding-string value 'euc-jp) 'euc-jp))
    (user-error "%sはWnnの文字コードで表現できません" label))
  value)

(defun wnn-sync--tamago-dictionary (env dictionary-id)
  "Read and validate the selected writable server-side dictionary in ENV."
  (let* ((reply (wnnrpc-get-dictionary-info env dictionary-id))
         (info (car-safe reply)))
    (unless (and (listp reply) (= (length reply) 1)
                 (vectorp info) (= (length info) 17)
                 (equal (aref info 0) dictionary-id)
                 (equal (aref info 9) wnn-sync-ud-dictionary)
                 (integerp (aref info 1)) (>= (aref info 1) 0)
                 (eql (aref info 3) 0) (eql (aref info 15) 1)
                 (memq (aref info 13) '(2 3)))
      (user-error "選んだ辞書が設定した書き込み可能なサーバー側udと一致しません"))
    ;; Validate every save target before changing the dictionary.
    (let ((fid (aref info 2)))
      (unless (and (integerp fid)
                   (or (< fid 0)
                       (and (eql (aref info 4) 0) (eql (aref info 16) 1)
                            (stringp (aref info 10))
                            (string-prefix-p "/" (aref info 10)))))
        (user-error "udの外部頻度ファイルを安全に保存できません")))
    info))

(defun wnn-sync--tamago-target (env)
  "Capture the connection identity without persisting transient numeric IDs."
  (let* ((proc (aref env 0))
         (contact (process-contact proc t))
         (name (aref env 6))
         (target
          (list (cons "dictionary_path" wnn-sync-ud-dictionary)
                (cons "server_host" (or (plist-get contact :host) "unix"))
                (cons "server_service" (format "%s" (plist-get contact :service)))
                (cons "environment" (if (symbolp name) (symbol-name name) name)))))
    (unless (and (processp proc) (memq (process-status proc) '(open run))
                 name (plist-get contact :service))
      (user-error "Tamagoの接続先・環境を確認できません"))
    (wnn-sync--validate-local-target target)
    target))

(defun wnn-sync--tamago-matches (env dictionary-id reading surface hinshi)
  "Return exact matching entries; preserve their frequency and comments."
  (let ((entries (wnnrpc-search-word-in-dictionary env dictionary-id reading)))
    (unless (listp entries) (error "Wnn word search failed"))
    (dolist (entry entries)
      (unless (and (vectorp entry) (= (length entry) 10)
                   (eql (aref entry 0) dictionary-id)
                   (integerp (aref entry 2))
                   (stringp (aref entry 7)) (stringp (aref entry 8)))
        (error "Unexpected Wnn word search response")))
    (cl-remove-if-not
     (lambda (entry) (and (equal (aref entry 7) reading)
                         (equal (aref entry 8) surface)
                         (= (aref entry 2) hinshi)))
     entries)))

(defun wnn-sync--tamago-save (env info)
  "Save only INFO's dictionary and optional external frequency via jserver."
  (dolist (freq '(0 1))
    (let ((fid (aref info (+ 1 freq))))
      (when (>= fid 0)
        (unless (eql fid (wnnrpc-write-file env fid (aref info (+ 9 freq))))
          (error "jserver did not confirm saving file %s" fid))))))

(defvar wnn-sync--origin-begin-function nil
  "Optional local creation journal: called with CHANGE, ENV and prior matches.
Nil keeps the existing registration behavior.  The caller's target lock must
already be held.  Do not enable until both record callbacks are installed.")
(defvar wnn-sync--origin-confirm-function nil
  "Optional completion callback: ATTEMPT, ENV, matches, add-confirmed, saved.
Called only after dictionary saving.  No HTTP or frequency SET is requested.")

(defun wnn-sync--tamago-register (backend surface reading)
  "Use Tamago dictionary/POS menus, then record, register and save locally.
Return the saved record.  HTTP is handled only by the public entry point."
  (wnn-sync--with-local-operation
   (unless (and (eq (get backend 'egg-word-registration) 'wnn-word-registration)
		(eq (get backend 'source-language) 'Japanese)
		(eq (get backend 'converted-language) 'Japanese)
		(eq (egg-get-language 0 surface) 'Japanese)
		(eq (egg-get-language 0 reading) 'Japanese)
		(not (next-single-property-change 0 'egg-lang surface))
		(not (next-single-property-change 0 'egg-lang reading)))
     (user-error "このコマンドは日本語Wnnのud登録専用です"))
   (let* ((env (wnn-get-environment backend))
          (selected (wnn-dictionary-select env))
          (dictionary-id (and (vectorp selected) (aref selected 0)))
          (info (wnn-sync--tamago-dictionary env dictionary-id))
          (hinshi (wnn-hinshi-select env dictionary-id))
          (hinshi-no (wnnrpc-hinshi-number (aref env 0) hinshi))
          (target (wnn-sync--tamago-target env))
          record origin-attempt origin-created)
     (setq surface (wnn-sync--tamago-check-text surface "表記")
           reading (wnn-sync--tamago-check-text reading "読み")
           hinshi (wnn-sync--tamago-check-text hinshi "品詞"))
     (unless (and (integerp hinshi-no) (>= hinshi-no 0))
       (error "Wnn part-of-speech lookup failed"))
     ;; Searches may fail, but must not mutate anything.
     (let ((matches (wnn-sync--tamago-matches env dictionary-id reading surface hinshi-no)))
       (setq record (wnn-sync-outbox-enqueue "add" reading surface hinshi target))
       (when wnn-sync--origin-begin-function
         (unless (functionp wnn-sync--origin-confirm-function)
           (error "Origin journal callbacks are incomplete"))
         (setq origin-attempt
               (funcall wnn-sync--origin-begin-function
                        (alist-get "change" record nil nil #'equal) env matches)))
       (condition-case failure
           (progn
             (unless matches
               (unless (eql 0 (wnnrpc-add-word env dictionary-id reading surface "" hinshi-no 0))
                 (error "Wnn registration was not confirmed"))
               (setq origin-created t))
             (unless (wnn-sync--tamago-matches env dictionary-id reading surface hinshi-no)
               (error "Registered word could not be found"))
             (wnn-sync--tamago-save env info)
             (when origin-attempt
               (funcall wnn-sync--origin-confirm-function origin-attempt env
                        (wnn-sync--tamago-matches env dictionary-id reading surface hinshi-no)
                        origin-created t))
             (setq record (wnn-sync--mark-local-saved record)))
         ((error quit)
          (message "操作記録を保持しました。ローカル結果は未確認です。自動再登録・送信はしません")
          (signal (car failure) (cdr failure)))))
     (message "ローカルudに登録・保存済み（mariへ未送信）: %s"
              (alist-get "operation_id" (alist-get "change" record nil nil #'equal)
                         nil nil #'equal))
     record)))

;;;###autoload
(defun wnn-sync-toroku-region (start end &optional nth-backend)
  "Register region START..END using Tamago UI and a durable operation record.
Optionally send once after saving; existing registration bindings remain.
With prefix NTH-BACKEND, use the corresponding backend, as egg-toroku-region."
  (interactive "r\nP")
  (wnn-sync-toroku-string (buffer-substring start end) nil nil nil nil nth-backend))

(defun wnn-sync-toroku-string (surface &optional reading guess lang backend nth-backend)
  "Register SURFACE locally, prompting with Tamago helpers as needed.
READING, GUESS, LANG, BACKEND and NTH-BACKEND follow egg-toroku-string.
The input flow is adapted from Tamago/EGG, Copyright PFU LIMITED,
NIIBE Yutaka and KATAYAMA Yoshio; GNU GPL version 2 or later."
  (wnn-sync--with-local-operation
   (unless (and (fboundp 'egg-separate-languages)
		(fboundp 'wnn-word-registration) (fboundp 'wnnrpc-get-dictionary-info))
     (user-error "先にTamagoでWnnを使用できる状態にしてください"))
   (unless (and (stringp wnn-sync-ud-dictionary)
		(string-prefix-p "/" wnn-sync-ud-dictionary)
		(not (file-remote-p wnn-sync-ud-dictionary)))
     (user-error "wnn-sync-ud-dictionaryにサーバー側udの絶対パスを設定してください"))
   (when (string-empty-p surface) (user-error "登録する範囲が空です"))
   (let (egg-mode-hook)
     (egg-separate-languages surface lang)
     (setq lang (egg-get-language 0 surface)
           egg-mode-hook (or (cdr (assq lang its-select-func-alist))
                             (cdr (assq lang its-select-func-default-alist))))
     (while (string-empty-p (or reading ""))
       (setq reading (read-multilingual-string
                      (format (egg-get-message 'register-yomi) surface)
                      guess egg-last-method-name)))
     (egg-separate-languages reading lang)
     (unless backend
       (let ((assigned (egg-assign-backend surface nth-backend)))
         (unless (and assigned (null (cdr assigned)))
           (user-error "Tamagoのバックエンドを特定できません"))
         (setq backend (egg-get-current-backend (caar assigned)))))
     (wnn-sync--after-local-registration
      (wnn-sync--tamago-register backend surface reading)))))


(declare-function wnn-search-environment "egg/wnn" (backend))
(declare-function wnn-get-dictionary-list-with-environment "egg/wnn" (env))

(defun wnn-sync--same-word-p (a b)
  "Return non-nil for the same dictionary/reading/surface/POS in changes A/B."
  (let ((aw (alist-get "word" a nil nil #'equal))
        (bw (alist-get "word" b nil nil #'equal)))
    (cl-every (lambda (key) (equal (alist-get key aw nil nil #'equal)
                                 (alist-get key bw nil nil #'equal)))
              '("dictionary" "reading" "surface" "part_of_speech"))))

(defun wnn-sync--assert-current-local-operation (record)
  "Reject recovery of RECORD if a later same-word operation is in the outbox.
This uses the same timestamp/UUID order as the server.  It cannot detect
changes outside the outbox, or lock out another process during a later RPC."
  (let* ((change (alist-get "change" record nil nil #'equal))
         (id (alist-get "operation_id" change nil nil #'equal))
         (time (alist-get "occurred_at" change nil nil #'equal)))
    (dolist (other (wnn-sync-outbox-records))
      (let* ((oc (alist-get "change" other nil nil #'equal))
             (oid (alist-get "operation_id" oc nil nil #'equal))
             (otime (alist-get "occurred_at" oc nil nil #'equal)))
        (when (and (not (equal id oid)) (wnn-sync--same-word-p change oc)
                   (or (string> otime time)
                       (and (equal otime time) (string> oid id))))
          (user-error "同じ語の後の操作 %s があるため、古い記録の回復を停止しました" oid))))))

(defvar wnn-environments)

(defun wnn-sync--recovery-environment (record backend)
  "Find a unique existing Japanese Wnn environment for RECORD.
Do not use the invoking buffer's conversion settings or open a connection.
If BACKEND is explicit, restrict the search to its existing environment."
  (let ((saved-target (alist-get "local_target" record nil nil #'equal))
        (candidates (if backend
                        (list (wnn-search-environment backend))
                      (and (boundp 'wnn-environments) wnn-environments)))
        matching)
    (dolist (env candidates)
      (when (and (vectorp env) (>= (length env) 7))
        (let ((actual-backend (aref env 4)))
          (when (and (symbolp actual-backend) actual-backend
                     (or (not backend) (eq backend actual-backend))
                     (eq (get actual-backend 'egg-word-registration)
                         'wnn-word-registration)
                     (eq (get actual-backend 'source-language) 'Japanese)
                     (eq (get actual-backend 'converted-language) 'Japanese))
            ;; Dead or incomplete connections cannot identify a recovery target.
            (let ((target (condition-case nil
                              (wnn-sync--tamago-target env)
                            (error nil))))
              (when (and target
                         (cl-every
                          (lambda (key)
                            (equal (alist-get key target nil nil #'equal)
                                   (alist-get key saved-target nil nil #'equal)))
                          '("dictionary_path" "server_host"
                            "server_service" "environment")))
                (push env matching)))))))
    (unless (= (length matching) 1)
      (user-error "記録に一致する既存の日本語Wnn接続を一意に特定できません。先に日本語変換で接続してください"))
    (car matching)))

(defun wnn-sync--recovery-context (record backend)
  "Resolve BACKEND without creating an environment, checking RECORD's target."
  (unless (and (fboundp 'wnn-search-environment)
               (fboundp 'wnn-get-dictionary-list-with-environment))
    (user-error "先にTamagoでWnnへ接続してください"))
  (let* ((env (wnn-sync--recovery-environment record backend))
         (saved-target (alist-get "local_target" record nil nil #'equal)))
    (unless env (user-error "既存のTamago接続がありません。先に日本語変換で接続してください"))
    (let ((target (wnn-sync--tamago-target env)))
      (unless (cl-every
               (lambda (key) (equal (alist-get key target nil nil #'equal)
                                    (alist-get key saved-target nil nil #'equal)))
               '("dictionary_path" "server_host" "server_service" "environment"))
        (user-error "記録の接続先・環境・udと現在のTamago接続が一致しません")))
    (let ((dictionaries (wnn-get-dictionary-list-with-environment env)) matching)
      (unless (listp dictionaries) (error "Cannot read dictionary list"))
      (dolist (info dictionaries)
        (unless (and (vectorp info) (= (length info) 17))
          (error "Unexpected dictionary list response"))
        (when (equal (aref info 9) (alist-get "dictionary_path" saved-target nil nil #'equal))
          (push info matching)))
      (unless (= (length matching) 1)
        (user-error "記録のudを現在の環境で一意に特定できません"))
      ;; Re-read current IDs/modes; never reuse dictionary/file IDs from before restart.
      (list env (wnn-sync--tamago-dictionary env (aref (car matching) 0))))))

;;;###autoload
(defun wnn-sync-recover-local-operation (operation-id &optional retry-missing backend)
  "Recover saved OPERATION-ID locally, preserving the ID, time and change.
An existing word is not added again.  If missing, stop unless RETRY-MISSING
is explicitly non-nil (interactive prefix C-u).  No HTTP or cleanup is done.
Without BACKEND, find the unique existing Japanese Wnn connection matching
the recorded target, independently of the invoking buffer.  With BACKEND,
restrict recovery to its existing environment."
  (interactive
   (list (completing-read
          "回復する操作ID: "
          (mapcar (lambda (record)
                    (alist-get "operation_id" (alist-get "change" record nil nil #'equal)
                               nil nil #'equal))
                  (cl-remove-if-not
                   (lambda (record)
                     (and (eql (alist-get "outbox_version" record nil nil #'equal) 2)
                          (equal (alist-get "local_state" record nil nil #'equal)
                                 "unconfirmed")))
                   (wnn-sync-outbox-records))) nil t)
         (not (null current-prefix-arg))))
  (wnn-sync--with-local-operation
   (unless (wnn-sync--uuid-p operation-id) (user-error "Invalid operation ID"))
   (let ((record (wnn-sync--read-record
                  (expand-file-name (concat operation-id ".json") (wnn-sync--directory)))))
     (unless (memq (alist-get "outbox_version" record nil nil #'equal) '(2 3))
       (user-error "回復はTamago登録用の記録だけが対象です"))
     (if (equal (alist-get "local_state" record nil nil #'equal) "saved")
         (progn (message "この記録は既にローカル保存済みです（再登録・送信なし）") record)
       (unless (equal (alist-get "source" (alist-get "change" record nil nil #'equal)
                                 nil nil #'equal)
                      (or wnn-sync-source (system-name)))
         (user-error "記録の送信元と現在の端末IDが一致しません"))
       (wnn-sync--assert-current-local-operation record)
       (let* ((context (wnn-sync--recovery-context record backend))
              (env (car context))
              (info (cadr context))
              (dictionary-id (aref info 0))
              (word (alist-get "word" (alist-get "change" record nil nil #'equal) nil nil #'equal))
              (reading (wnn-sync--tamago-check-text
			(alist-get "reading" word nil nil #'equal) "読み"))
              (surface (wnn-sync--tamago-check-text
			(alist-get "surface" word nil nil #'equal) "表記"))
              (hinshi (wnn-sync--tamago-check-text
                       (alist-get "part_of_speech" word nil nil #'equal) "品詞"))
              (hinshi-no (wnnrpc-hinshi-number (aref env 0) hinshi)))
         (unless (and (integerp hinshi-no) (>= hinshi-no 0))
           (error "Wnn part-of-speech lookup failed"))
         (let ((matches (wnn-sync--tamago-matches env dictionary-id reading surface hinshi-no)))
           (unless (or matches retry-missing)
             (user-error "語が見つかりません。記録は保持しました。再登録する場合だけC-uで回復してください"))
           ;; Network callbacks may have run while searching.
           (wnn-sync--assert-current-local-operation record)
           (condition-case failure
               (progn
                 (unless matches
                   (unless (eql 0 (wnnrpc-add-word env dictionary-id reading surface "" hinshi-no 0))
                     (error "Wnn re-registration was not confirmed")))
                 (unless (wnn-sync--tamago-matches env dictionary-id reading surface hinshi-no)
                   (error "Recovered word could not be found"))
                 (wnn-sync--assert-current-local-operation record)
                 (wnn-sync--tamago-save env info)
                 (wnn-sync--assert-current-local-operation record)
                 (setq record (wnn-sync--mark-local-saved record)))
             ((error quit)
              (message "回復は未完了です。同じ操作IDの記録を保持しています")
              (signal (car failure) (cdr failure)))))
         (message "同じ操作IDでローカル保存を確認しました（mariへ未送信）: %s" operation-id)
         record)))))

(defun wnn-sync-outbox-recover (&optional retry-missing)
  "Recover this row locally; prefix RETRY-MISSING explicitly permits adding."
  (interactive "P")
  (let ((id (tabulated-list-get-id)))
    (unless id (user-error "この行には操作がありません"))
    (wnn-sync-recover-local-operation id (not (null retry-missing)))))


(defcustom wnn-sync-send-after-registration nil
  "When non-nil, send once after the new Tamago command saves locally.
No retry timer or global Tamago hook is installed.  Errors keep local success
and its record; an explicit send command can retry with the same ID."
  :type 'boolean :group 'wnn-sync)

(defun wnn-sync--validate-receipt (record)
  "Validate the last confirmed server receipt stored in RECORD."
  (let* ((receipt (alist-get "server_receipt" record nil nil #'equal))
         (change (alist-get "change" record nil nil #'equal))
         (status (alist-get "status" receipt nil nil #'equal))
         (aid (alist-get "application_operation_id" receipt nil nil #'equal))
         (op (alist-get "application_operation" receipt nil nil #'equal))
         (base (alist-get "server_url" receipt nil nil #'equal))
         (url (and (stringp base) (url-generic-parse-url base))))
    (wnn-sync--object receipt
                      '("status" "server_url" "checked_at" "sequence"
                        "application_operation_id" "application_operation"))
    (unless (and url (string-prefix-p "https://" base) (string-suffix-p "/" base)
                 (not (string-match-p "[?#[:space:][:cntrl:]\\\\]" base))
                 (stringp (url-host url)) (not (string-empty-p (url-host url)))
                 (not (url-user url)) (not (url-password url)) (not (url-target url))
                 (wnn-sync--timestamp-p (alist-get "checked_at" receipt nil nil #'equal))
                 (integerp (alist-get "sequence" receipt nil nil #'equal))
                 (> (alist-get "sequence" receipt nil nil #'equal) 0)
                 (equal (alist-get "local_state" record nil nil #'equal) "saved")
                 (equal status (alist-get "delivery_state" record nil nil #'equal)))
      (error "Invalid server receipt"))
    (unless
        (cond
         ((equal status "pending") (and (null aid) (null op)))
         ((equal status "applied")
          (and (equal aid (alist-get "operation_id" change nil nil #'equal))
               (equal op (alist-get "operation" change nil nil #'equal))))
         ((equal status "superseded")
          (and (wnn-sync--uuid-p aid)
               (not (equal aid (alist-get "operation_id" change nil nil #'equal)))
               (member op '("add" "delete")))))
      (error "Inconsistent receipt application"))))

(defun wnn-sync--with-server-reply (record reply server-url)
  "Return RECORD with validated REPLY attached, without writing an outbox file."
  (when (memq (alist-get "outbox_version" record nil nil #'equal) '(2 3))
    (let* ((updated (copy-tree record))
           (application (alist-get "application" reply nil nil #'equal))
           (status (alist-get "status" reply nil nil #'equal))
           (pending (equal status "pending"))
           (receipt
            (list (cons "status" status)
                  (cons "server_url" server-url)
                  (cons "checked_at" (wnn-sync--timestamp))
                  (cons "sequence" (alist-get "sequence"
                                             (alist-get "record" reply nil nil #'equal)
                                             nil nil #'equal))
                  (cons "application_operation_id"
                        (unless pending
                          (alist-get "operation_id" application nil nil #'equal)))
                  (cons "application_operation"
                        (unless pending
                          (alist-get "operation" application nil nil #'equal))))))
      (setf (alist-get "outbox_version" updated nil nil #'equal) 3
            (alist-get "delivery_state" updated nil nil #'equal) status
            (alist-get "server_receipt" updated nil nil #'equal) receipt)
      (wnn-sync--validate-record updated)
      updated)))

(defun wnn-sync--record-server-reply (record reply server-url)
  "Persist validated REPLY from SERVER-URL for a local RECORD.
Preserve the operation.  Manual version-1 trial records are unchanged."
  (let ((updated (wnn-sync--with-server-reply record reply server-url)))
    (when updated (wnn-sync--write-new updated record))))

(defun wnn-sync--delivery-label (record)
  "Describe the last confirmed reply, separately from local completion."
  (let ((state (alist-get "delivery_state" record nil nil #'equal)))
    (cond ((equal state "applied") "mari保存済")
          ((equal state "superseded") "新操作有効")
          ((eql (alist-get "outbox_version" record nil nil #'equal) 3) "反映待ち")
          (t "送信待ち"))))

(defun wnn-sync--after-local-registration (record)
  "Optionally send locally saved RECORD once, keeping success on send failure."
  (if (not wnn-sync-send-after-registration)
      record
    (let* ((id (alist-get "operation_id" (alist-get "change" record nil nil #'equal)
                          nil nil #'equal))
           (path (expand-file-name (concat id ".json") (wnn-sync--directory))))
      (condition-case nil
          (progn
            (wnn-sync-send-operation id t)
            (wnn-sync--read-record path))
        ((error quit)
         (message "ローカル登録・保存済み。mariの結果は未確認です。同じIDをsで再送できます: %s"
                  id)
         ;; A committed receipt remains valid if quit arrived just after rename.
         (condition-case nil (wnn-sync--read-record path) (error record)))))))


;; Reading a page does not apply it or advance a durable synchronization position.
(defcustom wnn-sync-fetch-page-size 50
  "Number of history records requested by a single explicit fetch (1 to 100)."
  :type 'integer :group 'wnn-sync)
(defconst wnn-sync--max-sequence 9223372036854775807)
(defconst wnn-sync--max-feed-bytes (* 1024 1024))
(define-error 'wnn-sync-fetch-error "Wnn history fetch failed; applied position unchanged")

(defun wnn-sync--sequence-p (value)
  "Return non-nil for a supported nonnegative history position VALUE."
  (and (integerp value) (<= 0 value wnn-sync--max-sequence)))

(defun wnn-sync--get (endpoint secret &optional callback)
  "GET ENDPOINT with SECRET, verifying TLS and refusing redirects.
With CALLBACK, return a request handle without waiting."
  (let ((url-request-method "GET") (url-request-data nil)
        (url-request-extra-headers
         (list (cons "Accept" "application/json")
               (cons "Authorization"
                     (concat "Basic " (base64-encode-string
                                      (encode-coding-string
                                       (concat wnn-sync-auth-user ":" secret)
                                       'utf-8-unix) t)))))
        (url-request-noninteractive t) (url-max-redirections 0)
        (url-http-attempt-keepalives nil) (url-privacy-level 'paranoid)
        (url-debug nil) (gnutls-verify-error t) (network-security-level 'high))
    (if callback (wnn-sync--retrieve-async endpoint callback)
      (wnn-sync--retrieve endpoint))))

(defun wnn-sync--validate-feed-page (page after limit)
  "Validate PAGE completely against the requested AFTER and LIMIT."
  (wnn-sync--object page '("feed_version" "after" "records" "next_sequence"
                          "latest_sequence" "has_more"))
  (let ((records (alist-get "records" page nil nil #'equal))
        (next (alist-get "next_sequence" page nil nil #'equal))
        (latest (alist-get "latest_sequence" page nil nil #'equal))
        (more (alist-get "has_more" page nil nil #'equal))
        (previous after) (ids (make-hash-table :test #'equal)))
    (unless (and (eql (alist-get "feed_version" page nil nil #'equal) 1)
                 (eql (alist-get "after" page nil nil #'equal) after)
                 (vectorp records) (<= (length records) limit)
                 (wnn-sync--sequence-p next) (wnn-sync--sequence-p latest)
                 (<= after next latest) (memq more '(t :false)))
      (error "Invalid history page metadata"))
    (mapc
     (lambda (record)
       (wnn-sync--object record '("sequence" "recorded_at" "change"))
       (let* ((sequence (alist-get "sequence" record nil nil #'equal))
              (recorded (alist-get "recorded_at" record nil nil #'equal))
              (change (alist-get "change" record nil nil #'equal))
              (id (alist-get "operation_id" change nil nil #'equal)))
         (unless (and (wnn-sync--sequence-p sequence)
                      (< previous sequence) (<= sequence latest)
                      (stringp recorded)
                      (wnn-sync--timestamp-p
                       (replace-regexp-in-string "\\+00:00\\'" "Z" recorded)))
           (error "Invalid history record position or timestamp"))
         ;; Use the existing strict change validator without creating a local record.
         (wnn-sync--validate-record
          (list (cons "outbox_version" 1) (cons "change" change)
                (cons "local_state" "unconfirmed") (cons "delivery_state" "pending")))
         (when (gethash id ids) (error "Repeated operation ID in history page"))
         (puthash id t ids)
         (setq previous sequence)))
     records)
    (unless (and (= next previous)
                 (if (eq more t)
                     (and (= (length records) limit) (< next latest))
                   (= next latest)))
      (error "Inconsistent history continuation"))
    page))

(defun wnn-sync--feed-response (buffer after limit)
  "Read, bound and validate a single JSON history response in BUFFER."
  (with-current-buffer buffer
    (goto-char (point-min))
    (unless (looking-at "HTTP/[0-9.]+ \\([0-9]\\{3\\}\\)\\(?: \\|$\\)")
      (error "Missing HTTP status"))
    (let ((code (string-to-number (match-string 1))) (case-fold-search t))
      (when (memq code '(401 403)) (wnn-sync-forget-password))
      (unless (= code 200)
        (signal 'wnn-sync-fetch-error
                (list (if (= code 409)
                          "取得位置がサーバーの履歴と一致しません。位置は自動変更しません"
                        (format "HTTP %d; applied position unchanged" code)))))
      (unless (re-search-forward "\r?\n\r?\n" nil t) (error "Missing headers"))
      (let* ((start (point))
             (raw (buffer-substring-no-properties start (point-max))))
        (save-excursion
          (goto-char (point-min))
          (unless (re-search-forward
                   "^Content-Type:[ \t]*application/json\\(?:[; \t\r]\\|$\\)" start t)
            (error "Expected application/json")))
        (when (> (string-bytes raw) wnn-sync--max-feed-bytes)
          (error "History response too large"))
        (let ((decoded (decode-coding-string raw 'utf-8-unix))
              (json-object-type 'alist) (json-key-type 'string)
              (json-array-type 'vector) (json-false :false) (json-null :null))
          (unless (and (equal raw (encode-coding-string decoded 'utf-8-unix))
                       ;; Emacs can round-trip undecoded raw bytes; reject them.
                       (cl-every (lambda (char)
                                   (and (<= char #x10ffff)
                                        (not (<= #xd800 char #xdfff))))
                                 decoded))
            (error "Invalid UTF-8 history response"))
          (with-temp-buffer
            (insert decoded)
            (goto-char (point-min))
            (let ((page (json-read)))
              (skip-chars-forward " \t\r\n")
              (unless (eobp) (error "Trailing history response data"))
              (wnn-sync--validate-feed-page page after limit))))))))

(defun wnn-sync--show-changes-page (page server-url)
  "Display checked PAGE from SERVER-URL as received but unapplied history."
  (let ((buffer (get-buffer-create "*Wnn changes*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            (json-encoding-pretty-print t) (json-false :false) (json-null :null))
        (erase-buffer)
        (insert "受信した操作履歴（辞書へ未適用）\n"
                "接続先: " server-url "\n"
                "適用済み位置は更新していません。\n\n"
                (json-encode page) "\n")
        (goto-char (point-min))
        (special-mode)))
    (pop-to-buffer buffer)))

;;;###autoload
(defun wnn-sync-fetch-changes (after &optional limit prompt)
  "Fetch and validate one history page after AFTER, returning the checked page.
LIMIT defaults to `wnn-sync-fetch-page-size'.  With PROMPT, ask for a missing
HTTP password.  Interactive use displays received history.  Do not apply it,
rewrite outbox records or persist any fetched/applied position."
  (interactive (list (read-number "取得位置（初回は0）: " 0) nil t))
  (setq limit (or limit wnn-sync-fetch-page-size))
  (unless (and (wnn-sync--sequence-p after)
               (integerp limit) (<= 1 limit 100))
    (user-error "取得位置は0以上の整数、件数は1〜100で指定してください"))
  (let* ((url (wnn-sync--endpoint))
         (server-url wnn-sync-server-url)
         (secret (wnn-sync--secret url prompt)) buffer)
    (unwind-protect
        (condition-case failure
            (progn
              (setq buffer (wnn-sync--get
                            (format "%schanges?after=%d&limit=%d" server-url after limit)
                            secret))
              (unless (buffer-live-p buffer) (error "No response"))
              (let ((page (wnn-sync--feed-response buffer after limit)))
                (when (called-interactively-p 'interactive)
                  (wnn-sync--show-changes-page page server-url))
                (message "Wnn同期: 履歴%d件取得（辞書へ未適用・適用済み位置の更新なし）"
                         (length (alist-get "records" page nil nil #'equal)))
                page))
          (wnn-sync-fetch-error
           (signal (car failure) (cdr failure)))
          (error
           (signal 'wnn-sync-fetch-error
                   '("履歴の応答は未確認です。適用済み位置は変更していません"))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))


(declare-function wnnrpc-delete-word "egg/wnnrpc" (env dic entry))

(defun wnn-sync--check-change (change)
  "Validate CHANGE without creating or updating an outbox record."
  (wnn-sync--validate-record
   (list (cons "outbox_version" 1) (cons "change" change)
         (cons "local_state" "unconfirmed") (cons "delivery_state" "pending")))
  change)

(defun wnn-sync--latest-change (changes)
  "Return the latest validated same-word operation in CHANGES.
Compare UTC operation time, then UUID.  Accept identical replays; reject
conflicting contents for one ID.  Do not perform I/O or modify CHANGES."
  (unless (and (listp changes) changes) (error "No candidate operations"))
  (let ((ids (make-hash-table :test #'equal)) latest)
    (dolist (change changes)
      (wnn-sync--check-change change)
      (when (and latest (not (wnn-sync--same-word-p latest change)))
        (error "Candidate operations refer to different words"))
      (let* ((id (alist-get "operation_id" change nil nil #'equal))
             (previous (gethash id ids))
             (time (alist-get "occurred_at" change nil nil #'equal)))
        (when (and previous (not (wnn-sync--same-change-p previous change)))
          (error "One operation ID has conflicting contents"))
        (puthash id change ids)
        (when (or (not latest)
                  (string> time (alist-get "occurred_at" latest nil nil #'equal))
                  (and (equal time (alist-get "occurred_at" latest nil nil #'equal))
                       (string> id (alist-get "operation_id" latest nil nil #'equal))))
          (setq latest change))))
    latest))

(defun wnn-sync--delete-candidate (entries external-frequency)
  "Pick one exact-match entry from ENTRIES for a sync deletion.
A sync delete requests absence of all duplicates, including disabled ones.
Delete lower frequency first, then lower local serial.  Unknown negative
frequencies are rejected before mutating any of these entries."
  (let ((ids (make-hash-table :test #'eql)) selected)
    (dolist (entry entries)
      (let ((serial (aref entry 1)) (frequency (aref entry 3))
            (internal (aref entry 5)))
        (unless (and (integerp serial) (>= serial 0) (not (gethash serial ids))
                     (integerp frequency) (>= frequency -1)
                     (or (not external-frequency)
                         (and (integerp internal) (>= internal -1))))
          (error "Invalid serial or unknown frequency; deletion stopped"))
        (puthash serial t ids)
        (when (or (not selected) (< frequency (aref selected 3))
                  (and (= frequency (aref selected 3)) (< serial (aref selected 1))))
          (setq selected entry))))
    selected))

(defun wnn-sync--apply-word-state (change env dictionary-id require-current)
  "Ensure CHANGE's word state in ENV's configured ud, then confirm saving.
CHANGE must already have been selected by the caller.  REQUIRE-CURRENT must
return non-nil while that operation and target remain valid; check it before
mutations and after saving.  Caller must persist pending before invoking this
function, and persist completion/position only after its successful return.
Do not create operations, send HTTP, or write synchronization progress here."
  (wnn-sync--check-change change)
  (unless (and (integerp dictionary-id) (>= dictionary-id 0)
               (functionp require-current))
    (error "Dictionary ID and a current-operation guard are required"))
  (let* ((word (alist-get "word" change nil nil #'equal))
         (reading (wnn-sync--tamago-check-text
                   (alist-get "reading" word nil nil #'equal) "読み"))
         (surface (wnn-sync--tamago-check-text
                   (alist-get "surface" word nil nil #'equal) "表記"))
         (pos (wnn-sync--tamago-check-text
               (alist-get "part_of_speech" word nil nil #'equal) "品詞"))
         (operation (alist-get "operation" change nil nil #'equal))
         (registered 0) (deleted 0) info hinshi origin-attempt)
    (cl-labels
        ((check ()
           (unless (funcall require-current)
             (user-error "採用する操作または接続先が変わりました。適用を停止します"))
           ;; Re-read IDs, path and modes; do not reuse a cached file ID for saving.
           (setq info (wnn-sync--tamago-dictionary env dictionary-id)))
         (matches ()
           (let ((entries (wnn-sync--tamago-matches env dictionary-id reading surface hinshi))
                 (ids (make-hash-table :test #'eql)))
             (dolist (entry entries)
               (let ((serial (aref entry 1)))
                 (unless (and (integerp serial) (>= serial 0) (not (gethash serial ids)))
                   (error "Invalid or duplicate local word serial"))
                 (puthash serial t ids)))
             entries)))
      (check)
      (setq hinshi (wnnrpc-hinshi-number (aref env 0) pos))
      (unless (and (integerp hinshi) (>= hinshi 0))
        (error "Wnn part-of-speech lookup failed"))
      (let ((entries (matches)))
        (if (equal operation "add")
            (progn
              (when wnn-sync--origin-begin-function
                (unless (functionp wnn-sync--origin-confirm-function)
                  (error "Origin journal callbacks are incomplete"))
                (setq origin-attempt
                      (funcall wnn-sync--origin-begin-function change env entries)))
              (unless entries
                (check)
                (unless (eql 0 (wnnrpc-add-word env dictionary-id reading surface "" hinshi 0))
                  (error "Wnn registration result is unconfirmed"))
                (setq registered 1))
              (unless (matches) (error "Registered word was not found")))
          (while entries
            (check)
            (let* ((entry (wnn-sync--delete-candidate entries (>= (aref info 2) 0)))
                   (serial (aref entry 1)) (before (length entries)))
              (unless (eql 0 (wnnrpc-delete-word env dictionary-id serial))
                (error "Wnn deletion result is unconfirmed"))
              (setq deleted (1+ deleted) entries (matches))
              (unless (and (= (length entries) (1- before))
                           (not (cl-find serial entries :key (lambda (x) (aref x 1)))))
                (error "Unexpected dictionary change during deletion"))))
          (when (matches) (error "Deleted word is still present"))))
      (check)
      ;; Also save when a retry finds the desired state already in memory.
      (wnn-sync--tamago-save env info)
      (check)
      (when origin-attempt
        (funcall wnn-sync--origin-confirm-function origin-attempt env (matches)
                 (= registered 1) t)
        (check))
      (list :operation-id (alist-get "operation_id" change nil nil #'equal)
            :dictionary-saved t :registered registered :deleted deleted))))


(defcustom wnn-sync-progress-file
  (locate-user-emacs-file "wnn-sync/progress/state.json")
  "Private local file for receive/application progress, separate from the outbox."
  :type 'file :group 'wnn-sync)
(defconst wnn-sync--max-progress-bytes (* 16 1024 1024))

(defun wnn-sync--validate-progress-identity (identity)
  "Validate the remote account, local source and stable Wnn target in IDENTITY."
  (wnn-sync--object identity '("server_url" "auth_user" "source" "local_target"))
  (let ((wnn-sync-server-url (alist-get "server_url" identity nil nil #'equal))
        (wnn-sync-auth-user (alist-get "auth_user" identity nil nil #'equal))
        (wnn-sync-request-timeout 20))
    (wnn-sync--endpoint))
  (wnn-sync--text (alist-get "source" identity nil nil #'equal) "source" 255)
  (wnn-sync--validate-local-target (alist-get "local_target" identity nil nil #'equal))
  identity)

(defun wnn-sync--progress-identity (target)
  "Snapshot current server/account/source and already checked local TARGET."
  (wnn-sync--validate-progress-identity
   (copy-tree (list (cons "server_url" wnn-sync-server-url)
                    (cons "auth_user" wnn-sync-auth-user)
                    (cons "source" (or wnn-sync-source (system-name)))
                    (cons "local_target" target)))))

(defun wnn-sync--check-history-record (record)
  "Validate one history RECORD without assuming sequence numbers are contiguous."
  (let ((sequence (alist-get "sequence" record nil nil #'equal)))
    (unless (and (wnn-sync--sequence-p sequence) (> sequence 0))
      (error "Invalid history sequence"))
    (wnn-sync--validate-feed-page
     (list (cons "feed_version" 1) (cons "after" (1- sequence))
           (cons "records" (vector record)) (cons "next_sequence" sequence)
           (cons "latest_sequence" sequence) (cons "has_more" :false))
     (1- sequence) 1))
  record)

(defun wnn-sync--word-key (change)
  "Return the stable four-field word identity of validated CHANGE."
  (let ((word (alist-get "word" change nil nil #'equal)))
    (mapcar (lambda (key) (alist-get key word nil nil #'equal))
            '("dictionary" "reading" "surface" "part_of_speech"))))

(defun wnn-sync--validate-progress (state identity)
  "Validate STATE and refuse reuse for a different IDENTITY."
  (wnn-sync--object state '("progress_version" "identity" "applied_sequence" "pending" "words"))
  (wnn-sync--validate-progress-identity (alist-get "identity" state nil nil #'equal))
  (unless (and (eql (alist-get "progress_version" state nil nil #'equal) 1)
               (equal (alist-get "identity" state nil nil #'equal) identity)
               (wnn-sync--sequence-p (alist-get "applied_sequence" state nil nil #'equal)))
    (error "Unsupported progress version, identity mismatch or invalid position"))
  (let ((words (alist-get "words" state nil nil #'equal))
        (pending (alist-get "pending" state nil nil #'equal))
        (keys (make-hash-table :test #'equal)) (ids (make-hash-table :test #'equal)))
    (unless (vectorp words) (error "Progress words must be an array"))
    (cl-labels ((check-id (change)
                  (wnn-sync--check-change change)
                  (let* ((id (alist-get "operation_id" change nil nil #'equal))
                         (old (gethash id ids)))
                    (when (and old (not (wnn-sync--same-change-p old change)))
                      (error "Conflicting operation IDs in progress"))
                    (puthash id change ids))))
      (mapc (lambda (change)
              (check-id change)
              (let ((key (wnn-sync--word-key change)))
                (when (gethash key keys) (error "Duplicate word state in progress"))
                (puthash key change keys))) words)
      (unless (eq pending :null)
        (wnn-sync--object pending '("record" "desired_change"))
        (let* ((record (alist-get "record" pending nil nil #'equal))
               (incoming (alist-get "change" record nil nil #'equal))
               (desired (alist-get "desired_change" pending nil nil #'equal)))
          (wnn-sync--check-history-record record)
          (check-id incoming) (check-id desired)
          (unless (> (alist-get "sequence" record nil nil #'equal)
                     (alist-get "applied_sequence" state nil nil #'equal))
            (error "Pending operation is not after the applied position"))
          (let* ((previous (gethash (wnn-sync--word-key desired) keys))
                 (latest (wnn-sync--latest-change
                          (append (list incoming desired) (when previous (list previous))))))
            (unless (wnn-sync--same-change-p latest desired)
              (error "Pending operation would replace a newer word state")))))))
  state)

(defun wnn-sync--progress-path (&optional create)
  "Validate the local private progress path, creating its directory with CREATE."
  (unless (and (stringp wnn-sync-progress-file) (not (string-empty-p wnn-sync-progress-file))
               (not (file-remote-p wnn-sync-progress-file)))
    (error "Progress must use a local file"))
  (let* ((file (expand-file-name wnn-sync-progress-file))
         (directory (file-name-directory file)))
    (when (file-symlink-p (directory-file-name directory))
      (error "Progress directory must not be a symlink"))
    (when (and create (not (file-exists-p directory)))
      (make-directory directory t)
      (set-file-modes directory #o700))
    (when (file-exists-p directory)
      (let ((attributes (file-attributes directory 'integer)))
        (unless (and (file-directory-p directory)
                     (= (file-attribute-user-id attributes) (user-uid))
                     (= 0 (logand #o077 (file-modes directory))))
          (error "Progress directory must be private and owned by this user"))))
    (when (file-symlink-p file) (error "Progress file must not be a symlink"))
    file))

(defvar wnn-sync--progress-read-cache nil
  "One previously validated progress file: path, exact bytes and private state.")

(defun wnn-sync--copy-progress-value (value)
  "Copy JSON VALUE, including strings and vectors, without sharing mutable data."
  (cond ((stringp value) (copy-sequence value))
        ((consp value) (cons (wnn-sync--copy-progress-value (car value))
                            (wnn-sync--copy-progress-value (cdr value))))
        ((vectorp value) (vconcat (mapcar #'wnn-sync--copy-progress-value value)))
        (t value)))

(defun wnn-sync--read-progress-file (file identity)
  "Read FILE for IDENTITY, returning nil if absent.  Never create or reset it."
  (wnn-sync--validate-progress-identity identity)
  (when (file-symlink-p file) (error "Progress file must not be a symlink"))
  (let ((attributes (file-attributes file 'integer)))
    (when attributes
      (unless (and (file-regular-p file) (= 1 (file-attribute-link-number attributes))
                   (= (file-attribute-user-id attributes) (user-uid))
                   (= #o600 (logand #o777 (file-modes file)))
                   (<= (file-attribute-size attributes) wnn-sync--max-progress-bytes))
        (error "Progress file permissions, type or size are invalid"))
      (let* ((raw (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (buffer-string)))
             (json-object-type 'alist) (json-key-type 'string)
             (json-array-type 'vector) (json-false :false) (json-null :null))
        ;; Always read and compare the real bytes; timestamps alone cannot
        ;; detect another writer.  Permissions/type checks also stay uncached.
        (if (and (<= (string-bytes raw) wnn-sync--max-progress-bytes)
                 (equal file (nth 0 wnn-sync--progress-read-cache))
                 (equal raw (nth 1 wnn-sync--progress-read-cache))
                 (equal identity (alist-get "identity" (nth 2 wnn-sync--progress-read-cache)
                                            nil nil #'equal)))
            (wnn-sync--copy-progress-value (nth 2 wnn-sync--progress-read-cache))
          (let ((decoded (decode-coding-string raw 'utf-8-unix)))
           (unless (and (<= (string-bytes raw) wnn-sync--max-progress-bytes)
                     (equal raw (encode-coding-string decoded 'utf-8-unix))
                     (cl-every (lambda (char) (and (<= char #x10ffff)
                                                  (not (<= #xd800 char #xdfff)))) decoded))
          (error "Progress is not bounded valid UTF-8"))
        (with-temp-buffer
          (insert decoded) (goto-char (point-min))
          (let ((state (json-read)))
            (skip-chars-forward " \t\r\n")
            (unless (eobp) (error "Trailing progress data"))
            (wnn-sync--validate-progress state identity)
            (setq wnn-sync--progress-read-cache
                  (list (copy-sequence file) raw (wnn-sync--copy-progress-value state)))
            state))))))))

(defun wnn-sync--read-progress (identity)
  "Read progress for IDENTITY without creating any files or directories."
  (wnn-sync--read-progress-file (wnn-sync--progress-path) identity))

(defun wnn-sync--with-progress-lock (function)
  "Call FUNCTION with the fixed progress path under an exclusive Emacs file lock."
  (let ((file (wnn-sync--progress-path t)) (create-lockfiles t) acquired)
    (when (file-locked-p file) (user-error "別の処理が同期進捗を使用しています"))
    (unwind-protect
        (progn
          ;; Never prompt to steal or ignore another Emacs's lock.
          (cl-letf (((symbol-function 'ask-user-about-lock)
                     (lambda (&rest _) (user-error "別の処理が同期進捗を使用しています"))))
            (lock-file file))
          (setq acquired (eq (file-locked-p file) t))
          (unless acquired (error "Could not acquire progress lock"))
          (funcall function file))
      (when acquired (unlock-file file)))))

(defun wnn-sync--write-progress (file state previous identity)
  "Atomically replace locked FILE with STATE if PREVIOUS still matches.
Flush the temporary file before rename.  This does not guarantee atomicity
with jserver or survival of every filesystem/hardware power-loss scenario."
  (unless (eq (file-locked-p file) t) (error "Progress update requires its lock"))
  (wnn-sync--validate-progress state identity)
  (unless (equal previous (wnn-sync--read-progress-file file identity))
    (error "Progress changed unexpectedly"))
  (let* ((json-encoding-pretty-print t) (json-null :null) (json-false :false)
         (content (concat (json-encode state) "\n")) temporary)
    (when (> (string-bytes (encode-coding-string content 'utf-8-unix))
             wnn-sync--max-progress-bytes)
      (error "Progress file is too large"))
    (unwind-protect
        (progn
          (setq temporary (make-temp-file
                           (expand-file-name ".progress-" (file-name-directory file)) nil ".tmp"))
          (set-file-modes temporary #o600)
          (let ((coding-system-for-write 'utf-8-unix) (write-region-inhibit-fsync nil))
            (write-region content nil temporary nil 'silent))
          (rename-file temporary file (not (null previous)))
          (setq temporary nil)
          ;; STATE has already passed full validation.  Seed the exact-byte
          ;; cache only after committing it, so the next guard need not parse
          ;; and validate the same checkpoint again.  Every reader still checks
          ;; permissions and compares the actual file bytes, and callers never
          ;; share mutable data with the cached copy.
          (setq wnn-sync--progress-read-cache
                (list (copy-sequence file)
                      (encode-coding-string content 'utf-8-unix)
                      (wnn-sync--copy-progress-value state)))
          state)
      (when (and temporary (file-exists-p temporary)) (delete-file temporary)))))

(defun wnn-sync--same-history-record-p (a b)
  "Compare validated history records A and B independently of JSON key order."
  (and (eql (alist-get "sequence" a nil nil #'equal) (alist-get "sequence" b nil nil #'equal))
       (equal (alist-get "recorded_at" a nil nil #'equal) (alist-get "recorded_at" b nil nil #'equal))
       (wnn-sync--same-change-p (alist-get "change" a nil nil #'equal)
                                (alist-get "change" b nil nil #'equal))))

(defun wnn-sync--progress-run-one (identity after record desired apply-function require-current)
  "Persist pending, apply one validated RECORD's DESIRED state, then checkpoint.
AFTER must match saved progress.  Caller must supply the first record of a
page validated for that position; this function cannot prove feed membership.
APPLY-FUNCTION takes the chosen change and REQUIRE-CURRENT guard, and must
return the dictionary-save confirmation from `wnn-sync--apply-word-state'.
Keep the lock throughout application.  Before the completion rename, failures
leave pending.  Reread progress after an uncertain outcome: the completion
rename may already have committed the word state and applied sequence."
  (wnn-sync--validate-progress-identity identity)
  (wnn-sync--check-history-record record)
  (wnn-sync--check-change desired)
  (unless (and (wnn-sync--sequence-p after) (functionp apply-function)
               (functionp require-current))
    (error "Position, application callback and guard are required"))
  (wnn-sync--with-progress-lock
   (lambda (file)
     (let* ((previous (wnn-sync--read-progress-file file identity))
            (state (or (copy-tree previous t)
                       (list (cons "progress_version" 1) (cons "identity" (copy-tree identity))
                             (cons "applied_sequence" 0) (cons "pending" :null) (cons "words" []))))
            (pending (alist-get "pending" state nil nil #'equal))
            (sequence (alist-get "sequence" record nil nil #'equal)))
       (unless (and (= after (alist-get "applied_sequence" state nil nil #'equal))
                    (> sequence after))
         (user-error "適用位置が変わっています。進捗を読み直してください"))
       (unless (eq pending :null)
         (unless (wnn-sync--same-history-record-p
                  record (alist-get "record" pending nil nil #'equal))
           (user-error "未完了の操作を飛ばすことはできません"))
         (unless (wnn-sync--same-change-p
                  desired (wnn-sync--latest-change
                           (list desired (alist-get "desired_change" pending nil nil #'equal))))
           (error "Cannot resume with an older desired operation")))
       (setf (alist-get "pending" state nil nil #'equal)
             (list (cons "record" (copy-tree record)) (cons "desired_change" (copy-tree desired))))
       ;; Complete schema/newness checks happen before any dictionary request.
       (wnn-sync--write-progress file state previous identity)
       (unless (funcall require-current) (user-error "採用する操作が変わりました。処理中の記録を保持します"))
       (let ((proof (funcall apply-function (copy-tree desired) require-current)))
         (unless (and (eq (plist-get proof :dictionary-saved) t)
                      (equal (plist-get proof :operation-id)
                             (alist-get "operation_id" desired nil nil #'equal)))
           (error "Dictionary save was not confirmed for the desired operation")))
       (unless (funcall require-current) (user-error "採用する操作が変わりました。処理中の記録を保持します"))
       (let* ((completed (copy-tree state t))
              (key (wnn-sync--word-key desired))
              (words (cl-remove-if (lambda (change) (equal key (wnn-sync--word-key change)))
                                   (append (alist-get "words" completed nil nil #'equal) nil))))
         (setf (alist-get "words" completed nil nil #'equal) (vconcat words (list (copy-tree desired)))
               (alist-get "pending" completed nil nil #'equal) :null
               (alist-get "applied_sequence" completed nil nil #'equal) sequence)
         (wnn-sync--write-progress file completed state identity))))))


(defcustom wnn-sync-receive-backend 'wnn-backend-Japanese
  "Existing Japanese Wnn backend used for receiving, independent of buffers.
Do not open a connection automatically.  Progress is bound to its stable
server, environment and dictionary identity, rather than this symbol's name."
  :type 'symbol :group 'wnn-sync)

(defun wnn-sync--receive-context ()
  "Resolve the configured existing Japanese Wnn connection and writable ud."
  (unless (and (symbolp wnn-sync-receive-backend) wnn-sync-receive-backend
               (fboundp 'wnn-search-environment))
    (user-error "受信用の日本語Wnnバックエンドと既存の接続が必要です"))
  (let ((env (wnn-search-environment wnn-sync-receive-backend)))
    (unless env (user-error "先にTamagoで日本語変換し、Wnnへ接続してください"))
    (wnn-sync--recovery-context
     (list (cons "local_target" (wnn-sync--tamago-target env)))
     wnn-sync-receive-backend)))

(defun wnn-sync--receive-desired (record state identity)
  "Select RECORD's word state from STATE and this host's durable outbox.
Version 1 trial records are intents without local registration proof; include
them in ordering but never mark them saved or delivered here.  Version 2/3
registrations require a matching target and confirmed local save first."
  (let* ((incoming (alist-get "change" record nil nil #'equal))
         (candidates (list incoming))
         (pending (alist-get "pending" state nil nil #'equal))
         (source (alist-get "source" identity nil nil #'equal))
         (target (alist-get "local_target" identity nil nil #'equal)))
    (when (and pending (not (eq pending :null)))
      (unless (wnn-sync--same-history-record-p
               record (alist-get "record" pending nil nil #'equal))
        (user-error "未完了の受信操作と履歴が一致しません。進捗は保持します"))
      (push (alist-get "desired_change" pending nil nil #'equal) candidates))
    (mapc (lambda (change)
            (when (wnn-sync--same-word-p incoming change) (push change candidates)))
          (alist-get "words" state nil nil #'equal))
    (dolist (local (wnn-sync-outbox-records))
      (let ((change (alist-get "change" local nil nil #'equal)))
        (when (and (equal source (alist-get "source" change nil nil #'equal))
                   (wnn-sync--same-word-p incoming change))
          (unless (eql (alist-get "outbox_version" local nil nil #'equal) 1)
            (unless (equal target (alist-get "local_target" local nil nil #'equal))
              (user-error "同じ語のローカル操作の接続先が異なります。受信を停止しました"))
            (unless (equal (alist-get "local_state" local nil nil #'equal) "saved")
              (user-error "同じ語に保存未確認のローカル登録があります。outboxで回復してから再試行してください")))
          (push change candidates))))
    (wnn-sync--latest-change candidates)))

;;;###autoload
(defun wnn-sync-receive-one (&optional prompt)
  "Fetch and apply at most one history record, then persist its position.
Use the configured existing Wnn backend, independent of the current buffer.
Keep all outbox records and their delivery states; never send a POST or create
a new operation.  PROMPT permits asking for the HTTP password.  An interrupted
pending record is retried at the same position.  This is an opt-in command:
loading the library does not receive or change any dictionary."
  (interactive (list t))
  (wnn-sync--with-local-operation
   (let* ((context (wnn-sync--receive-context))
          (env (car context))
          (identity (wnn-sync--progress-identity (wnn-sync--tamago-target env)))
          (file (wnn-sync--progress-path))
          (outbox (wnn-sync--directory))
          (before (wnn-sync--read-progress identity))
          (after (or (alist-get "applied_sequence" before nil nil #'equal) 0))
          (page (wnn-sync-fetch-changes after 1 prompt)))
     (wnn-sync--apply-received-page context identity file outbox before page))))

(defun wnn-sync--apply-received-page (context identity file outbox before page)
  "Apply validated PAGE using CONTEXT and the unchanged BEFORE state.
Shared by blocking and asynchronous receivers.  Never perform HTTP here."
  (let ((env (car context)) (info (cadr context))
        (after (or (alist-get "applied_sequence" before nil nil #'equal) 0)))
    ;; Revalidate even when called from Lisp or when a transport is substituted.
    (wnn-sync--validate-feed-page page after 1)
    (cl-labels
        ((check-context ()
           (unless (and (equal file (wnn-sync--progress-path))
                        (equal outbox (wnn-sync--directory))
                        (equal identity (wnn-sync--progress-identity
                                         (wnn-sync--tamago-target env)))
                        (let ((current (wnn-sync--receive-context)))
                          (and (eq env (car current))
                               (equal (aref info 0) (aref (cadr current) 0)))))
             (user-error "同期設定またはWnn接続が変わりました。進捗を保持して停止します"))))
      (check-context)
      (unless (equal before (wnn-sync--read-progress identity))
        (user-error "取得中に同期進捗が変わりました。読み直してください"))
      (let ((records (alist-get "records" page nil nil #'equal)))
        (if (= (length records) 0)
            (progn
              (when (and before (not (eq :null (alist-get "pending" before nil nil #'equal))))
                (user-error "未完了の操作が履歴にありません。進捗を保持して停止します"))
              (unless wnn-sync--quiet
                (message "Wnn同期: 未受信の履歴はありません（適用位置%d）" after))
              (list :status 'empty :applied-sequence after))
          (let* ((record (aref records 0))
                 (desired (wnn-sync--receive-desired record before identity))
                 (guard
                  (lambda ()
                    (check-context)
                    (wnn-sync--same-change-p
                     desired (wnn-sync--receive-desired
                              record (wnn-sync--read-progress identity) identity))))
                 (completed
                  (wnn-sync--progress-run-one
                   identity after record desired
                   (lambda (change require-current)
                     (wnn-sync--apply-word-state change env (aref info 0) require-current))
                   guard)))
            (unless wnn-sync--quiet
              (message "Wnn同期: 履歴1件を照合・保存しました（適用位置%d）"
                       (alist-get "applied_sequence" completed nil nil #'equal)))
            (list :status 'applied
                  :applied-sequence (alist-get "applied_sequence" completed nil nil #'equal)
                  :operation-id (alist-get "operation_id" desired nil nil #'equal)
                  :has-more (eq t (alist-get "has_more" page nil nil #'equal)))))))))


(defcustom wnn-sync-max-operations-per-run 100
  "Maximum sends and maximum received records in one sync run.
A remaining backlog is reported; run the command again to continue."
  :type 'integer :group 'wnn-sync)
(defvar wnn-sync-last-result nil "Redacted summary of the last completed sync run.")
(defvar wnn-sync--running nil)

(defun wnn-sync--batch-outbox (identity directory)
  "Classify DIRECTORY's records for the current scope in IDENTITY.
Never send legacy intents without a target automatically.  A confirmed
receipt is historical, so it skips a POST but never skips inbound history."
  (let ((wnn-sync-outbox-directory directory)
        candidates (confirmed 0) (manual 0) (unconfirmed 0) (foreign 0) (mismatch 0))
    (dolist (record (reverse (wnn-sync-outbox-records)))
      (let ((change (alist-get "change" record nil nil #'equal)))
        (cond
         ((not (equal (alist-get "source" identity nil nil #'equal)
                      (alist-get "source" change nil nil #'equal))) (cl-incf foreign))
         ((eql 1 (alist-get "outbox_version" record nil nil #'equal)) (cl-incf manual))
         ((not (equal (alist-get "local_target" identity nil nil #'equal)
                      (alist-get "local_target" record nil nil #'equal))) (cl-incf mismatch))
         ((not (equal "saved" (alist-get "local_state" record nil nil #'equal)))
          (cl-incf unconfirmed))
         ((and (eql 3 (alist-get "outbox_version" record nil nil #'equal))
               (member (alist-get "delivery_state" record nil nil #'equal) '("applied" "superseded"))
               (equal (alist-get "server_url" identity nil nil #'equal)
                      (alist-get "server_url" (alist-get "server_receipt" record nil nil #'equal)
                                 nil nil #'equal)))
          (cl-incf confirmed))
         (t (push record candidates)))))
    (list :candidates (nreverse candidates) :confirmed confirmed :manual manual
          :unconfirmed unconfirmed :foreign foreign :target-mismatch mismatch)))

(defun wnn-sync--show-sync-result (result)
  "Display redacted RESULT without operation bodies, raw errors or credentials."
  (let ((buffer (get-buffer-create "*Wnn sync*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Wnn手動同期: %s\n\n"
                        (pcase (plist-get result :status)
                          ('done "今回確認した範囲は同期済み")
                          ('interrupted "中断・記録は保持")
                          ('failed "停止・記録は保持")
                          (_ "残っている作業があります"))))
        (insert (format "今回の送信: 反映済み%d、新しい操作が有効%d、受付済み・サーバー適用待ち%d\n"
                        (plist-get result :sent) (plist-get result :superseded)
                        (plist-get result :accepted-pending)))
        (insert (format "今回の受信・保存: %d件\n適用済み位置: %s\n"
                        (plist-get result :received) (plist-get result :position)))
        (insert (format "送信待ち: %s件\nローカル保存未確認: %s件\n"
                        (plist-get result :send-remaining) (plist-get result :unconfirmed)))
        (insert (format "旧形式の手動確認記録: %s件\n別sourceの記録: %s件\n接続先が違う記録: %s件\n"
                        (plist-get result :manual) (plist-get result :foreign)
                        (plist-get result :target-mismatch)))
        (when (plist-get result :pending-sequence)
          (insert (format "適用未完了の履歴: %s\n" (plist-get result :pending-sequence))))
        (unless (plist-get result :receive-complete)
          (insert "受信完了は未確認です。次の実行で保存済み位置から再開します。\n"))
        (when (plist-get result :limited)
          (insert "今回の件数上限に達しました。次の実行で続けられます。\n"))
        (when (plist-get result :error)
          (insert (format "停止した処理: %s（%s）\n"
                          (plist-get result :phase) (plist-get result :error))))
        (when (plist-get result :failed-operation-id)
          (insert (format "送信中だった操作ID: %s\n" (plist-get result :failed-operation-id))))
        (insert "\n旧形式・別source・接続先不一致・保存未確認の記録は、自動送信していません。\n")
        (insert "すべての操作記録を保持しています。再実行は同じ操作ID・保存済み位置から行います。\n")
        (goto-char (point-min))
        (special-mode)))
    (pop-to-buffer buffer)))

;;;###autoload
(defun wnn-sync-now (&optional prompt)
  "Send pending registrations, receive history and summarize the manual run.
PROMPT allows asking for the HTTP password, at most once during this run.
Never automatically recover an unconfirmed registration, send a targetless
legacy intent, delete records, change bindings or install a timer.  Stop on
an error; preserve every receipt and progress already committed.  Return a
redacted plist, also saved in `wnn-sync-last-result'.  Interactive use displays
that summary.  Each phase is bounded by `wnn-sync-max-operations-per-run'."
  (interactive (list t))
  (wnn-sync--with-local-operation
   (when wnn-sync--running (user-error "Wnn同期は既に実行中です"))
   (let ((wnn-sync--running t)
         (result (list :status 'failed :sent 0 :superseded 0 :accepted-pending 0
                       :received 0 :position 'unknown :send-remaining 'unknown
                       :manual 'unknown :unconfirmed 'unknown :foreign 'unknown
                       :target-mismatch 'unknown :receive-complete nil :limited nil
                       :pending-sequence nil :phase 'preflight :error nil :failed-operation-id nil))
         identity file directory env dictionary-id initial-context
         (wnn-sync-vault--capture (called-interactively-p 'interactive))
         (wnn-sync-vault--entered nil)
         secret-ready secret-value
         (original-secret (symbol-function 'wnn-sync--secret)))
     (cl-labels
      ((check-session ()
         (unless (and (equal file (wnn-sync--progress-path))
                      (equal directory (wnn-sync--directory))
                      (equal identity (wnn-sync--progress-identity
                                       (wnn-sync--tamago-target env)))
                      (let ((context (wnn-sync--receive-context)))
                        (and (eq env (car context))
                             (equal dictionary-id (aref (cadr context) 0)))))
           (user-error "同期中に設定または接続が変わりました")))
       (stop (failure)
         ;; Do not retain raw error text: transport errors can contain secrets.
         (setf (plist-get result :error) (car failure)
               (plist-get result :status) (if (eq (car failure) 'quit) 'interrupted 'failed))))
      (condition-case failure
          (progn
            (unless (and (integerp wnn-sync-max-operations-per-run)
                         (<= 1 wnn-sync-max-operations-per-run 10000))
              (user-error "同期の件数上限は1〜10000で指定してください"))
            (setq initial-context (wnn-sync--receive-context)
                  env (car initial-context) dictionary-id (aref (cadr initial-context) 0)
                  identity (wnn-sync--progress-identity (wnn-sync--tamago-target env))
                  file (wnn-sync--progress-path) directory (wnn-sync--directory))
            ;; Refuse mismatched or corrupt progress before any POST.
            (wnn-sync--read-progress-file file identity)
            (let* ((snapshot (wnn-sync--batch-outbox identity directory))
                   (candidates (plist-get snapshot :candidates))
                   (limit wnn-sync-max-operations-per-run))
              (cl-letf (((symbol-function 'wnn-sync--secret)
                         (lambda (url allow-prompt)
                           (check-session)
                           (unless (and (equal (url-host url) (url-host (wnn-sync--endpoint)))
                                        (equal (url-port url) (url-port (wnn-sync--endpoint))))
                             (user-error "認証の接続先が変わりました"))
                           (unless secret-ready
                             (setq secret-value (funcall original-secret url allow-prompt))
                             (check-session)
                             (setq secret-ready t))
                           secret-value)))
                       (setf (plist-get result :phase) 'sending)
                       (when (> (length candidates) limit) (setf (plist-get result :limited) t))
                       (dolist (record (cl-subseq candidates 0 (min limit (length candidates))))
			 (check-session)
			 (let ((id (alist-get "operation_id" (alist-get "change" record nil nil #'equal)
					      nil nil #'equal)))
			   (setf (plist-get result :failed-operation-id) id)
			   (let* ((reply (wnn-sync-send-operation id prompt))
				  (status (alist-get "status" reply nil nil #'equal)))
			     (cl-incf (plist-get result (cond ((equal status "applied") :sent)
							      ((equal status "superseded") :superseded)
							      (t :accepted-pending)))))
			   (setf (plist-get result :failed-operation-id) nil)))
                       (setf (plist-get result :phase) 'receiving)
                       (let ((count 0))
			 (while (and (< count limit) (not (plist-get result :receive-complete)))
			   (check-session)
			   (let ((received (wnn-sync-receive-one prompt)))
			     (if (eq (plist-get received :status) 'empty)
				 (setf (plist-get result :receive-complete) t)
                               (cl-incf count)
                               (cl-incf (plist-get result :received))
                               (unless (plist-get received :has-more)
				 (setf (plist-get result :receive-complete) t)))))
			 (unless (plist-get result :receive-complete) (setf (plist-get result :limited) t)))
                       (check-session)
                       (setf (plist-get result :phase) 'complete
			     (plist-get result :status) 'done))))
        (error (stop failure))
        (quit (stop failure)))
      ;; Always reread durable state; even an interrupted completion rename may
      ;; have committed.  Use captured paths, never changed live settings.
      (when identity
        (condition-case failure
            (let* ((state (wnn-sync--read-progress-file file identity))
                   (pending (alist-get "pending" state nil nil #'equal)))
              (setf (plist-get result :position)
                    (or (alist-get "applied_sequence" state nil nil #'equal) 0)
                    (plist-get result :pending-sequence)
                    (when (and pending (not (eq pending :null)))
                      (alist-get "sequence" (alist-get "record" pending nil nil #'equal) nil nil #'equal))
                    (plist-get result :send-remaining) 'unknown)
              (let ((outbox (wnn-sync--batch-outbox identity directory)))
                (setf (plist-get result :send-remaining) (length (plist-get outbox :candidates)))
                (dolist (key '(:manual :unconfirmed :foreign :target-mismatch))
                  (setf (plist-get result key) (plist-get outbox key))))
              (when (and (eq (plist-get result :status) 'done)
                         (or (not (plist-get result :receive-complete))
                             (plist-get result :pending-sequence)
                             (> (+ (plist-get result :send-remaining) (plist-get result :manual)
                                   (plist-get result :unconfirmed) (plist-get result :foreign)
                                   (plist-get result :target-mismatch)) 0)))
                (setf (plist-get result :status) 'incomplete)))
          (error (unless (plist-get result :error)
                   (setf (plist-get result :phase) 'summary) (stop failure)))
          (quit (stop failure))))
      (setq wnn-sync-last-result (copy-tree result))
      (message "Wnn同期: %s、送信%d件・受信%d件、適用位置%s"
               (plist-get result :status)
               (+ (plist-get result :sent) (plist-get result :superseded)
                  (plist-get result :accepted-pending))
               (plist-get result :received) (plist-get result :position))
      (when wnn-sync-vault--capture
        (wnn-sync-vault--offer result)
        (wnn-sync--show-sync-result result))
      result))))

(cl-defstruct (wnn-sync--run (:constructor wnn-sync--make-run))
  "Private async state; no passwords, raw errors or persistent file handles."
  active busy identity env dictionary-id file directory expected remaining
  limit phase timer request record reply page result owner stop-reason)

(define-error 'wnn-sync-context-error "Wnn synchronization context changed")
(define-error 'wnn-sync-auth-error "Wnn HTTP authentication rejected")

(defun wnn-sync--async-check (run)
  "Verify RUN still owns the same connection, configuration and progress."
  (unless (and (eq run wnn-sync--async-run) (wnn-sync--run-active run)
               (equal (wnn-sync--run-file run) (wnn-sync--progress-path))
               (equal (wnn-sync--run-directory run) (wnn-sync--directory))
               (equal (wnn-sync--run-identity run)
                      (wnn-sync--progress-identity
                       (wnn-sync--tamago-target (wnn-sync--run-env run))))
               (let ((context (wnn-sync--receive-context)))
                 (and (eq (car context) (wnn-sync--run-env run))
                      (equal (aref (cadr context) 0) (wnn-sync--run-dictionary-id run))))
               (equal (wnn-sync--run-expected run)
                      (wnn-sync--read-progress-file
                       (wnn-sync--run-file run) (wnn-sync--run-identity run)))
               ;; Context lookup may itself have dispatched network callbacks.
               (eq run wnn-sync--async-run) (wnn-sync--run-active run))
    (signal 'wnn-sync-context-error nil)))

(defun wnn-sync--async-finish (run status &optional failure)
  "Stop RUN, retain durable records and publish only a redacted summary."
  (when (wnn-sync--run-active run)
    (setf (wnn-sync--run-active run) nil)
    (when (wnn-sync--run-timer run) (cancel-timer (wnn-sync--run-timer run)))
    (when (wnn-sync--run-request run)
      (wnn-sync--request-cancel (wnn-sync--run-request run)))
    (setf (wnn-sync--run-timer run) nil (wnn-sync--run-request run) nil
          (wnn-sync--run-page run) nil (wnn-sync--run-reply run) nil
          (wnn-sync--run-record run) nil (wnn-sync--run-remaining run) nil)
    (let ((result (wnn-sync--run-result run)))
      (setf (plist-get result :status) status (plist-get result :error) failure
            (plist-get result :finished-at) (float-time))
      (condition-case nil
          (let* ((state (wnn-sync--read-progress-file
                         (wnn-sync--run-file run) (wnn-sync--run-identity run)))
                 (pending (alist-get "pending" state nil nil #'equal))
                 (outbox (wnn-sync--batch-outbox
                          (wnn-sync--run-identity run) (wnn-sync--run-directory run))))
            (setf (plist-get result :position)
                  (or (alist-get "applied_sequence" state nil nil #'equal) 0)
                  (plist-get result :pending-sequence)
                  (when (and pending (not (eq pending :null)))
                    (alist-get "sequence" (alist-get "record" pending nil nil #'equal) nil nil #'equal))
                  (plist-get result :send-remaining) (length (plist-get outbox :candidates)))
            (dolist (key '(:manual :unconfirmed :foreign :target-mismatch))
              (setf (plist-get result key) (plist-get outbox key)))
            (when (and (eq status 'done)
                       (or (not (plist-get result :receive-complete))
                           (plist-get result :pending-sequence)
                           (> (+ (plist-get result :send-remaining) (plist-get result :manual)
                                 (plist-get result :unconfirmed) (plist-get result :foreign)
                                 (plist-get result :target-mismatch)) 0)))
              (setf (plist-get result :status) 'incomplete)))
        ((error quit)
         (setf (plist-get result :status) 'failed (plist-get result :error) 'summary-error)))
      ;; A dropped network must not require a new password before automatic
      ;; recovery.  A rejected credential does, and remains scoped to its URL.
      (when (and (eq (plist-get result :status) 'failed)
                 (eq failure 'wnn-sync-auth-error))
        (wnn-sync-forget-password))
      (setq wnn-sync-last-result (copy-tree result))
      (when (eq run wnn-sync--async-run)
        (setq wnn-sync--async-run nil))
      (wnn-sync--auto-completed run result)
      (unless (wnn-sync--run-owner run)
       (message "Wnn非同期同期: %s、送信%d件・受信%d件、適用位置%s"
               (plist-get result :status)
               (+ (plist-get result :sent) (plist-get result :superseded)
                  (plist-get result :accepted-pending))
               (plist-get result :received) (plist-get result :position))))))

(defun wnn-sync--preempt-async ()
  "Give a foreground operation priority over an async HTTP wait."
  (when wnn-sync--async-run
    (if (wnn-sync--run-busy wnn-sync--async-run)
        (user-error "Wnn同期が1件を保存中です。完了後に再実行してください")
      (wnn-sync--async-finish wnn-sync--async-run 'interrupted 'foreground-operation))))

(defun wnn-sync-cancel ()
  "Cancel asynchronous synchronization, retaining outbox and progress."
  (interactive)
  (when wnn-sync--async-run
    (when (wnn-sync--run-busy wnn-sync--async-run)
      (user-error "Wnn同期が1件を保存中です。完了後に停止してください"))
    (wnn-sync--async-finish wnn-sync--async-run 'interrupted 'cancelled)))

(defun wnn-sync--async-schedule (run)
  "Schedule one short continuation for RUN and return to the event loop."
  (when (wnn-sync--run-active run)
    (setf (wnn-sync--run-timer run) (run-at-time 0 nil #'wnn-sync--async-step run))))

(defun wnn-sync--async-http-result (run kind status buffer)
  "Validate RUN's HTTP response without doing any dictionary mutation."
  (when (wnn-sync--run-active run)
    (condition-case failure
        (progn
          ;; URL callbacks can run inside Tamago's own RPC wait.  Parse only;
          ;; the scheduled local unit rechecks connection/progress before IO.
          (unless (eq run wnn-sync--async-run) (signal 'wnn-sync-context-error nil))
          (setf (wnn-sync--run-request run) nil)
          (if (not (eq status 'response))
              (wnn-sync--async-finish run 'failed status)
            (with-current-buffer buffer
              (save-excursion
                (goto-char (point-min))
                (when (looking-at "HTTP/[0-9.]+ \\(?:401\\|403\\)\\(?: \\|$\\)")
                  (signal 'wnn-sync-auth-error nil))))
            (if (eq kind 'send)
                (setf (wnn-sync--run-reply run)
                      (wnn-sync--response buffer (wnn-sync--run-record run))
                      (wnn-sync--run-phase run) 'send-commit)
              (setf (wnn-sync--run-page run)
                    (wnn-sync--feed-response
                     buffer (or (alist-get "applied_sequence" (wnn-sync--run-expected run)
                                            nil nil #'equal) 0) 1)
                    (wnn-sync--run-phase run) 'receive-apply))
            (wnn-sync--async-schedule run)))
      (error (wnn-sync--async-finish run 'failed (car failure)))
      (quit (wnn-sync--async-finish run 'interrupted 'quit)))))

(defun wnn-sync--async-http (run kind)
  "Start one authenticated request for RUN, using existing HTTP policy."
  (when (and (wnn-sync--run-owner run) (not (wnn-sync--auto-auth-ready-p)))
    (signal 'wnn-sync-auth-error nil))
  (let* ((url (wnn-sync--endpoint))
         (secret (wnn-sync--remember-secret #'wnn-sync--secret url nil))
         ;; Do not capture this lexical scope: it contains SECRET.
         (callback (apply-partially #'wnn-sync--async-http-result run kind))
         (server (alist-get "server_url" (wnn-sync--run-identity run) nil nil #'equal))
         request)
    ;; A secret provider can run Lisp.  Check again before sending it anywhere.
    (wnn-sync--async-check run)
    (setq request
          (if (eq kind 'send)
              (wnn-sync--post (concat server "changes")
                              (alist-get "change" (wnn-sync--run-record run) nil nil #'equal)
                              secret callback)
            (wnn-sync--get
             (format "%schanges?after=%d&limit=1" server
                     (or (alist-get "applied_sequence" (wnn-sync--run-expected run)
                                    nil nil #'equal) 0)) secret callback)))
    ;; Immediate cached responses have already scheduled their continuation.
    (when (and (wnn-sync--run-active run) (wnn-sync--request-active request))
      (setf (wnn-sync--run-request run) request))))

(defun wnn-sync--async-step (run)
  "Advance RUN by one HTTP start, receipt commit or dictionary/save unit."
  (when (wnn-sync--run-active run)
    (if (or (wnn-sync--run-busy run) wnn-sync--rpc-busy
            (and (wnn-sync--run-owner run) (not (wnn-sync--auto-idle-ready-p))))
        ;; An immediate HTTP callback can schedule a timer before the starter
        ;; has unwound.  Do not reenter that unit or overwrite its request.
        (progn
          (setf (plist-get (wnn-sync--run-result run) :waiting)
                (if wnn-sync--rpc-busy 'rpc 'idle)
                (wnn-sync--run-timer run)
                (run-at-time (if (wnn-sync--run-owner run) 1 0.05)
                             nil #'wnn-sync--async-step run)))
      (setf (plist-get (wnn-sync--run-result run) :waiting) nil)
      (setf (wnn-sync--run-timer run) nil (wnn-sync--run-busy run) t)
      (unwind-protect
          (condition-case failure
              (let ((result (wnn-sync--run-result run))
                    (wnn-sync--quiet (wnn-sync--run-owner run)))
		(when wnn-sync--local-operation (signal 'wnn-sync-context-error nil))
		(wnn-sync--async-check run)
		(pcase (wnn-sync--run-phase run)
                  ('sending
                   (if (wnn-sync--run-remaining run)
                       (let* ((record (pop (wnn-sync--run-remaining run)))
                              (id (alist-get "operation_id" (alist-get "change" record nil nil #'equal)
                                             nil nil #'equal)))
			 (unless (equal record (wnn-sync--read-record
						(expand-file-name (concat id ".json")
                                                                  (wnn-sync--run-directory run))))
                           (signal 'wnn-sync-context-error nil))
			 (setf (wnn-sync--run-record run) record
                               (plist-get result :phase) 'sending
                               (plist-get result :failed-operation-id) id)
			 (wnn-sync--async-http run 'send))
                     (setf (wnn-sync--run-phase run) 'receiving)
                     (wnn-sync--async-schedule run)))
                  ('send-commit
                   (let* ((record (wnn-sync--run-record run))
                          (id (alist-get "operation_id" (alist-get "change" record nil nil #'equal)
					 nil nil #'equal))
                          (reply (wnn-sync--run-reply run))
                          (status (alist-get "status" reply nil nil #'equal)))
                     (unless (equal record (wnn-sync--read-record
                                            (expand-file-name (concat id ".json")
                                                              (wnn-sync--run-directory run))))
                       (signal 'wnn-sync-context-error nil))
                     (wnn-sync--record-server-reply
                      record reply (alist-get "server_url" (wnn-sync--run-identity run) nil nil #'equal))
                     (cl-incf (plist-get result (cond ((equal status "applied") :sent)
                                                      ((equal status "superseded") :superseded)
                                                      (t :accepted-pending))))
                     (setf (plist-get result :failed-operation-id) nil
                           (wnn-sync--run-record run) nil (wnn-sync--run-reply run) nil
                           (wnn-sync--run-phase run) 'sending)
                     (wnn-sync--async-schedule run)))
                  ('receiving
                   (setf (plist-get result :phase) 'receiving)
                   (wnn-sync--async-http run 'receive))
                  ('receive-apply
                   (let* ((started (float-time))
                          (received
                           (wnn-sync--apply-received-page
                            (list (wnn-sync--run-env run)
                                  (wnn-sync--tamago-dictionary
                                   (wnn-sync--run-env run) (wnn-sync--run-dictionary-id run)))
                            (wnn-sync--run-identity run) (wnn-sync--run-file run)
                            (wnn-sync--run-directory run) (wnn-sync--run-expected run)
                            (wnn-sync--run-page run))))
                     (setf (plist-get result :max-local-seconds)
                           (max (plist-get result :max-local-seconds) (- (float-time) started))
                           (wnn-sync--run-expected run)
                           (wnn-sync--read-progress-file
                            (wnn-sync--run-file run) (wnn-sync--run-identity run))
                           (wnn-sync--run-page run) nil)
                     (unless (eq (plist-get received :status) 'empty)
                       (cl-incf (plist-get result :received)))
                     (if (or (eq (plist-get received :status) 'empty)
                             (not (plist-get received :has-more)))
			 (progn (setf (plist-get result :receive-complete) t
                                      (plist-get result :phase) 'complete)
				(wnn-sync--async-finish run 'done))
                       (if (>= (plist-get result :received) (wnn-sync--run-limit run))
                           (progn (setf (plist-get result :limited) t)
                                  (wnn-sync--async-finish run 'incomplete))
			 (setf (wnn-sync--run-phase run) 'receiving)
			 (wnn-sync--async-schedule run)))))
                  (_ (error "Invalid async phase"))))
            (error (wnn-sync--async-finish run 'failed (car failure)))
            (quit (wnn-sync--async-finish run 'interrupted 'quit)))
	(setf (wnn-sync--run-busy run) nil)
        (when (and (wnn-sync--run-active run) (wnn-sync--run-stop-reason run))
          (wnn-sync--async-finish run 'interrupted (wnn-sync--run-stop-reason run)))))))

;;;###autoload
(defun wnn-sync-start (&optional prompt)
  "Start one asynchronous synchronization; do not install periodic execution.
PROMPT permits initial password entry.  The returned value is `started';
completion is reported through `wnn-sync-last-result'.  Cancel with
`wnn-sync-cancel'.  Local dictionary RPC/save work still runs one unit at
a time in Emacs; only HTTP waiting and continuations are asynchronous."
  (interactive (list t))
  (when (or wnn-sync--async-run wnn-sync--running wnn-sync--local-operation wnn-sync--rpc-busy)
    (user-error "Wnn同期または登録処理は既に実行中です"))
  (wnn-sync--observe-rpc-functions)
  (unless (and (integerp wnn-sync-max-operations-per-run)
               (<= 1 wnn-sync-max-operations-per-run 10000))
    (user-error "同期の件数上限は1〜10000で指定してください"))
  (let* ((wnn-sync--local-operation t)
         (context (wnn-sync--receive-context)) (env (car context))
         (identity (wnn-sync--progress-identity (wnn-sync--tamago-target env)))
         (file (wnn-sync--progress-path)) (directory (wnn-sync--directory))
         (before (wnn-sync--read-progress-file file identity))
         (candidates (plist-get (wnn-sync--batch-outbox identity directory) :candidates))
         (limit wnn-sync-max-operations-per-run)
         (run (wnn-sync--make-run
               :active t :identity identity :env env :dictionary-id (aref (cadr context) 0)
               :owner wnn-sync--background-owner
               :file file :directory directory :expected before :limit limit :phase 'sending
               :remaining (cl-subseq candidates 0 (min limit (length candidates)))
               :result (list :status 'running :sent 0 :superseded 0 :accepted-pending 0
                             :received 0 :position 'unknown :receive-complete nil
                             :limited (> (length candidates) limit) :phase 'preflight
                             :max-local-seconds 0.0 :error nil :failed-operation-id nil))))
    ;; Connection checks can dispatch Lisp that forgets the cached password.
    ;; Never fall through to an auth-source provider in a background run.
    (when (and wnn-sync--background-owner (not (wnn-sync--auto-auth-ready-p)))
      (signal 'wnn-sync-auth-error nil))
    (wnn-sync--remember-secret #'wnn-sync--secret (wnn-sync--endpoint) prompt)
    (setq wnn-sync--async-run run)
    (condition-case failure
        (progn (wnn-sync--async-check run) (wnn-sync--async-schedule run) 'started)
      ((error quit)
       (wnn-sync--async-finish run 'failed (car failure))
       (signal (car failure) nil)))))

(defvar wnn-sync--credential nil
  "Session-only HTTP credential with its endpoint identity; never serialize.")

(defcustom wnn-sync-auto-interval 300
  "Minimum seconds between automatic sync attempts (at least one).
The next attempt is eligible this long after the previous run finishes."
  :type 'number :group 'wnn-sync)
(defcustom wnn-sync-auto-idle-delay 30
  "Required Emacs idle time in seconds before automatic synchronization."
  :type 'number :group 'wnn-sync)
(defconst wnn-sync--auto-poll-seconds 15)
(defvar wnn-sync--auto-timer nil)
(defvar wnn-sync--auto-token nil)
(defvar wnn-sync--auto-config nil)
(defvar wnn-sync--auto-checking nil)
(defvar wnn-sync--auto-next-at 0)
(defvar wnn-sync--auto-last-attempt nil)
(defvar wnn-sync--auto-last-success nil)
(defvar wnn-sync--auto-last-reason 'disabled)
(defvar wnn-sync--auto-last-result nil)
(defvar wnn-sync-auto-mode nil)

(defun wnn-sync--auto-config-key ()
  "Return a fingerprint of non-secret settings, without RPC or credential IO."
  (secure-hash
   'sha256
   (prin1-to-string
    (list wnn-sync-server-url wnn-sync-auth-user wnn-sync-source wnn-sync-ud-dictionary
          wnn-sync-receive-backend wnn-sync-outbox-directory wnn-sync-progress-file
          wnn-sync-request-timeout wnn-sync-max-operations-per-run
          wnn-sync-auto-interval wnn-sync-auto-idle-delay))))

(defun wnn-sync--auto-options-valid-p ()
  (and (numberp wnn-sync-auto-interval) (>= wnn-sync-auto-interval 1)
       (numberp wnn-sync-auto-idle-delay) (>= wnn-sync-auto-idle-delay 0)))

(defun wnn-sync--auto-idle-ready-p ()
  "Recheck idleness before each automatic local unit, not just at startup."
  (let ((idle (current-idle-time)))
    (and (wnn-sync--auto-options-valid-p) idle
         (>= (float-time idle) wnn-sync-auto-idle-delay))))

(defun wnn-sync--auto-auth-ready-p ()
  "Check the exact session credential scope; never invoke a secret provider.
An encrypted auth-source may prompt during decryption, so background work
only uses credentials already acquired by an explicit command."
  (let* ((url (wnn-sync--endpoint))
         (key (list wnn-sync-server-url wnn-sync-auth-user
                    (url-type url) (url-host url) (url-port url))))
    (and (equal key (car wnn-sync--credential))
         (stringp (cdr wnn-sync--credential))
         (not (string-empty-p (cdr wnn-sync--credential))))))

(defun wnn-sync--auto-stop-owned (reason)
  "Cancel this mode's run, or request a stop after its current local unit."
  (let ((run wnn-sync--async-run))
    (when (and run (wnn-sync--run-owner run)
               (eq (wnn-sync--run-owner run) wnn-sync--auto-token))
      (if (wnn-sync--run-busy run)
          (setf (wnn-sync--run-stop-reason run) reason)
        (wnn-sync--async-finish run 'interrupted reason)))))

(defun wnn-sync--auto-completed (run result)
  "Remember a redacted RESULT only for the current automatic owner RUN."
  (when (and (wnn-sync--run-owner run)
             (eq (wnn-sync--run-owner run) wnn-sync--auto-token))
    (setq wnn-sync--auto-last-result (copy-tree result)
          wnn-sync--auto-last-reason (or (plist-get result :error) (plist-get result :status))
          wnn-sync--auto-next-at (+ (float-time)
                                   (if (wnn-sync--auto-options-valid-p)
                                       wnn-sync-auto-interval 300)))
    (wnn-sync-health-record 'vocabulary (plist-get result :status) nil
                            (list (cons 'reason (plist-get result :error))))
    (when (eq (plist-get result :status) 'done)
      (setq wnn-sync--auto-last-success (plist-get result :finished-at)))))

(defun wnn-sync--auto-tick (token)
  "Consider one background attempt for TOKEN without prompting or UI changes."
  (when (and wnn-sync-auto-mode (eq token wnn-sync--auto-token)
             (not wnn-sync--auto-checking))
    (let ((wnn-sync--auto-checking t))
      (condition-case nil
          (let ((key (wnn-sync--auto-config-key)) (idle (current-idle-time)))
            (unless (equal key wnn-sync--auto-config)
              (wnn-sync--auto-stop-owned 'settings-changed)
              (setq wnn-sync--auto-config key wnn-sync--auto-next-at 0))
            (setq wnn-sync--auto-last-reason
                  (cond
                   ((not (wnn-sync--auto-options-valid-p)) 'invalid-options)
                   ((or wnn-sync--local-operation wnn-sync--running wnn-sync--rpc-busy)
                    'foreground-operation)
                   (wnn-sync--async-run
                    (if (eq (plist-get (wnn-sync--run-result wnn-sync--async-run) :waiting) 'idle)
                        'waiting-idle 'running))
                   ((or (not idle) (< (float-time idle) wnn-sync-auto-idle-delay)) 'waiting-idle)
                   ((< (float-time) wnn-sync--auto-next-at) 'waiting-interval)
                   ((not (and (symbolp wnn-sync-receive-backend) wnn-sync-receive-backend
                              (fboundp 'wnn-search-environment)
                              (wnn-search-environment wnn-sync-receive-backend)))
                    'waiting-connection)
                   ((not (wnn-sync--auto-auth-ready-p)) 'authentication-required)
                   (t
                    (setq wnn-sync--auto-last-attempt (float-time)
                          wnn-sync--auto-next-at (+ (float-time) wnn-sync-auto-interval))
                    (let ((wnn-sync--background-owner token))
                      (condition-case failure
                          (progn (wnn-sync-start nil) 'running)
                        ((error quit)
                         ;; No raw provider, HTTP or word data goes into status.
                         (car failure))))))))
        ((error quit)
         (setq wnn-sync--auto-last-reason 'configuration-error
               wnn-sync--auto-next-at (+ (float-time) 300)))))))

(defun wnn-sync--auto-shutdown ()
  "Remove polling and stop this mode's work on disable or Emacs exit."
  (wnn-sync-scheduler-unregister 'vocabulary)
  ;; 統合前の版から単独で読み直した場合も旧timerを残さない。
  (when (timerp wnn-sync--auto-timer) (cancel-timer wnn-sync--auto-timer))
  (setq wnn-sync--auto-timer nil)
  (wnn-sync--auto-stop-owned 'auto-disabled)
  (remove-hook 'kill-emacs-hook #'wnn-sync--auto-exit))

(defun wnn-sync--auto-exit ()
  "Prevent even an already queued poll from starting work during exit."
  (setq wnn-sync-auto-mode nil)
  (wnn-sync--auto-shutdown))

;;;###autoload
(define-minor-mode wnn-sync-auto-mode
  "Opt into idle-time FreeWnn synchronization in this Emacs session.
No connection is opened or password requested.  Authenticate first with
`wnn-sync-start' or, after `wnn-sync-enable', `wnn-sync-now'.
Disable to remove polling and cancel this mode's outstanding request.
A dictionary/save unit already running finishes before stopping."
  :global t :group 'wnn-sync :lighter nil
  (wnn-sync--auto-shutdown)
  (if (not wnn-sync-auto-mode)
      (setq wnn-sync--auto-last-reason 'disabled)
    (unless (wnn-sync--auto-options-valid-p)
      (setq wnn-sync-auto-mode nil)
      (user-error "自動同期の間隔は1秒以上、待機時間は0秒以上で指定してください"))
    (wnn-sync--observe-rpc-functions)
    (add-hook 'after-load-functions #'wnn-sync--rpc-after-load)
    (setq wnn-sync--auto-token (make-symbol "wnn-auto")
          wnn-sync--auto-config (wnn-sync--auto-config-key)
          wnn-sync--auto-next-at 0 wnn-sync--auto-last-reason 'waiting-idle)
    (condition-case failure
        (progn
          (wnn-sync-scheduler-register
           'vocabulary #'wnn-sync--auto-tick wnn-sync--auto-token
           'wnn-sync--auto-poll-seconds 'wnn-sync--auto-next-at
           (lambda () (and wnn-sync--async-run
                           (eq (wnn-sync--run-owner wnn-sync--async-run) wnn-sync--auto-token)))
           'wnn-sync-auto-idle-delay
           '(wnn-sync-server-url wnn-sync-auth-user wnn-sync-source wnn-sync-ud-dictionary
             wnn-sync-receive-backend wnn-sync-outbox-directory wnn-sync-progress-file
             wnn-sync-request-timeout wnn-sync-max-operations-per-run
             wnn-sync-auto-interval wnn-sync-auto-idle-delay wnn-sync--credential))
          (add-hook 'kill-emacs-hook #'wnn-sync--auto-exit))
      ((error quit)
       (setq wnn-sync-auto-mode nil)
       (wnn-sync--auto-shutdown)
       (signal (car failure) nil)))))

(defun wnn-sync--status-time (time)
  "Format TIME in the system time zone; leave machine timestamps unchanged."
  (if time (format-time-string "%Y-%m-%d %H:%M:%S %Z" time) "記録なし"))

(defun wnn-sync--status-reason (reason)
  "Give a short user-facing explanation of a redacted REASON."
  (or (cdr (assq reason '((disabled . "自動同期は無効")
                         (running . "同期を実行中")
                         (waiting-idle . "操作が落ち着くのを待っています")
                         (waiting-interval . "次の実行時刻を待っています")
                         (waiting-connection . "TamagoのWnn接続を待っています")
                         (authentication-required . "手動同期での認証が必要です")
                         (foreground-operation . "通常の登録・手動同期を優先しています")
                         (invalid-options . "同期の間隔・待機時間の設定を確認してください")
                         (configuration-error . "同期設定を確認してください")
                         (transport-error . "通信が切れました。次の機会に再開します")
                         (timeout . "通信が期限切れになりました。次の機会に再開します")
                         (wnn-sync-auth-error . "認証が拒否されました。手動で認証し直してください")
                         (done . "今回の範囲は同期済み")
                         (incomplete . "残っている作業があります"))))
      (format "%s" reason)))

;;;###autoload
(defun wnn-sync-status ()
  "Show redacted synchronization state without HTTP, RPC or secret lookup.
Remaining counts refer to the last completed run, not a fresh dictionary
inspection.  Return the same data as a plist for noninteractive callers."
  (interactive)
  (let* ((run wnn-sync--async-run)
         (state (list :automatic (and wnn-sync-auto-mode t)
                      :running (and (or run wnn-sync--running wnn-sync--local-operation) t)
                      :phase (if run (plist-get (wnn-sync--run-result run) :phase)
                               (when (or wnn-sync--running wnn-sync--local-operation) 'foreground))
                      :stop-requested (when run (wnn-sync--run-stop-reason run))
                      :waiting (when run (plist-get (wnn-sync--run-result run) :waiting))
                      :reason (if wnn-sync-auto-mode wnn-sync--auto-last-reason 'disabled)
                      :last-attempt wnn-sync--auto-last-attempt
                      :last-success wnn-sync--auto-last-success
                      :next-eligible (when wnn-sync-auto-mode wnn-sync--auto-next-at)
                      :last-auto-result (copy-tree wnn-sync--auto-last-result)
                      :last-result (copy-tree wnn-sync-last-result))))
    (when (called-interactively-p 'interactive)
      (with-current-buffer (get-buffer-create "*Wnn sync status*")
        (let ((inhibit-read-only t) (result (plist-get state :last-result)))
          (erase-buffer)
          (insert (format "Wnn同期の状態\n確認日時: %s\n\n自動同期: %s\n実行中: %s\n待機・停止理由: %s\n"
                          (wnn-sync--status-time (float-time))
                          (if wnn-sync-auto-mode "有効" "無効")
                          (if (plist-get state :running)
                              (format "%s" (plist-get state :phase)) "なし")
                          (wnn-sync--status-reason (plist-get state :reason))))
          (when (plist-get state :stop-requested)
            (insert "停止予約済み（現在の1件の処理後に停止）\n"))
          (when (plist-get state :waiting)
            (insert "入力操作またはTamagoの通信が落ち着くまで処理を待っています。\n"))
          (insert (format "\n自動同期の最終試行: %s\n自動同期の最終成功: %s\n"
                          (wnn-sync--status-time wnn-sync--auto-last-attempt)
                          (wnn-sync--status-time wnn-sync--auto-last-success)))
          (when wnn-sync-auto-mode
            (insert (format "次回実行可能: %s（アイドル条件を満たした時）\n"
                            (if (> wnn-sync--auto-next-at 0)
                                (wnn-sync--status-time wnn-sync--auto-next-at)
                              "次の判定時"))))
          (when wnn-sync--auto-last-result
            (insert (format "自動同期の最終結果: %s / 停止理由: %s\n"
                            (plist-get wnn-sync--auto-last-result :status)
                            (or (plist-get wnn-sync--auto-last-result :error) "なし"))))
          (when result
            (insert (format "\n最終実行結果（完了時点の記録）: %s\n適用位置: %s\n送信待ち: %s件\nローカル保存未確認: %s件\n手動確認・別source・接続先不一致: %s / %s / %s件\n"
                            (plist-get result :status) (plist-get result :position)
                            (plist-get result :send-remaining) (plist-get result :unconfirmed)
                            (plist-get result :manual) (plist-get result :foreign)
                            (plist-get result :target-mismatch))))
          (insert "\n表示日時はシステムのタイムゾーンです。状態確認では通信・辞書操作をしません。\n")
          (goto-char (point-min)) (special-mode))
        (pop-to-buffer (current-buffer))))
    state))

(defun wnn-sync-forget-password ()
  "Forget the HTTP password held for this Emacs session."
  (interactive)
  (wnn-sync-vault--cancel)
  (setq wnn-sync--credential nil
        wnn-sync-vault--state 'forgotten
        wnn-sync-vault--suppressed (ignore-errors (wnn-sync-vault--scope))))

(defun wnn-sync--remember-secret (original url prompt)
  "Reuse ORIGINAL's credential only for the same endpoint and account."
  (let ((key (list wnn-sync-server-url wnn-sync-auth-user
                   (url-type url) (url-host url) (url-port url))))
    (if (equal key (car wnn-sync--credential))
        (cdr wnn-sync--credential)
      (setq wnn-sync--credential nil)
      (let ((secret (funcall original url prompt)))
        (setq wnn-sync--credential (cons key secret))
        secret))))

(defun wnn-sync--clear-on-send-error (original &rest args)
  "Retain a session across transport failures. HTTP rejection clears it at parse time."
  (condition-case failure
      (apply original args)
    ((wnn-sync-send-error wnn-sync-fetch-error file-error quit)
     (signal (car failure) (cdr failure)))
    (error
     (wnn-sync-forget-password)
     (signal (car failure) (cdr failure)))))

(defun wnn-sync--check-sync-result (result)
  "Keep the credential across local and network errors."
  (when (memq (plist-get result :error) '(auth-failed wnn-sync-auth-error))
    (wnn-sync-forget-password))
  result)

(defun wnn-sync--reject-old-ud (dictionary &rest _)
  "Prevent legacy dictionary replacement commands from overwriting ud."
  (when (equal (file-name-nondirectory dictionary) "ud")
    (user-error "udは新方式です。M-x wnn-sync-nowを使ってください")))

(defun wnn-sync--track-rpc (original &rest args)
  "Keep automatic dictionary work out of Tamago's synchronous RPC waits."
  (let ((wnn-sync--rpc-busy t)) (apply original args)))

(defun wnn-sync--observe-rpc-functions ()
  "Observe loaded Tamago RPC functions without altering their upstream files."
  (mapatoms
   (lambda (symbol)
     (when (and (string-prefix-p "wnnrpc-" (symbol-name symbol))
                (fboundp symbol) (not (macrop symbol))
                (not (advice-member-p #'wnn-sync--track-rpc symbol)))
       (advice-add symbol :around #'wnn-sync--track-rpc)))))

(defun wnn-sync--rpc-after-load (file)
  "Observe RPC definitions after Tamago FILE is loaded or reloaded."
  (when (and (stringp file)
             (string-match-p "/wnn\\(?:rpc\\)?\\.el\\(?:c\\|\\.gz\\)?\\'" file))
    (wnn-sync--observe-rpc-functions)))

;;;###autoload
(defun wnn-sync-enable ()
  "Enable common credential handling and legacy ud overwrite protection.
No HTTP, RPC, startup sync, command aliases or key bindings are installed.
Call after supplying the user's synchronization settings. Idempotent."
  (interactive)
  (wnn-sync--observe-rpc-functions)
  (add-hook 'after-load-functions #'wnn-sync--rpc-after-load)
  (dolist (function '(egg-dic-sync egg-update-local-userdic))
    (unless (advice-member-p #'wnn-sync--reject-old-ud function)
      (advice-add function :before #'wnn-sync--reject-old-ud)))
  (dolist (entry '((wnn-sync--secret :around wnn-sync--remember-secret)
                   (wnn-sync-send-operation :around wnn-sync--clear-on-send-error)
                   (wnn-sync-now :filter-return wnn-sync--check-sync-result)))
    (unless (advice-member-p (nth 2 entry) (car entry))
      (advice-add (car entry) (nth 1 entry) (nth 2 entry))))
  t)

(autoload 'wnn-sync-frequency-enable "wnn-sync-frequency-daily"
  "Enable enrolled frequency sync using existing per-host local records." t)
(autoload 'wnn-sync-frequency-auto-status "wnn-sync-frequency-auto"
  "Show frequency automatic synchronization status." t)

(autoload 'wnn-sync-fixed-frequency-auto-status "fixed-frequency-auto-trial" nil t)
(autoload 'wnn-sync-frequency-startup-status "wnn-sync-frequency-daily" nil t)
(autoload 'wnn-sync-frequency-recovery-cancel "wnn-sync-frequency-recovery" nil t)
(autoload 'wnn-sync-frequency-recovery-retry "wnn-sync-frequency-recovery" nil t)
(autoload 'wnn-sync-frequency-recovery-status "wnn-sync-frequency-recovery" nil t)
(require 'wnn-sync-mode-line)

(autoload 'wnn-sync-ud-audit "wnn-sync-ud-audit" nil t)
(autoload 'wnn-sync-ud-audit-list "wnn-sync-ud-audit" nil t)
(autoload 'wnn-sync-ud-audit-auto-mode "wnn-sync-ud-audit" nil t)
(autoload 'wnn-sync-ud-audit--startup "wnn-sync-ud-audit" nil nil)
(autoload 'wnn-sync-ud-import-resume "wnn-sync-ud-import" nil t)
(autoload 'wnn-sync-ud-import-status "wnn-sync-ud-import" nil t)
(autoload 'wnn-sync-ud-import-cancel "wnn-sync-ud-import" nil t)
(add-hook 'wnn-sync-auto-mode-hook #'wnn-sync-ud-audit--startup)

(provide 'wnn-sync)
;;; wnn-sync.el ends here
