;;; wnn-sync-frequency-join-reader.el --- Incremental private origin reader -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit read-only steps, no timers or automatic enrollment.  Origin writers
;; publish by atomic rename.  Directory pins plus a second bounded content pass
;; detect changes during a scan; the result is advisory, not a locked snapshot.
;; Persisted provenance and live state must still be checked before enrollment.
;;; Code:
(require 'wnn-sync-frequency-join-candidates)

(defconst wnn-fjr--raw-byte-pattern
  (concat "[" (string #x3fff80) "-" (string #x3fffff) "]")
  "Emacs raw-byte characters left by invalid UTF-8 decoding.")

(cl-defstruct (wnn-fjr--reader (:constructor wnn-fjr--create))
  configured directory pin names classifier signatures (cursor 0) (phase 'reading) result)

(defun wnn-fjr--signature (file directory)
  "Check private FILE and return stable identity/metadata excluding atime."
  (wnn-origin--private file directory)
  (let ((a (file-attributes file 'integer)))
    (unless a (error "Origin storage disappeared"))
    (list (file-attribute-device-number a) (file-attribute-inode-number a)
          (file-attribute-size a) (file-attribute-modification-time a)
          (file-attribute-status-change-time a) (file-modes file)
          (file-attribute-user-id a) (file-attribute-link-number a))))

(defun wnn-fjr--names (directory)
  "List the complete bounded set, refusing temporary or unexpected entries."
  ;; Include dots in the count: 1027 guarantees rejection of >1024 records.
  (let ((names (delete "." (delete ".." (directory-files directory nil nil t 1027)))))
    (when (> (length names) 1024) (error "Origin directory exceeds reader limit"))
    (dolist (name names)
      (unless (and (string-suffix-p ".json" name)
                   (equal name (concat (file-name-base name) ".json")))
        (error "Origin directory contains temporary or unexpected files"))
      (wnn-sync-frequency-state--uuid (file-name-base name)))
    (vconcat (sort names #'string-lessp))))

(defun wnn-fjr--check (reader)
  "Check the configured location and directory pin without listing records."
  (unless (and (equal (wnn-fjr--reader-directory reader)
                      (file-name-as-directory
                       (file-truename (wnn-fjr--reader-configured reader))))
               (equal (wnn-fjr--reader-pin reader)
                      (wnn-fjr--signature
                       (directory-file-name (wnn-fjr--reader-directory reader)) t)))
    (error "Origin directory changed; restart the read-only scan")))

(defun wnn-fjr--bytes (file)
  "Read at most 65537 bytes and reject oversized origins."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file nil 0 65537)
    (when (> (buffer-size) 65536) (error "Origin record too large"))
    (buffer-string)))

(defun wnn-fjr--parse (bytes identity file)
  (let ((decoded (decode-coding-string bytes 'utf-8-unix)))
    (when (or (string-match-p wnn-fjr--raw-byte-pattern decoded)
              (not (equal bytes (encode-coding-string decoded 'utf-8-unix))))
      (error "Invalid UTF-8 origin"))
    (with-temp-buffer
      (insert decoded) (goto-char (point-min))
    (let* ((json-object-type 'alist) (json-key-type 'string) (json-array-type 'vector)
           (json-null :null) (json-false :false)
           (record (wnn-sync-frequency-state--parse)))
      (skip-chars-forward " \t\r\n")
      (unless (eobp) (error "Trailing origin JSON"))
      (wnn-origin--validate record identity file)))))

(defun wnn-sync-frequency-join-reader-begin (identity progress state &optional directory)
  "Prepare an explicit read-only scan of private origin DIRECTORY.
Default to `wnn-sync-word-origin-directory'.  Never create missing storage.
The caller supplies stable vocabulary/frequency snapshots; revision pins in
results are advisory and must be checked again before actual enrollment."
  (let ((configured (or directory wnn-sync-word-origin-directory)))
    (unless (and (stringp configured) (file-name-absolute-p configured)
                 (not (file-remote-p configured)))
      (error "Absolute local origin directory required"))
    (let* ((resolved (file-name-as-directory (file-truename configured)))
           (pin (wnn-fjr--signature (directory-file-name resolved) t))
           (names (wnn-fjr--names resolved))
           (reader (wnn-fjr--create
                    :configured (copy-sequence configured) :directory resolved :pin pin :names names
                    :classifier (wnn-sync-frequency-join-candidates-begin identity progress state)
                    :signatures (make-hash-table :test #'equal))))
      (wnn-fjr--check reader)
      reader)))

(defun wnn-sync-frequency-join-reader-step (reader &optional limit)
  "Read or verify at most LIMIT origin files (default 8, maximum 32).
Return only phase/count information.  No candidates are returned before the
whole set is read and verified.  Errors or C-g invalidate READER; begin anew.
The final directory listing is bounded by the 1024-record limit, but is not
incremental.  No RPC, HTTP, file writes, timers or enrollment occur here."
  (unless (and (wnn-fjr--reader-p reader)
               (memq (wnn-fjr--reader-phase reader) '(reading verifying finalizing)))
    (error "Origin reader is not active"))
  (let ((phase (wnn-fjr--reader-phase reader))
        (limit (or limit 8)))
    (setf (wnn-fjr--reader-phase reader) 'failed)
    (unless (and (integerp limit) (<= 1 limit 32)) (error "Reader step limit must be 1..32"))
    (wnn-fjr--check reader)
    (if (eq phase 'finalizing)
        (progn
          (unless (equal (wnn-fjr--reader-names reader)
                         (wnn-fjr--names (wnn-fjr--reader-directory reader)))
            (error "Origin record set changed"))
          (wnn-fjr--check reader)
          (setf (wnn-fjr--reader-result reader)
                (wnn-sync-frequency-join-candidates-finish (wnn-fjr--reader-classifier reader))
                (wnn-fjr--reader-phase reader) 'done))
      (let* ((names (wnn-fjr--reader-names reader))
             (end (min (length names) (+ (wnn-fjr--reader-cursor reader) limit))) records)
        (while (< (wnn-fjr--reader-cursor reader) end)
          (let* ((name (aref names (wnn-fjr--reader-cursor reader)))
                 (file (expand-file-name name (wnn-fjr--reader-directory reader)))
                 (before (wnn-fjr--signature file nil))
                 (bytes (wnn-fjr--bytes file))
                 (hash (secure-hash 'sha256 bytes)))
            (unless (equal before (wnn-fjr--signature file nil))
              (error "Origin file changed during read"))
            (if (eq phase 'reading)
                (progn
                  (push (wnn-fjr--parse bytes
                         (wnn-fjc--scan-identity (wnn-fjr--reader-classifier reader)) file) records)
                  (puthash name (list before hash) (wnn-fjr--reader-signatures reader)))
              (unless (equal (list before hash)
                             (gethash name (wnn-fjr--reader-signatures reader)))
                (error "Origin contents changed; restart the read-only scan")))
            (cl-incf (wnn-fjr--reader-cursor reader))))
        (wnn-fjr--check reader)
        (when (eq phase 'reading)
          (wnn-sync-frequency-join-candidates-add
           (wnn-fjr--reader-classifier reader) (vconcat (nreverse records))))
        (if (= end (length names))
            (setf (wnn-fjr--reader-cursor reader) 0
                  (wnn-fjr--reader-phase reader) (if (eq phase 'reading) 'verifying 'finalizing))
          (setf (wnn-fjr--reader-phase reader) phase))))
    (list :phase (wnn-fjr--reader-phase reader) :cursor (wnn-fjr--reader-cursor reader)
          :total (length (wnn-fjr--reader-names reader)))))

(defun wnn-sync-frequency-join-reader-result (reader)
  "Return an independent advisory result only after READER is done."
  (unless (and (wnn-fjr--reader-p reader) (eq 'done (wnn-fjr--reader-phase reader)))
    (error "Origin scan has no complete result"))
  ;; Catch atomic publication after finalization but before the caller asks.
  (wnn-fjr--check reader)
  (wnn-sync-frequency-state--copy (wnn-fjr--reader-result reader)))

(defun wnn-sync-frequency-join-reader-cancel (reader)
  "Discard READER without changing any persistent file or dictionary."
  (unless (wnn-fjr--reader-p reader) (error "Invalid origin reader"))
  (setf (wnn-fjr--reader-phase reader) 'cancelled
        (wnn-fjr--reader-result reader) nil
        (wnn-fjr--reader-classifier reader) nil
        (wnn-fjr--reader-signatures reader) nil)
  t)

(provide 'wnn-sync-frequency-join-reader)
;;; wnn-sync-frequency-join-reader.el ends here
