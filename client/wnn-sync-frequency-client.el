;;; wnn-sync-frequency-client.el --- Explicit frequency exchange -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Foreground building blocks only.  No timer, startup configuration or live
;; enrollment is installed.  HTTP is always outside target/JSON locks.
;;; Code:
(require 'wnn-sync-frequency-protocol)
(require 'wnn-sync-frequency-tamago)

(defun wnn-fclient--config (identity)
  (wnn-sync-frequency-state--identity identity)
  (wnn-sync--endpoint)
  (unless (and (equal wnn-sync-server-url (wnn-fproto--get "server_url" identity))
               (equal wnn-sync-auth-user (wnn-fproto--get "auth_user" identity))
               (equal (or wnn-sync-source (system-name)) (wnn-fproto--get "source" identity)))
    (error "Frequency configuration differs from its persistent identity")))

(defun wnn-fclient--commit (file state raw identity epoch guard)
  (funcall guard)
  (setf (alist-get "revision" state nil nil #'equal) (1+ (wnn-fproto--get "revision" state)))
  (wnn-sync-frequency-state--write file state raw identity epoch))

(defun wnn-fclient--edit (identity epoch lock-file function)
  (wnn-sync-frequency-apply--call
   identity epoch lock-file
   (lambda (file state raw guard)
     (wnn-sync-frequency-apply--gate-clear state guard)
     (unless (eql 4 (wnn-fproto--get "frequency_state_version" state))
       (error "Explicit v4 exchange upgrade required"))
     (let* ((changed nil)
            (result (catch 'wnn-fclient--unchanged
                      (prog1 (funcall function state) (setq changed t)))))
       (when changed (wnn-fclient--commit file state raw identity epoch guard))
       (wnn-sync-frequency-state--copy result)))))

(defun wnn-sync-frequency-client-upgrade (identity epoch lock-file)
  "Explicitly upgrade a clear v3 journal to v4; preserve exact .v3.bak bytes."
  (wnn-sync-frequency-apply--call
   identity epoch lock-file
   (lambda (file state raw guard)
     (wnn-sync-frequency-apply--gate-clear state guard)
     (unless (eql 4 (wnn-fproto--get "frequency_state_version" state))
       (let ((backup (concat file ".v3.bak")) temporary)
         (if (or (file-exists-p backup) (file-symlink-p backup))
             (unless (equal raw (cdr (wnn-sync-frequency-state--read backup identity epoch)))
               (error "Frequency v3 backup differs; do not overwrite"))
           (unwind-protect
               (progn
                 (setq temporary (make-temp-file (concat file ".backup-")))
                 (set-file-modes temporary #o600)
                 (let ((coding-system-for-write 'no-conversion) (write-region-inhibit-fsync nil))
                   (write-region raw nil temporary nil 'silent))
                 (rename-file temporary backup nil)
                 (setq temporary nil))
             (when (and temporary (file-exists-p temporary)) (delete-file temporary)))))
       (setf (alist-get "frequency_state_version" state nil nil #'equal) 4)
       (setq state (append state (list (cons "exchange" (list (cons "requests" [])
                                                              (cons "common" []) (cons "applied" []))))))
       (wnn-fclient--commit file state raw identity epoch guard))
     state)))

(defun wnn-fclient--list (state name)
  (wnn-fproto--get name (wnn-fproto--get "exchange" state)))

;; A view belongs only to one already validated, locked metadata transaction.
;; No cache crosses reads, timers, HTTP, RPC, or a change to words/generations.
(defvar wnn-fclient--view-state nil)
(defvar wnn-fclient--view-common nil)
(defvar wnn-fclient--view-requests nil)
(defvar wnn-fclient--view-pending nil)
(defvar wnn-fclient--view-totals nil)
(defconst wnn-fclient--batch-limit 32)

(defun wnn-fclient--index-request (state record)
  (when (eq state wnn-fclient--view-state)
    (let* ((body (wnn-fproto--get "body" record))
           (word (wnn-sync-frequency-state--word (wnn-fproto--get "word" body)))
           (total (cons word (wnn-fproto--get "contribution_total" body))))
      (puthash (wnn-fproto--get "request_id" body) record wnn-fclient--view-requests)
      (when (eq :null (wnn-fproto--get "receipt" record))
        (puthash word record wnn-fclient--view-pending))
      (unless (gethash total wnn-fclient--view-totals)
        (puthash total record wnn-fclient--view-totals)))))

(defun wnn-fclient--with-view (state function)
  "Call metadata-only FUNCTION with private indexes for validated STATE."
  (let ((wnn-fclient--view-state state)
        (wnn-fclient--view-common (make-hash-table :test #'equal))
        (wnn-fclient--view-requests (make-hash-table :test #'equal))
        (wnn-fclient--view-pending (make-hash-table :test #'equal))
        (wnn-fclient--view-totals (make-hash-table :test #'equal))
        (wnn-sync-frequency-state--indexed-state state)
        (wnn-sync-frequency-state--word-index (make-hash-table :test #'equal)))
    (mapc (lambda (row)
            (puthash (wnn-sync-frequency-state--word (wnn-fproto--get "word" row))
                     row wnn-sync-frequency-state--word-index))
          (wnn-fproto--get "words" state))
    (mapc (lambda (common)
            (puthash (wnn-sync-frequency-state--word (wnn-fproto--get "word" common))
                     common wnn-fclient--view-common))
          (wnn-fclient--list state "common"))
    (mapc (lambda (record) (wnn-fclient--index-request state record))
          (wnn-fclient--list state "requests"))
    (funcall function)))

(defun wnn-fclient--batch-size (items)
  (unless (and (vectorp items) (<= (length items) wnn-fclient--batch-limit))
    (error "Expected at most %d frequency items" wnn-fclient--batch-limit)))

(defun wnn-fclient--edit-batch (identity epoch lock-file items function)
  "Apply metadata ITEMS with one read/commit; no HTTP or dictionary RPC.
Any error/quit before commit leaves the original journal bytes intact."
  (wnn-fclient--edit
   identity epoch lock-file
   (lambda (state)
     (wnn-fclient--with-view
      state
      (lambda ()
        (let ((changed nil) results)
          (mapc (lambda (item)
                  (push (catch 'wnn-fclient--unchanged
                          (prog1 (funcall function state item) (setq changed t)))
                        results)) items)
          (setq results (vconcat (nreverse results)))
          (if changed results (throw 'wnn-fclient--unchanged results))))))))

(defun wnn-fclient--common (state word)
  (let ((key (wnn-sync-frequency-state--word word)))
    (if (eq state wnn-fclient--view-state)
        (gethash key wnn-fclient--view-common)
      (cl-find key (wnn-fclient--list state "common")
               :test #'equal :key (lambda (x) (wnn-sync-frequency-state--word (wnn-fproto--get "word" x)))))))

(defun wnn-fclient--request (state id)
  (or (if (eq state wnn-fclient--view-state)
          (gethash id wnn-fclient--view-requests)
        (cl-find id (wnn-fclient--list state "requests") :test #'equal
                 :key (lambda (r) (wnn-fproto--get "request_id" (wnn-fproto--get "body" r)))))
      (error "No persisted frequency request with this ID")))

(defun wnn-fclient--prepare (state identity epoch word)
  "Prepare one request in the caller's metadata transaction."
  (let* ((row (or (wnn-sync-frequency-state--find state word) (error "Word not enrolled")))
         (requests (wnn-fclient--list state "requests"))
         (key (wnn-sync-frequency-state--word word))
         (pending (if (eq state wnn-fclient--view-state)
                      (gethash key wnn-fclient--view-pending)
                    (cl-find-if (lambda (r) (and (eq :null (wnn-fproto--get "receipt" r))
                                                 (equal (wnn-sync-frequency-state--word word)
                                                        (wnn-sync-frequency-state--word
                                                         (wnn-fproto--get "word" (wnn-fproto--get "body" r)))))) requests))))
    (or (when pending (throw 'wnn-fclient--unchanged pending))
        (let ((existing (if (eq state wnn-fclient--view-state)
                            (gethash (cons key (wnn-fproto--get "contribution_total" row)) wnn-fclient--view-totals)
                          (cl-find-if (lambda (r)
					(let ((body (wnn-fproto--get "body" r)))
					  (and (equal (wnn-sync-frequency-state--word word)
						      (wnn-sync-frequency-state--word (wnn-fproto--get "word" body)))
					       (eql (wnn-fproto--get "contribution_total" body)
						    (wnn-fproto--get "contribution_total" row))))) requests))))
          (when existing (throw 'wnn-fclient--unchanged existing)))
        (let ((record
               (list (cons "receipt" :null)
                     (cons "body"
                           (list (cons "frequency_version" 1) (cons "kind" "contribution")
                                 (cons "request_id" (wnn-sync-frequency-apply--id))
                                 (cons "epoch_id" epoch) (cons "word" (wnn-sync-frequency-state--copy word))
                                 (cons "word_generation" (wnn-fproto--get "word_generation" row))
                                 (cons "participant_id" (wnn-fproto--get "participant_id" identity))
                                 (cons "source" (wnn-fproto--get "source" identity))
                                 (cons "contribution_total" (wnn-fproto--get "contribution_total" row))
                                 (cons "observed_at" (wnn-sync--timestamp)))))))
          (setf (alist-get "requests" (wnn-fproto--get "exchange" state) nil nil #'equal)
                (vconcat requests (vector record)))
          (wnn-fclient--index-request state record)
          record))))

(defun wnn-sync-frequency-client-prepare (identity epoch lock-file word)
  "Persist a request for WORD; retain any unresolved ID/body unchanged."
  (wnn-fclient--edit identity epoch lock-file
                     (lambda (state) (wnn-fclient--prepare state identity epoch word))))

(defun wnn-sync-frequency-client-prepare-many (identity epoch lock-file words)
  "Prepare unique WORDS with one journal read and at most one save.
WORDS is a vector of at most 32 words.  This does not observe or change a
dictionary, send HTTP, or acquire credentials.  An unresolved request wins."
  (wnn-fclient--batch-size words)
  (let ((seen (make-hash-table :test #'equal)))
    (mapc (lambda (word)
            (let ((key (wnn-sync-frequency-state--word word)))
              (when (gethash key seen) (error "Duplicate word in frequency batch"))
              (puthash key t seen))) words))
  (if (= (length words) 0) []
    (wnn-fclient--config identity)
    (wnn-fclient--edit-batch identity epoch lock-file words
                             (lambda (state word) (wnn-fclient--prepare state identity epoch word)))))

(defun wnn-fclient--items (common)
  (sort (mapcar (lambda (x) (list (wnn-fproto--get "participant_id" x)
                                  (wnn-fproto--get "source" x) (wnn-fproto--get "contribution_total" x)))
                (wnn-fproto--get "contributions" common))
        (lambda (a b) (string< (car a) (car b)))))

(defun wnn-fclient--remember (state common)
  (cl-block wnn-fclient--remember
	    (wnn-fproto--common common state)
	    (let ((old (wnn-fclient--common state (wnn-fproto--get "word" common))))
	      (when old
		(when (< (wnn-fproto--get "revision" common) (wnn-fproto--get "revision" old))
		  (cl-return-from wnn-fclient--remember nil))
		(unless (= (wnn-fproto--get "initial_frequency" old) (wnn-fproto--get "initial_frequency" common))
		  (error "Initial common frequency changed"))
		(if (= (wnn-fproto--get "revision" common) (wnn-fproto--get "revision" old))
		    (unless (equal (wnn-fclient--items old) (wnn-fclient--items common))
		      (error "Same common revision has different contributions"))
		  (dolist (item (wnn-fclient--items old))
		    (let ((new (assoc (car item) (wnn-fclient--items common))))
		      (unless (and new (equal (nth 1 item) (nth 1 new)) (>= (nth 2 new) (nth 2 item)))
			(error "Common contributions decreased")))))
		(when (< (wnn-fproto--get "vocabulary_sequence" common) (wnn-fproto--get "vocabulary_sequence" old))
		  (cl-return-from wnn-fclient--remember nil)))
	      (when (equal old common) (cl-return-from wnn-fclient--remember old))
	      (let ((saved (wnn-sync-frequency-state--copy common)))
		(setf (alist-get "common" (wnn-fproto--get "exchange" state) nil nil #'equal)
		      (vconcat (cl-remove-if (lambda (x) (wnn-fproto--same-word x common))
					     (wnn-fclient--list state "common")) (vector saved)))
		(when (eq state wnn-fclient--view-state)
		  (puthash (wnn-sync-frequency-state--word (wnn-fproto--get "word" common))
			   saved wnn-fclient--view-common)))
	      common)))

(defun wnn-fclient--response (buffer)
  "Read only a bounded, successful JSON response; do not log its contents."
  (unless (buffer-live-p buffer) (error "Missing frequency response"))
  (with-current-buffer buffer
    (goto-char (point-min))
    (unless (looking-at "HTTP/[0-9.]+ 200\\(?: \\|$\\)") (error "Frequency HTTP request failed"))
    (unless (re-search-forward "\r?\n\r?\n" nil t) (error "Missing response headers"))
    (let ((start (point)) (case-fold-search t))
      (save-excursion
        (goto-char (point-min))
        (unless (re-search-forward "^Content-Type:[ \t]*application/json\\(?:[; \t\r]\\|$\\)" start t)
          (error "Frequency response is not JSON")))
      (let* ((raw (buffer-substring-no-properties start (point-max)))
             (text (decode-coding-string raw 'utf-8-unix)))
        (unless (and (<= (length raw) 65536) (equal raw (encode-coding-string text 'utf-8-unix)))
          (error "Invalid or oversized frequency response"))
        (with-temp-buffer
          (insert text) (goto-char (point-min))
          (let ((json-object-type 'alist) (json-key-type 'string) (json-array-type 'vector)
                (json-null :null) (json-false :false))
            (prog1 (wnn-sync-frequency-state--parse)
              (skip-chars-forward " \t\r\n")
              (unless (eobp) (error "Trailing frequency JSON")))))))))

(defun wnn-fclient--http (identity suffix body prompt)
  (wnn-fclient--config identity)
  (let* ((url (wnn-sync--endpoint)) (secret (wnn-sync--secret url prompt)) buffer)
    (unwind-protect
        (progn
          ;; No target lock, state lock or RPC scope is held across HTTP.
          (setq buffer (wnn-sync--post (concat wnn-sync-server-url suffix) body secret))
          (wnn-fclient--response buffer))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun wnn-sync-frequency-client-send (identity epoch lock-file request-id &optional prompt)
  "Send a persisted request, retaining its ID and body after every failure.
This is an explicit foreground call.
Automatic/background integration is pending."
  (wnn-fclient--config identity)
  (let* ((state (wnn-sync-frequency-state-read identity epoch))
         (record (wnn-fclient--request state request-id))
         (body (wnn-fproto--get "body" record))
         (reply (wnn-fclient--http identity "frequency/contributions" body prompt)))
    (wnn-sync-frequency-client-accept-receipt
     identity epoch lock-file request-id body reply)))

(defun wnn-fclient--accept-receipt (current identity request-id body reply)
  "Validate and merge one reply in an existing metadata transaction."
  (wnn-fproto--object reply '("frequency_version" "status" "persisted" "applied" "receipt" "state" "state_status"))
  (unless (and (eql 1 (wnn-fproto--get "frequency_version" reply))
               (member (wnn-fproto--get "status" reply) '("accepted" "unchanged" "replayed"))
               (eq t (wnn-fproto--get "persisted" reply)) (eq :false (wnn-fproto--get "applied" reply)))
    (error "Invalid frequency acceptance response"))
  (wnn-fproto--receipt (wnn-fproto--get "receipt" reply) body)
  (unless (or (equal "replayed" (wnn-fproto--get "status" reply))
              (equal (wnn-fproto--get "status" reply) (wnn-fproto--get "result" (wnn-fproto--get "receipt" reply))))
    (error "Frequency receipt result mismatch"))
  (let ((saved (wnn-fclient--request current request-id))
        (common (wnn-fproto--get "state" reply))
        (old-common (wnn-fclient--common current (wnn-fproto--get "word" body))))
    (unless (equal body (wnn-fproto--get "body" saved)) (error "Saved frequency request changed"))
    (if (eq common :null)
        (unless (and (equal "replayed" (wnn-fproto--get "status" reply))
                     (member (wnn-fproto--get "state_status" reply)
                             '("word_deleted" "word_unknown" "word_frequency_not_initialized"
                               "word_generation_mismatch" "frequency_rebase_required" "epoch_mismatch")))
          (error "Unexplained missing common state"))
      (unless (equal "ready" (wnn-fproto--get "state_status" reply)) (error "Common state is not ready"))
      (unless (wnn-fproto--same-word common body) (error "Response word differs from request"))
      (let ((own (cl-find (wnn-fproto--get "participant_id" identity)
                          (wnn-fproto--get "contributions" common) :test #'equal
                          :key (lambda (item) (wnn-fproto--get "participant_id" item)))))
        (unless (and (>= (wnn-fproto--get "revision" common)
                         (wnn-fproto--get "accepted_revision" (wnn-fproto--get "receipt" reply)))
                     (>= (if own (wnn-fproto--get "contribution_total" own) 0)
                         (wnn-fproto--get "contribution_total" body)))
          (error "Common state does not contain the accepted contribution")))
      (wnn-fclient--remember current common))
    (let ((old (wnn-fproto--get "receipt" saved)) (new (wnn-fproto--get "receipt" reply)))
      (unless (or (eq old :null)
                  (cl-every (lambda (pair) (equal (cdr pair) (wnn-fproto--get (car pair) new))) old))
        (error "Previously accepted receipt changed"))
      (when (and (equal old new)
                 (or (eq common :null) (equal common old-common)))
        (throw 'wnn-fclient--unchanged reply)))
    (setf (alist-get "receipt" saved nil nil #'equal)
          (wnn-sync-frequency-state--copy (wnn-fproto--get "receipt" reply)))
    (when (eq current wnn-fclient--view-state)
      (let ((key (wnn-sync-frequency-state--word (wnn-fproto--get "word" body))))
        (when (eq saved (gethash key wnn-fclient--view-pending))
          (remhash key wnn-fclient--view-pending))))
    reply))

(defun wnn-sync-frequency-client-accept-receipt
    (identity epoch lock-file request-id body reply)
  "Persist one validated receipt; no HTTP or dictionary RPC is performed."
  (wnn-fclient--config identity)
  (wnn-fclient--edit identity epoch lock-file
		     (lambda (current) (wnn-fclient--accept-receipt current identity request-id body reply))))

(defun wnn-sync-frequency-client-accept-receipts (identity epoch lock-file replies)
  "Persist up to 32 REPLIES atomically with one read and at most one save.
Each vector element has request_id, body, reply.  Every ID/body must match
its persisted request.  Any invalid element or failed commit preserves the
original file, so all entries remain recoverable by the same IDs.  No HTTP,
credential lookup or dictionary RPC is performed.  The caller must defer
this local stage until idle, outside URL callbacks and other Wnn operations."
  (wnn-fclient--batch-size replies)
  (let ((seen (make-hash-table :test #'equal)))
    (mapc (lambda (item)
            (wnn-fproto--object item '("request_id" "body" "reply"))
            (let ((id (wnn-fproto--get "request_id" item)))
              (wnn-sync-frequency-state--uuid id)
              (when (gethash id seen) (error "Duplicate request in frequency batch"))
              (puthash id t seen))) replies))
  (if (= (length replies) 0) []
    (wnn-fclient--config identity)
    (wnn-fclient--edit-batch
     identity epoch lock-file replies
     (lambda (state item)
       (wnn-fclient--accept-receipt state identity (wnn-fproto--get "request_id" item)
                                    (wnn-fproto--get "body" item) (wnn-fproto--get "reply" item))))))

(defun wnn-sync-frequency-client-reconcile (identity epoch lock-file items)
  "Persist mixed contribution/state replies in one metadata transaction.
ITEMS has at most 32 unique words, with exact kind/body/reply envelopes.
No dictionary observations, RPC, HTTP or authentication are performed."
  (wnn-fclient--batch-size items)
  (let ((seen (make-hash-table :test #'equal)))
    (mapc (lambda (item)
            (wnn-fproto--object item '("kind" "body" "reply"))
            (unless (member (wnn-fproto--get "kind" item) '("contribution" "state"))
              (error "Invalid reconciliation kind"))
            (let ((key (wnn-sync-frequency-state--word
                        (wnn-fproto--get "word" (wnn-fproto--get "body" item)))))
              (when (gethash key seen) (error "Duplicate reconciliation word"))
              (puthash key t seen))) items))
  (if (= (length items) 0) []
    (wnn-fclient--config identity)
    (wnn-fclient--edit-batch
     identity epoch lock-file items
     (lambda (state item)
       (let ((body (wnn-fproto--get "body" item))
             (reply (wnn-fproto--get "reply" item)))
         (let ((old-receipt (when (equal "contribution" (wnn-fproto--get "kind" item))
                              (wnn-fproto--get "receipt"
					       (wnn-fclient--request state (wnn-fproto--get "request_id" body)))))
               (old-common (wnn-fclient--common state (wnn-fproto--get "word" body))))
           (if (equal "contribution" (wnn-fproto--get "kind" item))
               (catch 'wnn-fclient--unchanged
		 (wnn-fproto--body body state)
		 (wnn-fclient--accept-receipt state identity
                                              (wnn-fproto--get "request_id" body) body reply)
		 ;; Successful acknowledgement only, never the full journal.
		 nil)
             (wnn-fproto--object body '("frequency_version" "kind" "word"))
             (wnn-fproto--object reply '("frequency_version" "status" "persisted" "applied" "state"))
             (unless (and (eql 1 (wnn-fproto--get "frequency_version" body))
                          (equal "state" (wnn-fproto--get "kind" body))
                          (eql 1 (wnn-fproto--get "frequency_version" reply))
                          (equal "state" (wnn-fproto--get "status" reply))
                          (eq :false (wnn-fproto--get "persisted" reply))
                          (eq :false (wnn-fproto--get "applied" reply))
                          (wnn-fproto--same-word body (wnn-fproto--get "state" reply)))
               (error "Invalid common frequency response"))
             (let* ((common (wnn-fproto--get "state" reply))
                    (old (wnn-fclient--common state (wnn-fproto--get "word" body))))
               ;; Validate even an unchanged response, before skipping its write.
               (wnn-fproto--common common state)
               (unless (equal old common) (wnn-fclient--remember state common))))
           (let ((ack (list (cons "word" (wnn-fproto--get "word" body))
			    (cons "state_status" (if (equal "contribution" (wnn-fproto--get "kind" item))
						     (wnn-fproto--get "state_status" reply) "ready")))))
             (if (and (equal old-common (wnn-fclient--common state (wnn-fproto--get "word" body)))
                      (or (equal "state" (wnn-fproto--get "kind" item))
                          (equal old-receipt
				 (wnn-fproto--get "receipt"
						  (wnn-fclient--request state (wnn-fproto--get "request_id" body))))))
		 (throw 'wnn-fclient--unchanged ack)
               ack))))))))

(defun wnn-sync-frequency-client-fetch (identity epoch lock-file word &optional prompt)
  "Explicitly cache one common state without modifying a dictionary."
  (wnn-fclient--config identity)
  (let ((local (wnn-sync-frequency-state-read identity epoch)))
    (unless (and local (eql 4 (wnn-fproto--get "frequency_state_version" local))
                 (wnn-sync-frequency-state--find local word))
      (error "Initialize and explicitly upgrade local frequency state first"))
    (wnn-sync-frequency-apply--clear local))
  (let ((reply (wnn-fclient--http
                identity "frequency/state"
                (list (cons "frequency_version" 1) (cons "kind" "state") (cons "word" word)) prompt)))
    (wnn-fproto--object reply '("frequency_version" "status" "persisted" "applied" "state"))
    (unless (and (eql 1 (wnn-fproto--get "frequency_version" reply))
                 (equal "state" (wnn-fproto--get "status" reply))
                 (eq :false (wnn-fproto--get "persisted" reply)) (eq :false (wnn-fproto--get "applied" reply))
                 (equal (wnn-sync-frequency-state--word word)
                        (wnn-sync-frequency-state--word (wnn-fproto--get "word" (wnn-fproto--get "state" reply)))))
      (error "Invalid common frequency response"))
    (wnn-fclient--edit identity epoch lock-file
		       (lambda (state)
			 (let ((common (wnn-fproto--get "state" reply)))
			   (when (equal common (wnn-fclient--common state word))
			     (throw 'wnn-fclient--unchanged common))
			   (wnn-fclient--remember state common))))))

(defun wnn-fclient--proof (identity common)
  "Require the exact vocabulary snapshot and no unresolved local word intent."
  (wnn-fclient--config identity)
  (let* ((progress (wnn-sync--read-progress (wnn-sync--progress-identity (wnn-fproto--get "target" identity))))
         (word (wnn-fproto--get "word" common))
         (change (and progress (cl-find-if (lambda (c) (equal (wnn-sync-frequency-state--word word)
                                                              (wnn-sync-frequency-state--word (wnn-fproto--get "word" c))))
                                           (wnn-fproto--get "words" progress)))))
    (unless (and progress (eq :null (wnn-fproto--get "pending" progress))
                 (eql (wnn-fproto--get "applied_sequence" progress) (wnn-fproto--get "vocabulary_sequence" common))
                 change (equal "add" (wnn-fproto--get "operation" change)))
      (signal 'wnn-sync-frequency-review-required '("Vocabulary snapshot has not been confirmed")))
    (dolist (record (wnn-sync-outbox-records))
      (when (wnn-fproto--same-word (wnn-fproto--get "change" record) common)
        (unless (and (eql 3 (wnn-fproto--get "outbox_version" record))
                     (equal (wnn-fproto--get "local_state" record) "saved")
                     (member (wnn-fproto--get "delivery_state" record) '("applied" "superseded"))
                     (equal (wnn-fproto--get "source" (wnn-fproto--get "change" record)) (wnn-fproto--get "source" identity))
                     (equal (wnn-fproto--get "local_target" record) (wnn-fproto--get "target" identity))
                     (equal (wnn-fproto--get "server_url" (wnn-fproto--get "server_receipt" record))
                            (wnn-fproto--get "server_url" identity)))
          (signal 'wnn-sync-frequency-review-required '("Unresolved local vocabulary intent")))))
    (list (cons "ready" t) (cons "word_generation" (wnn-fproto--get "word_generation" common)))))

(defun wnn-fclient--goal (identity common row)
  (let ((total (wnn-fproto--get "contribution_total" row)) (others 0))
    (mapc (lambda (item)
            (unless (equal (wnn-fproto--get "participant_id" item) (wnn-fproto--get "participant_id" identity))
              (setq others (+ others (wnn-fproto--get "contribution_total" item)))))
          (wnn-fproto--get "contributions" common))
    (let ((goal (max (wnn-fproto--get "reference_frequency" row)
                     (+ (wnn-fproto--get "initial_frequency" common) total others))))
      (wnn-fproto--integer goal)
      goal)))

(defun wnn-sync-frequency-client-apply (identity epoch lock-file word &optional checkpoint)
  "Apply cached state after local vocabulary proof, retaining unsent learning."
  (wnn-sync-frequency-tamago--idle)
  (let* ((state (wnn-sync-frequency-state-read identity epoch))
         (row (or (wnn-sync-frequency-state--find state word) (error "Word not enrolled")))
         (common (or (wnn-fclient--common state word) (error "Fetch a common frequency state first")))
         (generation (wnn-fproto--get "word_generation" row))
         (serial (wnn-fproto--get "entry_id" row))
         (wnn-sync--local-operation t) (wnn-sync--rpc-busy t)
         (proof (lambda () (wnn-fclient--proof identity common)))
         (planner (lambda (observed)
                    (let ((current (wnn-sync-frequency-state-read identity epoch)))
                      (unless (equal common (wnn-fclient--common current word)) (error "Common state changed"))
                      (wnn-fproto--common common current)
                      (wnn-fclient--goal identity common observed))))
         (result (wnn-sync-frequency-apply-run
                  identity epoch lock-file word generation serial planner
                  (wnn-sync-frequency-tamago--backend identity word generation serial proof) checkpoint))
         (saved-row (wnn-sync-frequency-state--find result word))
         (marker (list (cons "word" word) (cons "word_generation" generation)
                       (cons "revision" (wnn-fproto--get "revision" common))
                       (cons "local_total" (wnn-fproto--get "contribution_total" saved-row))
                       (cons "target_frequency" (wnn-fclient--goal identity common saved-row))
                       (cons "reference_frequency" (wnn-fproto--get "reference_frequency" saved-row)))))
    (wnn-fclient--edit
     identity epoch lock-file
     (lambda (current)
       (when (cl-find marker (wnn-fclient--list current "applied") :test #'equal)
         (throw 'wnn-fclient--unchanged marker))
       (setf (alist-get "applied" (wnn-fproto--get "exchange" current) nil nil #'equal)
             (vconcat (cl-remove-if (lambda (x) (wnn-fproto--same-word x marker)) (wnn-fclient--list current "applied"))
                      (vector marker)))
       marker))))

(defun wnn-sync-frequency-client-observe (identity epoch lock-file word)
  "Observe ordinary local learning using the cached vocabulary proof."
  (wnn-sync-frequency-tamago--idle)
  (let* ((state (wnn-sync-frequency-state-read identity epoch))
         (row (or (wnn-sync-frequency-state--find state word) (error "Word not enrolled")))
         (common (or (wnn-fclient--common state word) (error "Fetch common state first")))
         (generation (wnn-fproto--get "word_generation" row))
         (serial (wnn-fproto--get "entry_id" row))
         (wnn-sync--local-operation t) (wnn-sync--rpc-busy t))
    (wnn-sync-frequency-apply-observe
     identity epoch lock-file word generation serial
     (wnn-sync-frequency-tamago--backend identity word generation serial
                                         (lambda () (wnn-fclient--proof identity common))))))

(defun wnn-sync-frequency-client-sync-word (identity epoch lock-file word &optional prompt)
  "One explicit foreground exchange; does not install automatic synchronization.
Fetch, observe, persist a request, send, then apply only a ready common state."
  (wnn-sync-frequency-tamago--idle)
  ;; Recover an existing unknown HTTP result before a state query can reject a
  ;; since-deleted word.  Never manufacture a new ID to replace that request.
  (let* ((local (wnn-sync-frequency-state-read identity epoch))
         (pending (cl-find-if
                   (lambda (record)
                     (and (eq :null (wnn-fproto--get "receipt" record))
                          (equal (wnn-sync-frequency-state--word word)
                                 (wnn-sync-frequency-state--word
                                  (wnn-fproto--get "word" (wnn-fproto--get "body" record))))))
                   (wnn-fclient--list local "requests"))))
    (when pending
      (let ((reply (wnn-sync-frequency-client-send
                    identity epoch lock-file (wnn-fproto--get "request_id" (wnn-fproto--get "body" pending)) prompt)))
        (unless (equal "ready" (wnn-fproto--get "state_status" reply))
          (signal 'wnn-sync-frequency-review-required '("Receipt recovered; vocabulary needs review"))))))
  (wnn-sync-frequency-client-fetch identity epoch lock-file word prompt)
  (wnn-sync-frequency-client-observe identity epoch lock-file word)
  (let* ((record (wnn-sync-frequency-client-prepare identity epoch lock-file word))
         (id (wnn-fproto--get "request_id" (wnn-fproto--get "body" record)))
         (reply (wnn-sync-frequency-client-send identity epoch lock-file id prompt)))
    (unless (equal "ready" (wnn-fproto--get "state_status" reply))
      (signal 'wnn-sync-frequency-review-required '("Accepted request has no usable common state")))
    (wnn-sync-frequency-client-apply identity epoch lock-file word)))

(provide 'wnn-sync-frequency-client)
;;; wnn-sync-frequency-client.el ends here
