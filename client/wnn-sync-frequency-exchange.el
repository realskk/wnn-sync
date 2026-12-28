;;; wnn-sync-frequency-exchange.el --- Deferred metadata exchange -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Development scheduler for enrolled words.  Optional one-word read-only
;; sampling and explicitly injected durable application.  No enrollment,
;; prompts, startup changes or operations on load.
;;; Code:
(require 'wnn-sync-frequency-worker)
(require 'wnn-sync-frequency-async-http)
(define-error 'wnn-sync-frequency-vocabulary-ahead
  "Received frequency requires a newer vocabulary position"
  'wnn-sync-frequency-review-required)
(defgroup wnn-sync-frequency-exchange nil "Deferred frequency exchange."
  :group 'wnn-sync-frequency-worker)
(defcustom wnn-sync-frequency-exchange-batch-size 8
  "Words per metadata transaction, between 1 and 32."
  :type 'integer :group 'wnn-sync-frequency-exchange)
(defcustom wnn-sync-frequency-exchange-batch-queries t
  "Query confirmed words together via frequency/states, up to batch-size.
Set nil for servers supporting only the original frequency/state endpoint.
This does not batch contribution writes or change their IDs/retry rules."
  :type 'boolean :group 'wnn-sync-frequency-exchange)
(defcustom wnn-sync-frequency-exchange-idle-delay 2
  "Idle seconds required before starting another exchange stage."
  :type 'number :group 'wnn-sync-frequency-exchange)
(defcustom wnn-sync-frequency-exchange-timeout 120
  "Overall seconds before stopping an explicit exchange."
  :type 'number :group 'wnn-sync-frequency-exchange)
(defcustom wnn-sync-frequency-exchange-query-retries 2
  "Maximum extra attempts for a transient read-only state query failure."
  :type 'integer :group 'wnn-sync-frequency-exchange)
(defcustom wnn-sync-frequency-exchange-query-retry-delay 1
  "Initial query retry delay in seconds, doubled on the second retry."
  :type 'number :group 'wnn-sync-frequency-exchange)
(define-error 'wnn-frequency-async-error "Frequency asynchronous stage failed")

(defvar wnn-fexchange--active nil)
(defvar wnn-sync-frequency-exchange-last-result nil)

(defun wnn-fexchange--schedule (run)
  (when (and (eq run wnn-fexchange--active) (not (plist-get run :timer)))
    (let* ((idle (current-idle-time))
           (needed (or (plist-get run :idle-delay) wnn-sync-frequency-exchange-idle-delay))
           (cleanup (memq (plist-get run :phase)
                          '(write-arm-wait write-rpc write-complete-wait write-abort write-abort-wait)))
           (delay (if cleanup 0.05
                    (max 0.05 (if idle (- needed (float-time idle)) needed)
                         (if (or (input-pending-p) wnn-sync--running wnn-sync--async-run
                                 wnn-sync--rpc-busy wnn-sync--local-operation) 1 0)))))
      ;; During sustained typing, wait for the remaining idle threshold instead
      ;; of polling every 50 ms. The existing deadline still bounds the cycle.
      (setf (plist-get run :timer)
            (run-at-time (max delay (- (or (plist-get run :retry-at) 0) (float-time)))
                         nil #'wnn-fexchange--step run)))))

(defun wnn-fexchange--eligible ()
  (let ((idle (current-idle-time)))
    (and idle (>= (float-time idle) wnn-sync-frequency-exchange-idle-delay)
         (not (input-pending-p))
         (not (or wnn-sync--running wnn-sync--async-run
                  wnn-sync--rpc-busy wnn-sync--local-operation)))))

(defun wnn-fexchange--finish-now (run status &optional failure)
  (when (eq run wnn-fexchange--active)
    ;; Cancellation callbacks become late before any handle is cancelled.
    (setq wnn-fexchange--active nil)
    (dolist (key '(:timer :deadline-timer))
      (when (timerp (plist-get run key)) (cancel-timer (plist-get run key))))
    (when (plist-get run :request)
      (wnn-sync-frequency-async-http-cancel (plist-get run :request)))
    (when (plist-get run :worker)
      (wnn-sync-frequency-worker-stop (plist-get run :worker)))
    (setq wnn-sync-frequency-exchange-last-result
          (list :status status :phase (plist-get run :phase)
                :completed (max (plist-get run :offset) (or (plist-get run :confirmed) 0)) :sent (plist-get run :sent)
                :fetched (plist-get run :fetched) :observed (plist-get run :observed)
                :changed (plist-get run :changed) :error failure
                :max-local-seconds (plist-get run :max-local)
                :dictionary-writes (plist-get run :writes)
                :http-requests (plist-get run :http-requests)
                :query-retries (plist-get run :query-retries)
                :last-async-status (plist-get run :last-async-status)
                :failure-stage (plist-get run :failure-stage)
                :write-review-required
                (and (plist-get run :writer)
                     (or (plist-get run :capability) (eq 'write-arm-wait (plist-get run :phase)))
                     (not (memq status '(done cancelled interrupted))))))
    (when (plist-get run :callback)
      (condition-case nil
          (funcall (plist-get run :callback) wnn-sync-frequency-exchange-last-result)
        ((error quit) (message "頻度通信: 終了通知に失敗しました"))))))

(defun wnn-fexchange--finish (run status &optional failure)
  "Defer a requested stop until an in-flight word reaches a known boundary."
  (when (eq run wnn-fexchange--active)
    (if (and (memq status '(cancelled expired))
             (memq (plist-get run :phase) '(write-arm-wait write-rpc write-complete-wait write-abort write-abort-wait)))
        (progn
          (setf (plist-get run :cancel-requested) t
                (plist-get run :stop-status) status (plist-get run :stop-failure) failure)
          (when (and (eq 'write-rpc (plist-get run :phase)) (not (plist-get run :rpc-active)))
            (setf (plist-get run :phase) 'write-abort))
          (wnn-fexchange--schedule run))
      (wnn-fexchange--finish-now run status failure))))

(defun wnn-sync-frequency-exchange-cancel ()
  "Stop between words; abort an unattempted write or finish confirmed metadata.
An unknown SET/SAVE result is never automatically unblocked."
  (interactive)
  (when wnn-fexchange--active
    (wnn-fexchange--finish wnn-fexchange--active 'cancelled)))

(defun wnn-fexchange--queue (run token status result)
  "Queue a callback only, including if invoked during a Tamago RPC wait."
  (when (and (eq run wnn-fexchange--active)
             (= token (plist-get run :token))
             (not (plist-get run :response)))
    (setf (plist-get run :response) (cons status result))
    (wnn-fexchange--schedule run)))

(defun wnn-fexchange--worker-job (run operation items next)
  (when (or (null (plist-get run :worker))
            (wnn-fworker-closed (plist-get run :worker)))
    (setf (plist-get run :worker)
          (wnn-sync-frequency-worker-start
           (plist-get run :identity) (plist-get run :epoch)
           (plist-get run :file) (plist-get run :lock) (plist-get run :helper))))
  (let ((token (1+ (plist-get run :token))))
    (setf (plist-get run :token) token (plist-get run :phase) next
          (plist-get run :response) nil)
    (wnn-sync-frequency-worker-submit
     (plist-get run :worker) operation items
     (lambda (status result) (wnn-fexchange--queue run token status result)))))

(defun wnn-fexchange--http (run)
  (let* ((records (plist-get run :records)) (index (plist-get run :index))
         (record (aref records index))
         (pending (eq :null (wnn-fproto--get "receipt" record)))
         (word (wnn-fproto--get "word" (wnn-fproto--get "body" record)))
         (many (and (not pending) (plist-get run :batch-queries)))
         (body (if pending (wnn-fproto--get "body" record)
                 (if many
                     (let ((end index) words)
                       ;; Only contiguous confirmed records; pending requests
                       ;; retain their exact original ID/body and send order.
                       (while (and (< end (length records))
                                   (not (eq :null (wnn-fproto--get "receipt" (aref records end)))))
                         (push (wnn-fproto--get "word" (wnn-fproto--get "body" (aref records end))) words)
                         (cl-incf end))
                       (list (cons "frequency_version" 1) (cons "kind" "states")
                             (cons "words" (vconcat (nreverse words)))))
                   (list (cons "frequency_version" 1) (cons "kind" "state") (cons "word" word)))))
         (kind (cond (pending "contribution") (many "states") (t "state")))
         (token (1+ (plist-get run :token))))
    (setf (plist-get run :token) token (plist-get run :phase) 'http-wait
          (plist-get run :response) nil
          (plist-get run :envelope) (list (cons "kind" kind) (cons "body" body)))
    (cl-incf (plist-get run :http-requests))
    (setf (plist-get run :request)
          (wnn-sync-frequency-async-http-start
           (plist-get run :identity)
           (cond (pending "frequency/contributions") (many "frequency/states") (t "frequency/state")) body
           (lambda (status reply) (wnn-fexchange--queue run token status reply))))))

(defun wnn-fexchange--state-replies (envelope reply)
  "Unpack a bounded ordered batch; the child validates each full common state.
Validate every word/count before returning any item for journal persistence."
  (wnn-fproto--object reply '("frequency_version" "status" "persisted" "applied" "states"))
  (let ((states (wnn-fproto--get "states" reply))
        (words (wnn-fproto--get "words" (wnn-fproto--get "body" envelope))) items)
    (unless (and (eql 1 (wnn-fproto--get "frequency_version" reply))
                 (equal "states" (wnn-fproto--get "status" reply))
                 (eq :false (wnn-fproto--get "persisted" reply))
                 (eq :false (wnn-fproto--get "applied" reply))
                 (vectorp states) (vectorp words) (<= 1 (length words) 32)
                 (= (length states) (length words)))
      (error "Invalid batched frequency response"))
    (dotimes (index (length words))
      (let ((word (aref words index)) (common (aref states index)))
        (unless (equal (wnn-sync-frequency-state--word word)
                       (wnn-sync-frequency-state--word (wnn-fproto--get "word" common)))
          (error "Batched frequency response word/order mismatch"))
        (push (list (cons "kind" "state")
                    (cons "body" (list (cons "frequency_version" 1) (cons "kind" "state") (cons "word" word)))
                    (cons "reply" (list (cons "frequency_version" 1) (cons "status" "state")
                                        (cons "persisted" :false) (cons "applied" :false) (cons "state" common)))) items)))
    (nreverse items)))

(defun wnn-fexchange--progress (run completed)
  (when (> completed (or (plist-get run :confirmed) 0))
    (setf (plist-get run :confirmed) completed)
    (when (plist-get run :progress-function)
      (funcall (plist-get run :progress-function) completed))))

(defun wnn-fexchange--batch-done (run)
  (cl-incf (plist-get run :offset) (length (plist-get run :batch)))
  (wnn-fexchange--progress run (plist-get run :offset))
  (setf (plist-get run :phase) 'prepare))

(defun wnn-fexchange--write-next (run)
  (setf (plist-get run :capability) nil (plist-get run :backend) nil)
  (let ((tickets (plist-get run :write-tickets)))
    (while (and (eq run wnn-fexchange--active)
                (not (plist-get run :cancel-requested))
                (< (plist-get run :write-index) (length tickets))
                (eq :false (wnn-fproto--get "needed" (aref tickets (plist-get run :write-index)))))
      (cl-incf (plist-get run :write-index))
      (wnn-fexchange--progress run (+ (plist-get run :offset) (plist-get run :write-index))))
    (when (eq run wnn-fexchange--active)
      (cond
       ((plist-get run :cancel-requested)
        (wnn-fexchange--finish-now run (or (plist-get run :stop-status) 'cancelled)))
       ((= (plist-get run :write-index) (length tickets))
        (wnn-fexchange--batch-done run))
       (t (setf (plist-get run :phase) 'write-read))))))

(defun wnn-fexchange--one-write-result (result)
  (unless (and (vectorp result) (= 1 (length result))) (error "One write acknowledgement required"))
  (aref result 0))

(defun wnn-fexchange--prepared (run records)
  "Validate prepared RECORDS before exposing them to the HTTP stage."
  (let ((words (plist-get run :batch)))
    (unless (and (vectorp records) (= (length words) (length records)))
      (error "Unexpected prepared batch"))
    (dotimes (index (length words))
      (unless (equal (aref words index)
                     (wnn-fproto--get "word" (wnn-fproto--get "body" (aref records index))))
        (error "Prepared word differs from scheduled word")))
    (setf (plist-get run :records) records (plist-get run :index) 0
          (plist-get run :replies) nil (plist-get run :phase) 'http)))

(defun wnn-fexchange--consume (run)
  (let ((response (plist-get run :response)))
    (when response
      (setf (plist-get run :response) nil)
      (unless (eq 'response (car response))
        (setf (plist-get run :last-async-status) (car response)
              (plist-get run :failure-stage) (plist-get run :phase))
        (signal 'wnn-frequency-async-error (list (car response))))
      (when (eq 'http-wait (plist-get run :phase))
        (setf (plist-get run :query-attempt) 0
              (plist-get run :retry-at) nil))
      (pcase (plist-get run :phase)
        ('write-plan-wait
         (let ((tickets (cdr response)) (words (plist-get run :batch)))
           (unless (and (vectorp tickets) (= (length tickets) (length words)))
             (error "Unexpected write tickets"))
           (dotimes (index (length words))
             (let ((ticket (aref tickets index)))
               (wnn-fproto--object ticket '("row" "common" "needed"))
               (unless (and (equal (aref words index) (wnn-fproto--get "word" (wnn-fproto--get "row" ticket)))
                            (memq (wnn-fproto--get "needed" ticket) '(t :false)))
                 (error "Invalid write ticket"))))
           (setf (plist-get run :write-tickets) tickets (plist-get run :write-index) 0)
           (wnn-fexchange--write-next run)))
        ('write-arm-wait
         (let* ((ack (wnn-fexchange--one-write-result (cdr response)))
                (kind (wnn-fproto--get "kind" ack)))
           (cond
            ((equal kind "unchanged")
             (cl-incf (plist-get run :write-index))
             (wnn-fexchange--progress run (+ (plist-get run :offset) (plist-get run :write-index)))
             (if (plist-get run :cancel-requested) (wnn-fexchange--finish-now run (or (plist-get run :stop-status) 'cancelled))
               (wnn-fexchange--write-next run)))
            ((equal kind "writing")
             (wnn-fwrite--validate-capability (plist-get run :identity) ack)
             (setf (plist-get run :capability) ack
                   (plist-get run :phase) (if (or (plist-get run :cancel-requested)
                                                (plist-get run :retry-after-abort)) 'write-abort 'write-rpc)))
            (t (error "Unexpected write arming result")))))
        ('write-complete-wait
         (let ((ack (wnn-fexchange--one-write-result (cdr response))))
           (unless (and (equal "complete" (wnn-fproto--get "kind" ack))
                        (equal (wnn-fproto--get "word" ack)
                               (wnn-fproto--get "word" (wnn-fproto--get "pending" (plist-get run :capability)))))
             (error "Unexpected write completion"))
           (cl-incf (plist-get run :writes))
           (setf (plist-get run :capability) nil)
           (cl-incf (plist-get run :write-index))
           (wnn-fexchange--progress run (+ (plist-get run :offset) (plist-get run :write-index)))
           (if (plist-get run :cancel-requested) (wnn-fexchange--finish-now run (or (plist-get run :stop-status) 'cancelled))
             (wnn-fexchange--write-next run))))
        ('write-abort-wait
         (let ((ack (wnn-fexchange--one-write-result (cdr response))))
           (unless (equal "not_written" (wnn-fproto--get "kind" ack)) (error "Write abort was not confirmed"))
           (setf (plist-get run :capability) nil)
           (if (plist-get run :cancel-requested)
               (wnn-fexchange--finish-now run (or (plist-get run :stop-status) 'cancelled)
                                          'input-or-context-changed)
             ;; Input or learning changed before SET.  The child proved that
             ;; nothing was written and released our gate.  Re-observe the
             ;; whole current batch after idle; old tickets are now stale.
             (setf (plist-get run :retry-after-abort) nil
                   (plist-get run :backend) nil
                   (plist-get run :phase) 'prepare))))
        ('sample-plan-wait
         (let ((tickets (cdr response)) (words (plist-get run :batch)))
           (unless (and (vectorp tickets) (= (length tickets) (length words)))
             (error "Unexpected observation tickets"))
           (dotimes (index (length words))
             (let ((ticket (aref tickets index)))
               (wnn-fproto--object ticket '("revision" "row"))
               (unless (equal (aref words index) (wnn-fproto--get "word" (wnn-fproto--get "row" ticket)))
                 (error "Observation ticket word differs"))))
           (setf (plist-get run :tickets) tickets (plist-get run :index) 0
                 (plist-get run :observations) nil (plist-get run :phase) 'sample)))
        ('sample-record-wait
         (let* ((items (cdr response))
                (acks (and (vectorp items)
                           (vconcat (mapcar (lambda (item)
                                             (wnn-fproto--object item '("observation" "request"))
                                             (wnn-fproto--get "observation" item)) items))))
                (words (plist-get run :batch)))
           (unless (and (vectorp acks) (= (length acks) (length words)))
             (error "Unexpected observation acknowledgements"))
           (dotimes (index (length words))
             (let ((ack (aref acks index)))
               (wnn-fproto--object ack '("word" "reference_frequency" "contribution_total" "changed"))
               (unless (and (equal (aref words index) (wnn-fproto--get "word" ack))
                            (memq (wnn-fproto--get "changed" ack) '(t :false)))
                 (error "Invalid observation acknowledgement"))
               (when (eq t (wnn-fproto--get "changed" ack)) (cl-incf (plist-get run :changed)))))
           (wnn-fexchange--prepared
            run (vconcat (mapcar (lambda (item) (wnn-fproto--get "request" item)) items)))))
        ('prepare-wait (wnn-fexchange--prepared run (cdr response)))
        ('http-wait
         (let* ((envelope (plist-get run :envelope))
                (kind (wnn-fproto--get "kind" envelope))
                (items (if (equal kind "states")
                           (wnn-fexchange--state-replies envelope (cdr response))
                         (list (append envelope (list (cons "reply" (cdr response))))))))
           (dolist (item items) (push item (plist-get run :replies)))
           (cl-incf (plist-get run (if (equal kind "contribution") :sent :fetched)) (length items))
           (cl-incf (plist-get run :index) (length items))
           (setf (plist-get run :request) nil
                 (plist-get run :phase)
                 (if (= (plist-get run :index) (length (plist-get run :records))) 'store 'http))))
        ('store-wait
         (let ((acks (cdr response)) (words (plist-get run :batch)))
           (unless (and (vectorp acks) (= (length acks) (length words)))
             (error "Unexpected reconciliation acknowledgements"))
           (dotimes (index (length words))
             (let ((ack (aref acks index)))
               (wnn-fproto--object ack '("word" "state_status"))
               (unless (and (equal (aref words index) (wnn-fproto--get "word" ack))
                            (equal "ready" (wnn-fproto--get "state_status" ack)))
                 (signal 'wnn-sync-frequency-review-required '("Vocabulary review required after receipt persistence")))))
           (if (plist-get run :writer)
               (setf (plist-get run :phase) 'write-plan)
             (wnn-fexchange--batch-done run))))
        (_ (error "Unexpected asynchronous phase"))))))

(defun wnn-fexchange--can-step (run)
  "Allow metadata cleanup during input, but never start dictionary RPC then."
  (let* ((wnn-sync-frequency-exchange-idle-delay
          (or (plist-get run :idle-delay) wnn-sync-frequency-exchange-idle-delay))
         (eligible (wnn-fexchange--eligible)) (phase (plist-get run :phase)))
    (setf (plist-get run :stage-eligible) eligible)
    (cond
     ((plist-get run :rpc-active) nil)
     (eligible t)
     ((memq phase '(write-arm-wait write-rpc))
      ;; Input resumed after arming; no SET/SAVE has been dispatched yet.
      (setf (plist-get run :retry-after-abort) t)
      (when (eq phase 'write-rpc) (setf (plist-get run :phase) 'write-abort))
      t)
     ((memq phase '(write-complete-wait write-abort write-abort-wait)) t)
     (t nil))))

(defun wnn-fexchange--retry-query (run failure)
  "Delay only transient read queries; never retry a contribution or worker."
  (when (and (eq (car failure) 'wnn-frequency-async-error)
             (eq (plist-get run :phase) 'http-wait)
             (member (wnn-fproto--get "kind" (plist-get run :envelope))
                     '("state" "states"))
             (memq (cadr failure) '(start-error transport-error timeout
                                  http-429 http-502 http-503 http-504))
             (< (plist-get run :query-attempt) (plist-get run :query-limit)))
    (let ((delay (* (plist-get run :query-delay)
                    (expt 2 (plist-get run :query-attempt)))))
      ;; Invalidate the retired callback before waiting.  No journal/RPC work
      ;; occurs here; the overall deadline and cancellation remain active.
      (cl-incf (plist-get run :token))
      (cl-incf (plist-get run :query-attempt))
      (cl-incf (plist-get run :query-retries))
      (setf (plist-get run :request) nil
            (plist-get run :retry-at) (+ (float-time) delay)
            (plist-get run :phase) 'http)
      (wnn-fexchange--schedule run)
      t)))

(defun wnn-fexchange--step (run)
  (when (eq run wnn-fexchange--active)
    (setf (plist-get run :timer) nil)
    (condition-case failure
        (if (not (wnn-fexchange--can-step run))
            (wnn-fexchange--schedule run)
          (let ((start (float-time)))
            (wnn-fclient--config (plist-get run :identity))
            (unless (equal wnn-sync-target-lock-program (plist-get run :helper))
              (error "Frequency lock helper changed"))
            (unless (funcall (plist-get run :context-check))
              (if (memq (plist-get run :phase) '(write-arm-wait write-rpc write-complete-wait write-abort write-abort-wait))
                  (progn
                    ;; No new RPC after a target/vocabulary change.  Finish
                    ;; metadata for a confirmed save, or abort before SET.
                    (setf (plist-get run :cancel-requested) t
                          (plist-get run :stop-status) (or (plist-get run :stop-status) 'interrupted))
                    (when (eq 'write-rpc (plist-get run :phase))
                      (setf (plist-get run :phase) 'write-abort)))
                (error "Frequency context changed")))
            (wnn-fexchange--consume run)
            (when (and (eq run wnn-fexchange--active) (eq 'prepare (plist-get run :phase))
                       (= (plist-get run :offset) (length (plist-get run :words))))
              (wnn-fexchange--finish-now run 'done))
            (when (and (eq run wnn-fexchange--active)
                       (or (plist-get run :stage-eligible) (eq 'write-abort (plist-get run :phase))))
              (pcase (plist-get run :phase)
		('write-plan
		 (wnn-fexchange--worker-job run "write-plan" (plist-get run :batch) 'write-plan-wait))
		('write-read
		 (let* ((ticket (aref (plist-get run :write-tickets) (plist-get run :write-index)))
			(backend (funcall (plist-get run :writer) (wnn-sync-frequency-state--copy ticket)))
			(wnn-sync--local-operation t) (wnn-sync--rpc-busy t)
			(snapshot (funcall (wnn-sync-frequency-backend-read backend))))
                   (setf (plist-get run :backend) backend)
                   (wnn-fexchange--worker-job
                    run "write-arm"
                    (vector (list (cons "ticket" ticket) (cons "snapshot" snapshot)
                                  (cons "transaction_id" (wnn-sync-frequency-apply--id)))) 'write-arm-wait)))
		('write-rpc
		 (let ((result (unwind-protect
                                   (progn
                                     (setf (plist-get run :rpc-active) t)
                                     (wnn-sync-frequency-write-rpc
                                      (plist-get run :identity) (plist-get run :lock)
                                      (plist-get run :capability) (plist-get run :backend)))
				 (setf (plist-get run :rpc-active) nil))))
                   (pcase (wnn-fproto--get "kind" result)
                     ("saved"
                      (wnn-fexchange--worker-job
                       run "write-complete"
                       (vector (list (cons "capability" (plist-get run :capability))
                                     (cons "snapshot" (wnn-fproto--get "snapshot" result)))) 'write-complete-wait))
                     ("not_written" (setf (plist-get run :phase) 'write-abort))
                     (_ (error "Unexpected dictionary write result")))))
		('write-abort
		 (wnn-fexchange--worker-job run "write-abort" (vector (plist-get run :capability)) 'write-abort-wait))
		('prepare
		 (let ((offset (plist-get run :offset)) (words (plist-get run :words)))
                   (if (= offset (length words)) (wnn-fexchange--finish run 'done)
                     (let ((batch (cl-subseq words offset (min (length words) (+ offset (plist-get run :batch-size))))))
                       (setf (plist-get run :batch) batch)
                       (if (plist-get run :observer)
                           (wnn-fexchange--worker-job run "sample-plan" batch 'sample-plan-wait)
			 (wnn-fexchange--worker-job run "prepare" batch 'prepare-wait))))))
		('sample
		 (let* ((ticket (aref (plist-get run :tickets) (plist-get run :index)))
			(wnn-sync--local-operation t) (wnn-sync--rpc-busy t)
			(snapshot (funcall (plist-get run :observer)
                                           (wnn-sync-frequency-state--copy ticket))))
                   ;; Sampling reads exactly one word per event-loop stage.
                   (push (list (cons "ticket" ticket) (cons "snapshot" snapshot))
			 (plist-get run :observations))
                   (cl-incf (plist-get run :index))
                   (cl-incf (plist-get run :observed))
                   (when (= (plist-get run :index) (length (plist-get run :tickets)))
                     (setf (plist-get run :phase) 'sample-record))))
		('sample-record
		 (wnn-fexchange--worker-job run "sample-prepare"
                                            (vconcat (reverse (plist-get run :observations))) 'sample-record-wait))
		('prepare-requests
		 (wnn-fexchange--worker-job run "prepare" (plist-get run :batch) 'prepare-wait))
		('http (wnn-fexchange--http run))
		('store
		 (wnn-fexchange--worker-job run "reconcile"
                                            (vconcat (reverse (plist-get run :replies))) 'store-wait))))
            (setf (plist-get run :max-local) (max (plist-get run :max-local) (- (float-time) start)))
            ;; Waiting stages wake on response or the single overall deadline.
            (when (and (eq run wnn-fexchange--active)
                       (not (memq (plist-get run :phase) '(write-plan-wait write-arm-wait write-complete-wait write-abort-wait sample-plan-wait sample-record-wait prepare-wait http-wait store-wait))))
              (wnn-fexchange--schedule run))))
      ((error quit)
       (unless (wnn-fexchange--retry-query run failure)
         (if (and (eq (car failure) 'wnn-sync-frequency-vocabulary-ahead)
                  (eq (plist-get run :phase) 'write-read)
                  (not (plist-get run :capability)))
             (wnn-fexchange--finish run 'interrupted (car failure))
           (wnn-fexchange--finish run (if (eq 'quit (car failure)) 'cancelled 'failed)
                                  (if (eq (car failure) 'wnn-sync-frequency-vocabulary-ahead)
                                      'wnn-sync-frequency-review-required (car failure)))))))))

(defun wnn-sync-frequency-exchange-start
    (identity epoch file lock helper words context-check &optional callback observer writer progress-function)
  "Explicitly exchange already observed WORDS without blocking for I/O.
Use the original journal FILE/IDENTITY/EPOCH and target LOCK/HELPER.  WORDS
must be a vector of unique enrolled words.  CONTEXT-CHECK is a mandatory
local, read-only predicate rechecking target/vocabulary context before each
stage.  It must not prompt, make HTTP, or write dictionaries.  This scheduler
does not enable daily sync.  Optional OBSERVER reads
one ticket's word in a short idle stage and returns a normalized snapshot;
it must recheck the actual connection, local entry and vocabulary generation,
preserve NOW, and never set/save frequencies.  The child rejects stale tickets
before atomically recording growth.  Without OBSERVER, exchange saved growth
only.  Optional WRITER is a factory taking a write ticket and returning the
existing checked backend.  It enables explicit durable SET/SAVE application;
only supply it after the full caller/target/vocabulary preflight.  Cancellation
finishes or safely aborts one in-flight word; unknown RPC outcomes retain the
journal and shared gate for inspection.  This is not automatic recovery.
Persisted unconfirmed requests are replayed first, with their original ID
and body.  A later run prepares any newer observed contribution.  Confirmed
unchanged contributions use a common-state query instead of resending."
  (when wnn-fexchange--active (user-error "Frequency exchange already running"))
  (wnn-fclient--config identity)
  (wnn-sync-frequency-state--uuid epoch)
  (wnn-fworker--timeouts)
  (unless (and (functionp context-check) (or (null callback) (functionp callback))
               (or (null observer) (functionp observer))
               (or (null progress-function) (functionp progress-function))
               (or (null writer) (and observer (functionp writer)))
               (integerp wnn-sync-frequency-exchange-batch-size)
               (<= 1 wnn-sync-frequency-exchange-batch-size 32)
               (numberp wnn-sync-frequency-exchange-idle-delay)
               (>= wnn-sync-frequency-exchange-idle-delay 0)
               (numberp wnn-sync-frequency-exchange-timeout)
               (> wnn-sync-frequency-exchange-timeout 0)
               (integerp wnn-sync-frequency-exchange-query-retries)
               (<= 0 wnn-sync-frequency-exchange-query-retries 5)
               (numberp wnn-sync-frequency-exchange-query-retry-delay)
               (> wnn-sync-frequency-exchange-query-retry-delay 0)
               (vectorp words) (<= (length words) 10000))
    (error "Invalid explicit frequency exchange parameters"))
  (dolist (path (list file lock helper))
    (unless (and (stringp path) (file-name-absolute-p path) (not (file-remote-p path)))
      (error "Local absolute exchange paths required")))
  (let ((seen (make-hash-table :test #'equal)))
    (mapc (lambda (word)
            (let ((key (wnn-sync-frequency-state--word word)))
              (when (gethash key seen) (error "Duplicate exchange word"))
              (puthash key t seen))) words))
  (unless (wnn-sync--auto-auth-ready-p) (user-error "Authenticate explicitly first"))
  (let ((run (list :identity (wnn-sync-frequency-state--copy identity) :epoch epoch
                   :file file :lock lock :helper helper
                   :words (wnn-sync-frequency-state--copy words) :context-check context-check
                   :idle-delay wnn-sync-frequency-exchange-idle-delay
                   :callback callback :observer observer :writer writer :progress-function progress-function :confirmed 0 :batch-size wnn-sync-frequency-exchange-batch-size
                   :offset 0 :sent 0 :fetched 0 :http-requests 0
                   :query-attempt 0 :query-retries 0 :retry-at nil
                   :query-limit wnn-sync-frequency-exchange-query-retries
                   :query-delay wnn-sync-frequency-exchange-query-retry-delay
                   :last-async-status nil :failure-stage nil
                   :batch-queries wnn-sync-frequency-exchange-batch-queries :token 0 :phase 'prepare :max-local 0.0
                   :timer nil :deadline-timer nil :request nil :worker nil :response nil
                   :batch nil :records nil :index 0 :replies nil :envelope nil
                   :tickets nil :observations nil :observed 0 :changed 0
                   :write-tickets nil :write-index 0 :capability nil :backend nil
                   :writes 0 :retry-after-abort nil :cancel-requested nil :rpc-active nil :stop-status nil :stop-failure nil :stage-eligible nil)))
    (setq wnn-sync-frequency-exchange-last-result nil wnn-fexchange--active run)
    (setf (plist-get run :deadline-timer)
          (run-at-time wnn-sync-frequency-exchange-timeout nil
                       #'wnn-fexchange--finish run 'expired))
    (wnn-fexchange--schedule run)
    run))
(provide 'wnn-sync-frequency-exchange)
;;; wnn-sync-frequency-exchange.el ends here
