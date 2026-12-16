;;; wnn-sync-frequency-worker.el --- Async local metadata worker -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; No startup hooks or timers on load.  The child handles only frequency
;; journal metadata, never dictionary RPC, HTTP, auth-source or credentials.
;; One child is reused across jobs and exits after idle; one job at a time.
;; Cancelling may lose a commit acknowledgement: retry the original words or
;; request IDs, never infer non-acceptance or reset a journal.
;;; Code:
(require 'wnn-sync-frequency-write)
(defgroup wnn-sync-frequency-worker nil "Frequency metadata worker."
  :group 'wnn-sync-frequency-state)
(defcustom wnn-sync-frequency-worker-timeout 10
  "Maximum seconds for one local metadata job, including process startup."
  :type 'number :group 'wnn-sync-frequency-worker)
(defcustom wnn-sync-frequency-worker-idle-timeout 30
  "Seconds to keep an idle child for reuse; no periodic polling is used."
  :type 'number :group 'wnn-sync-frequency-worker)
(defconst wnn-fworker--max-bytes (* 256 1024))
(defconst wnn-fworker--library-directory
  (file-name-directory (or load-file-name buffer-file-name)))
(cl-defstruct (wnn-fworker (:constructor wnn-fworker--create))
	      process errors context callback timer idle-timer (idle-delay 30) (serial 0) (text "") closed)

(defun wnn-fworker--timeouts ()
  (unless (and (numberp wnn-sync-frequency-worker-timeout)
               (> wnn-sync-frequency-worker-timeout 0)
               (numberp wnn-sync-frequency-worker-idle-timeout)
               (> wnn-sync-frequency-worker-idle-timeout 0))
    (error "Positive worker timeouts required")))

(defun wnn-fworker--wire-object (value &optional depth)
  "Build a native JSON tree, rejecting duplicate keys before serialization."
  (setq depth (or depth 0))
  (when (> depth 16) (error "Metadata message too deep"))
  (cond
   ((consp value)
    (unless (proper-list-p value) (error "Invalid metadata object"))
    (let ((table (make-hash-table :test #'equal)))
      (dolist (pair value)
        (unless (and (consp pair) (stringp (car pair))
                     (eq 'wnn-worker-missing (gethash (car pair) table 'wnn-worker-missing)))
          (error "Invalid or duplicate metadata keys"))
        (puthash (car pair) (wnn-fworker--wire-object (cdr pair) (1+ depth)) table))
      table))
   ((vectorp value)
    (when (> (length value) 1024) (error "Metadata array too large"))
    (vconcat (mapcar (lambda (item) (wnn-fworker--wire-object item (1+ depth))) value)))
   ((or (stringp value) (integerp value) (memq value '(t nil :null :false))) value)
   (t (error "Invalid metadata scalar"))))

(defun wnn-fworker--encode (value)
  ;; Validate duplicates even on builds using the Lisp JSON fallback.
  (let* ((native (wnn-fworker--wire-object value))
         (json-null :null) (json-false :false)
         (text (if (json-available-p)
                   (decode-coding-string
                    (json-serialize native :null-object :null :false-object :false) 'utf-8-unix)
                 (json-encode value))))
    (when (> (string-bytes text) wnn-fworker--max-bytes) (error "Metadata message too large"))
    (concat text "\n")))

(defun wnn-fworker--decode (text)
  (when (> (string-bytes text) wnn-fworker--max-bytes) (error "Metadata message too large"))
  (with-temp-buffer
    (insert text) (goto-char (point-min))
    (let ((json-object-type 'alist) (json-key-type 'string) (json-array-type 'vector)
          (json-null :null) (json-false :false))
      (prog1 (wnn-sync-frequency-state--parse)
        (skip-chars-forward " \t\r\n")
        (unless (eobp) (error "Trailing metadata message"))))))

(defun wnn-fworker--execute (job)
  "Child-only metadata transaction.  Never create a journal or use RPC/HTTP."
  (wnn-fproto--object job '("worker_version" "job_id" "operation" "identity" "epoch_id"
                            "state_file" "lock_file" "helper" "items"))
  (unless (and (eql 1 (wnn-fproto--get "worker_version" job))
               (integerp (wnn-fproto--get "job_id" job)) (> (wnn-fproto--get "job_id" job) 0))
    (error "Invalid metadata job version or ID"))
  (let* ((identity (wnn-fproto--get "identity" job)) (epoch (wnn-fproto--get "epoch_id" job))
         (wnn-sync-frequency-state-file (wnn-fproto--get "state_file" job))
         (lock (wnn-fproto--get "lock_file" job))
         (wnn-sync-target-lock-program (wnn-fproto--get "helper" job))
         (wnn-sync-server-url (wnn-fproto--get "server_url" identity))
         (wnn-sync-auth-user (wnn-fproto--get "auth_user" identity))
         (wnn-sync-source (wnn-fproto--get "source" identity))
         (items (wnn-fproto--get "items" job)))
    (wnn-sync-frequency-state--identity identity)
    (wnn-sync-frequency-state--uuid epoch)
    (dolist (file (list wnn-sync-frequency-state-file lock wnn-sync-target-lock-program))
      (unless (and (stringp file) (file-name-absolute-p file) (not (file-remote-p file)))
        (error "Local absolute metadata paths required")))
    (pcase (wnn-fproto--get "operation" job)
      ("prepare" (wnn-sync-frequency-client-prepare-many identity epoch lock items))
      ("reconcile" (wnn-sync-frequency-client-reconcile identity epoch lock items))
      ("sample-plan" (wnn-sync-frequency-sample-plan identity epoch lock items))
      ("sample-record" (wnn-sync-frequency-sample-record identity epoch lock items))
      ("sample-prepare" (wnn-sync-frequency-sample-prepare identity epoch lock items))
      ("write-plan" (wnn-sync-frequency-write-plan identity epoch lock items))
      ((or "write-arm" "write-complete" "write-abort")
       (unless (and (vectorp items) (= 1 (length items))) (error "One application item required"))
       (vector (funcall (pcase (wnn-fproto--get "operation" job)
                          ("write-arm" #'wnn-sync-frequency-write-arm)
                          ("write-complete" #'wnn-sync-frequency-write-complete)
                          ("write-abort" #'wnn-sync-frequency-write-abort))
			identity epoch lock (aref items 0))))
      ("accept"
       (wnn-sync-frequency-client-accept-receipts identity epoch lock items)
       ;; Return only acknowledgements; common state is already persisted.
       ;; Never send the entire journal back to the editing Emacs.
       (vconcat (mapcar (lambda (item)
                          (list (cons "request_id" (wnn-fproto--get "request_id" item))
				(cons "state_status" (wnn-fproto--get "state_status" (wnn-fproto--get "reply" item))))) items)))
      (_ (error "Unsupported metadata job")))))

(defun wnn-sync-frequency-worker-main ()
  "Run the private child protocol on stdin/stdout; batch Emacs only."
  (unless noninteractive (user-error "Metadata worker is batch-only"))
  (let ((coding-system-for-read 'utf-8-unix) (coding-system-for-write 'utf-8-unix)
        (debug-on-error nil) (inhibit-message t) session done)
    (while (not done)
      (let ((line (condition-case nil (read-from-minibuffer "") (end-of-file (setq done t) nil))))
        (when line
          (let (job reply)
            (condition-case failure
                (progn
                  (setq job (wnn-fworker--decode line))
                  ;; Pin the child to the first context.  A changed target or
                  ;; identity needs a new child, never implicit journal reuse.
                  (let ((context (mapcar (lambda (key) (wnn-fproto--get key job))
                                         '("identity" "epoch_id" "state_file" "lock_file" "helper"))))
                    (if session (unless (equal session context) (error "Metadata context changed"))
                      (setq session context)))
                  (setq reply (list (cons "worker_version" 1) (cons "job_id" (wnn-fproto--get "job_id" job))
                                    (cons "status" "ok") (cons "result" (wnn-fworker--execute job)))))
              ((error quit)
               (setq reply (list (cons "worker_version" 1) (cons "job_id" (condition-case nil (or (wnn-fproto--get "job_id" job) 0) (error 0)))
                                 (cons "status" "error") (cons "error" (symbol-name (car failure)))))))
            (princ (wnn-fworker--encode reply))))))))

(defun wnn-fworker--notify (worker status result)
  (let ((callback (wnn-fworker-callback worker)))
    (setf (wnn-fworker-callback worker) nil)
    (when (timerp (wnn-fworker-timer worker)) (cancel-timer (wnn-fworker-timer worker)))
    (setf (wnn-fworker-timer worker) nil)
    (unless (wnn-fworker-closed worker)
      (setf (wnn-fworker-idle-timer worker)
            (run-at-time (wnn-fworker-idle-delay worker) nil
                         #'wnn-sync-frequency-worker-stop worker)))
    (when callback
      (condition-case failure (funcall callback status result)
        ((error quit) (message "頻度ワーカー: 結果通知でエラー (%s)" (car failure)))))))

(defun wnn-sync-frequency-worker-stop (worker &optional reason)
  "Stop WORKER and notify an outstanding job once; retain persisted records."
  (unless (wnn-fworker-closed worker)
    (setf (wnn-fworker-closed worker) t)
    (when (timerp (wnn-fworker-idle-timer worker)) (cancel-timer (wnn-fworker-idle-timer worker)))
    (when (and (wnn-fworker-process worker) (process-live-p (wnn-fworker-process worker)))
      (delete-process (wnn-fworker-process worker)))
    (when (buffer-live-p (wnn-fworker-errors worker)) (kill-buffer (wnn-fworker-errors worker)))
    (wnn-fworker--notify worker (or reason 'cancelled) nil)))

(defun wnn-fworker--filter (worker _process text)
  "Parse a small acknowledgement only; no journal access or dictionary RPC."
  (unless (wnn-fworker-closed worker)
    (condition-case nil
        (progn
          (setf (wnn-fworker-text worker) (concat (wnn-fworker-text worker) text))
          (when (> (string-bytes (wnn-fworker-text worker)) wnn-fworker--max-bytes)
            (error "Metadata response too large"))
          (when (string-match "\n" (wnn-fworker-text worker))
            (let* ((all (wnn-fworker-text worker))
                   (line (substring all 0 (match-beginning 0)))
                   (tail (substring all (match-end 0)))
                   (reply (wnn-fworker--decode line)))
              (unless (and (string-empty-p tail) (wnn-fworker-callback worker)
                           (eql 1 (wnn-fproto--get "worker_version" reply))
                           (eql (wnn-fworker-serial worker) (wnn-fproto--get "job_id" reply)))
                (error "Unexpected metadata response"))
              (setf (wnn-fworker-text worker) "")
              (pcase (wnn-fproto--get "status" reply)
                ("ok"
                 (wnn-fproto--object reply '("worker_version" "job_id" "status" "result"))
                 (let ((result (wnn-fproto--get "result" reply)))
                   (wnn-fclient--batch-size result)
                   (wnn-fworker--notify worker 'response result)))
                ("error"
                 (wnn-fproto--object reply '("worker_version" "job_id" "status" "error"))
                 (wnn-fworker--notify worker 'worker-error (wnn-fproto--get "error" reply)))
                (_ (error "Invalid metadata status"))))))
      ((error quit) (wnn-sync-frequency-worker-stop worker 'invalid-response)))))

(defun wnn-sync-frequency-worker-start (identity epoch file lock helper)
  "Start an idle local child; do not wait or touch its journal.
No passwords or HTTP credentials are passed to the child."
  (wnn-fclient--config identity)
  (wnn-sync-frequency-state--uuid epoch)
  (wnn-fworker--timeouts)
  (dolist (path (list file lock helper))
    (unless (and (stringp path) (file-name-absolute-p path) (not (file-remote-p path)))
      (error "Local absolute metadata paths required")))
  (let* ((worker (wnn-fworker--create
                  :context (wnn-sync-frequency-state--copy
                            (list identity epoch file lock helper))
                  :idle-delay wnn-sync-frequency-worker-idle-timeout
                  :errors (generate-new-buffer " *Wnn metadata worker errors*")))
         (library (or (locate-library "wnn-sync-frequency-worker" nil (list wnn-fworker--library-directory))
                      (error "Metadata worker library missing"))))
    (condition-case failure
        (setf (wnn-fworker-process worker)
              (make-process
               :name "wnn-frequency-metadata" :noquery t :connection-type 'pipe
               :coding 'utf-8-unix :stderr (wnn-fworker-errors worker)
               :command (list (expand-file-name invocation-name invocation-directory)
                              "--batch" "-Q" "-L" wnn-fworker--library-directory "-l" library
                              "-f" "wnn-sync-frequency-worker-main")
               :filter (lambda (process text) (wnn-fworker--filter worker process text))
               :sentinel (lambda (process _event)
                           (when (memq (process-status process) '(exit signal))
                             (wnn-sync-frequency-worker-stop worker 'worker-exited)))))
      ((error quit) (wnn-sync-frequency-worker-stop worker 'start-error)
       (signal (car failure) (cdr failure))))
    (unless (wnn-fworker-closed worker)
      (setf (wnn-fworker-idle-timer worker)
            (run-at-time (wnn-fworker-idle-delay worker) nil #'wnn-sync-frequency-worker-stop worker)))
    worker))

(defun wnn-sync-frequency-worker-submit (worker operation items callback)
  "Start one asynchronous metadata job and return immediately.
CALLBACK gets STATUS and RESULT once, and must only queue data for a later
idle-checked local stage.  No synchronous wait, file access or RPC occurs in
this Emacs.  A cancelled/failed job may already have committed: retry the
same words or persisted request IDs with a new child."
  (when (or (wnn-fworker-closed worker) (wnn-fworker-callback worker))
    (user-error "Metadata worker is closed or busy"))
  (unless (and (member operation '("prepare" "accept" "reconcile" "sample-plan" "sample-record" "sample-prepare" "write-plan" "write-arm" "write-complete" "write-abort")) (functionp callback))
    (error "Invalid metadata operation or callback"))
  (wnn-fclient--batch-size items)
  (wnn-fworker--timeouts)
  (let* ((context (wnn-fworker-context worker)) (identity (nth 0 context))
         (job (list (cons "worker_version" 1) (cons "job_id" (1+ (wnn-fworker-serial worker)))
                    (cons "operation" operation) (cons "identity" identity)
                    (cons "epoch_id" (nth 1 context)) (cons "state_file" (nth 2 context))
                    (cons "lock_file" (nth 3 context)) (cons "helper" (nth 4 context)) (cons "items" items))))
    (wnn-fclient--config identity)
    (let ((message (wnn-fworker--encode job)))
      (when (timerp (wnn-fworker-idle-timer worker)) (cancel-timer (wnn-fworker-idle-timer worker)))
      (setf (wnn-fworker-idle-delay worker) wnn-sync-frequency-worker-idle-timeout
            (wnn-fworker-idle-timer worker) nil
            (wnn-fworker-serial worker) (1+ (wnn-fworker-serial worker))
            (wnn-fworker-callback worker) callback
            (wnn-fworker-timer worker)
            (run-at-time wnn-sync-frequency-worker-timeout nil #'wnn-sync-frequency-worker-stop worker 'timeout))
      (condition-case nil
          (process-send-string (wnn-fworker-process worker) message)
        ((error quit) (wnn-sync-frequency-worker-stop worker 'start-error))))
    worker))
(provide 'wnn-sync-frequency-worker)
;;; wnn-sync-frequency-worker.el ends here
