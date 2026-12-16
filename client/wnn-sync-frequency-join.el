;;; wnn-sync-frequency-join.el --- Durable new-word join intents -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit local journal only.  No HTTP, RPC, startup hooks, state or plan edits.
;; Callers hold the vocabulary target lock for preparation and acknowledgement.
;;; Code:
(require 'wnn-sync-word-origin)
(require 'wnn-sync-frequency-protocol)

(defcustom wnn-sync-frequency-join-directory
  (locate-user-emacs-file "wnn-sync/frequency/join/")
  "Private local join intents.  Never share these files through SVN."
  :type 'directory :group 'wnn-sync-frequency-state)

(defalias 'wnn-fjoin--get #'wnn-sync-frequency-state--get)

(defun wnn-fjoin--origin-identity (identity)
  (wnn-sync-frequency-state--identity identity)
  (mapcar (lambda (key) (cons key (wnn-fjoin--get key identity)))
          '("source" "server_url" "auth_user" "target")))

(defun wnn-fjoin--origin (identity operation)
  (let ((loaded (wnn-origin--read (wnn-origin--file operation nil)
                                  (wnn-fjoin--origin-identity identity))))
    (unless (and loaded (equal "created_zero" (wnn-fjoin--get "state" (car loaded))))
      (error "Join requires confirmed local zero creation"))
    loaded))

(defun wnn-fjoin--file (operation create)
  (wnn-sync-frequency-state--uuid operation)
  (unless (and (file-name-absolute-p wnn-sync-frequency-join-directory)
               (not (file-remote-p wnn-sync-frequency-join-directory)))
    (error "Absolute local join directory required"))
  (let ((directory (file-name-as-directory
                    (file-truename wnn-sync-frequency-join-directory))))
    (when (and create (not (file-exists-p directory)))
      (make-directory directory t) (set-file-modes directory #o700))
    (when (file-exists-p directory)
      (wnn-origin--private (directory-file-name directory) t))
    (expand-file-name (concat operation ".json") directory)))

(defun wnn-fjoin--body (identity epoch origin expected request)
  (wnn-sync-frequency-state--uuid epoch)
  (wnn-sync-frequency-state--uuid expected)
  (wnn-sync-frequency-state--uuid request)
  (let* ((record (car origin)) (change (wnn-fjoin--get "change" record))
         (word (wnn-fjoin--get "word" change)))
    (wnn-sync-frequency-state--word word)
    `(("frequency_version" . 1) ("kind" . "join") ("request_id" . ,request)
      ("epoch_id" . ,epoch) ("participant_id" . ,(wnn-fjoin--get "participant_id" identity))
      ("source" . ,(wnn-fjoin--get "source" identity)) ("word" . ,word)
      ("expected_add_operation_id" . ,expected)
      ("origin" . (("operation_id" . ,(wnn-fjoin--get "operation_id" change))
                    ("state" . "created_zero") ("before_match_count" . 0)
                    ("entry_id" . ,(wnn-fjoin--get "entry_id" record))
                    ("initial_frequency" . 0))))))

(defun wnn-fjoin--receipt (receipt body)
  (wnn-sync-frequency-state--object receipt
   '("request_id" "epoch_id" "participant_id" "word_generation" "recorded_at"))
  (dolist (key '("request_id" "epoch_id" "participant_id"))
    (unless (equal (wnn-fjoin--get key receipt) (wnn-fjoin--get key body))
      (error "Join receipt does not confirm this request")))
  (wnn-sync-frequency-state--uuid (wnn-fjoin--get "word_generation" receipt))
  (wnn-fproto--time (wnn-fjoin--get "recorded_at" receipt))
  receipt)

(defun wnn-fjoin--validate (record identity epoch operation origin)
  (wnn-sync-frequency-state--object record
   '("join_version" "identity" "epoch_id" "origin_operation_id" "origin_sha256"
     "phase" "body" "receipt" "state_status"))
  (let* ((body (wnn-fjoin--get "body" record))
         (phase (wnn-fjoin--get "phase" record))
         (receipt (wnn-fjoin--get "receipt" record))
         (status (wnn-fjoin--get "state_status" record)))
    (unless (and (eql 1 (wnn-fjoin--get "join_version" record))
                 (equal (wnn-sync-frequency-state--identity identity)
                        (wnn-sync-frequency-state--identity
                         (wnn-fjoin--get "identity" record)))
                 (equal epoch (wnn-fjoin--get "epoch_id" record))
                 (equal operation (wnn-fjoin--get "origin_operation_id" record))
                 (equal (secure-hash 'sha256 (cdr origin))
                        (wnn-fjoin--get "origin_sha256" record))
                 (equal body (wnn-fjoin--body
                              identity epoch origin
                              (wnn-fjoin--get "expected_add_operation_id" body)
                              (wnn-fjoin--get "request_id" body))))
      (error "Join identity, creation evidence or request changed"))
    (cond
     ((equal phase "prepared")
      (unless (and (eq :null receipt) (eq :null status))
        (error "Prepared join contains a receipt")))
     ((member phase '("accepted" "held"))
      (wnn-fjoin--receipt receipt body)
      (unless (if (equal phase "accepted") (equal status "ready")
                (member status '("epoch_mismatch" "word_deleted" "word_unknown"
                                  "word_generation_mismatch" "frequency_rebase_required"
                                  "word_frequency_not_initialized")))
        (error "Invalid join state status")))
     (t (error "Unknown join phase"))))
  record)

(defun wnn-fjoin--read (file identity epoch operation origin)
  (let ((wnn-sync-frequency-state--max-bytes 65536))
    (when-let* ((raw (wnn-sync-frequency-state--read-bytes file)))
      (with-temp-buffer
        (insert (decode-coding-string raw 'utf-8-unix)) (goto-char (point-min))
        (let ((record (wnn-sync-frequency-state--parse)))
          (skip-chars-forward " \t\r\n") (unless (eobp) (error "Trailing join data"))
          (wnn-fjoin--validate record identity epoch operation origin)
          (cons record raw))))))

(defun wnn-fjoin--write (file record previous identity epoch operation origin)
  (unless (eq t (file-locked-p file)) (error "Join file lock required"))
  (wnn-fjoin--validate record identity epoch operation origin)
  (unless (equal previous (cdr (wnn-fjoin--read file identity epoch operation origin)))
    (error "Join journal changed"))
  (let* ((json-null :null) (json-false :false)
         (content (concat (json-encode record) "\n")) temporary)
    (when (> (string-bytes content) 65536) (error "Join record too large"))
    (unwind-protect
        (progn
          (setq temporary (make-temp-file
                           (expand-file-name ".join-" (file-name-directory file))))
          (set-file-modes temporary #o600)
          (let ((coding-system-for-write 'utf-8-unix) (write-region-inhibit-fsync nil))
            (write-region content nil temporary nil 'silent))
          (wnn-origin--guard)
          (rename-file temporary file (not (null previous)))
          (setq temporary nil))
      (when (and temporary (file-exists-p temporary)) (delete-file temporary)))))

(defun wnn-sync-frequency-join-prepare (identity epoch operation expected-add)
  "Save a join intent from confirmed OPERATION before any network request.
IDENTITY includes the existing participant and target; EPOCH is unchanged.
EXPECTED-ADD is the caller's latest vocabulary add guard.  Repeated calls
keep the saved request ID/body.  Changed guards are held for review.
No dictionary query or network request is performed."
  (wnn-origin--guard)
  (let* ((origin (wnn-fjoin--origin identity operation))
         (file (wnn-fjoin--file operation t)))
    (wnn-origin--locked
     file
     (lambda ()
       (let* ((old (wnn-fjoin--read file identity epoch operation origin))
              (record
               (or (car old)
                   `(("join_version" . 1) ("identity" . ,identity) ("epoch_id" . ,epoch)
                     ("origin_operation_id" . ,operation)
                     ("origin_sha256" . ,(secure-hash 'sha256 (cdr origin)))
                     ("phase" . "prepared")
                     ("body" . ,(wnn-fjoin--body identity epoch origin expected-add
                                                (wnn-sync--uuid)))
                     ("receipt" . :null) ("state_status" . :null)))))
         (unless (equal expected-add
                        (wnn-fjoin--get "expected_add_operation_id"
                                        (wnn-fjoin--get "body" record)))
           (error "Join vocabulary guard changed; saved intent retained"))
         (unless old
           (wnn-fjoin--write file record nil identity epoch operation origin))
         (copy-tree record))))))

(defun wnn-sync-frequency-join-acknowledge (identity epoch operation response)
  "Persist a matching server RESPONSE for the saved OPERATION join intent.
A receipt is not a dictionary save.  Deleted/stale generations become held.
No frequency state or plan is expanded here."
  (wnn-origin--guard)
  (let* ((origin (wnn-fjoin--origin identity operation))
         (file (wnn-fjoin--file operation nil)))
    (wnn-origin--locked
     file
     (lambda ()
       (let* ((old (wnn-fjoin--read file identity epoch operation origin))
              (record (car old)) (body (wnn-fjoin--get "body" record))
              (receipt (wnn-fjoin--get "receipt" response))
              (common (wnn-fjoin--get "state" response))
              (status (wnn-fjoin--get "state_status" response)))
         (unless record (error "No durable join intent"))
         (wnn-sync-frequency-state--object response
          '("frequency_version" "status" "persisted" "applied" "receipt"
            "state" "state_status"))
         (unless (and (eql 1 (wnn-fjoin--get "frequency_version" response))
                      (member (wnn-fjoin--get "status" response) '("joined" "replayed"))
                      (eq t (wnn-fjoin--get "persisted" response))
                      (eq :false (wnn-fjoin--get "applied" response)))
           (error "Unconfirmed join receipt"))
         (wnn-fjoin--receipt receipt body)
         ;; JSON object order is not part of receipt identity.
         (setq receipt (mapcar (lambda (key) (cons key (wnn-fjoin--get key receipt)))
                               '("request_id" "epoch_id" "participant_id"
                                 "word_generation" "recorded_at")))
         (unless (or (eq :null (wnn-fjoin--get "receipt" record))
                     (equal receipt (wnn-fjoin--get "receipt" record)))
           (error "Server join receipt changed"))
         (if (equal status "ready")
             (progn
               (unless (and (equal (wnn-sync-frequency-state--word
                                   (wnn-fjoin--get "word" common))
                                  (wnn-sync-frequency-state--word
                                   (wnn-fjoin--get "word" body)))
                            (equal (wnn-fjoin--get "word_generation" receipt)
                                   (wnn-fjoin--get "word_generation" common))
                            (eql 0 (wnn-fjoin--get "initial_frequency" common)))
                 (error "Join snapshot does not match zero baseline generation"))
               ;; Validate the snapshot without importing it or guessing local growth.
               (wnn-fproto--common common
                `(("identity" . ,identity) ("epoch_id" . ,epoch)
                  ("words" . [(("word" . ,(wnn-fjoin--get "word" body))
                               ("word_generation" . ,(wnn-fjoin--get "word_generation" receipt))
                               ("initial_frequency" . 0)
                               ("contribution_total" . ,wnn-sync-frequency-state--max-integer))])))
               (when (equal "held" (wnn-fjoin--get "phase" record))
                 (error "Held join requires explicit review")))
           (unless (eq :null common) (error "Held join must not include a state")))
         (let ((updated (copy-tree record)))
           (setf (alist-get "phase" updated nil nil #'equal)
                 (if (equal status "ready") "accepted" "held")
                 (alist-get "receipt" updated nil nil #'equal) receipt
                 (alist-get "state_status" updated nil nil #'equal) status)
           (unless (equal updated record)
             (wnn-fjoin--write file updated (cdr old) identity epoch operation origin))
           (copy-tree updated)))))))

(provide 'wnn-sync-frequency-join)
;;; wnn-sync-frequency-join.el ends here
