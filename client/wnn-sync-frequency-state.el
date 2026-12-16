;;; wnn-sync-frequency-state.el --- Local frequency checkpoints -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; H-05a: JSON state only.  No Tamago, HTTP, startup hook or timer is installed.
;; Version 1 stores observations; v2 adds applications; v3 adds a shared gate.
;; Each file belongs to one identity/epoch.  Do not share it through SVN.
;;; Code:
(require 'cl-lib)
(require 'json)
(require 'subr-x)
(autoload 'wnn-sync-frequency-protocol-validate-exchange "wnn-sync-frequency-protocol")

(defgroup wnn-sync-frequency-state nil
  "Local checkpoints for FreeWnn frequency sharing."
  :group 'applications)
(defcustom wnn-sync-frequency-state-file
  (locate-user-emacs-file "wnn-sync/frequency/state.json")
  "Private local JSON data file, separate from configuration and the outbox.
Loading this library never creates the file."
  :type 'file :group 'wnn-sync-frequency-state)
(defconst wnn-sync-frequency-state--max-integer 9007199254740991)
(defconst wnn-sync-frequency-state--max-bytes (* 8 1024 1024))
(defconst wnn-sync-frequency-state--max-words 10000)
(defconst wnn-sync-frequency-state--frequencies
  (cl-loop for b from 0 to 126
           collect (if (<= b 4) b
                     (let ((c (ash b -2)))
                       (+ (* (- b (* c 2)) (1+ c)) (ash c -1))))))

(defun wnn-sync-frequency-state--get (key object)
  (alist-get key object nil nil #'equal))
(defun wnn-sync-frequency-state--object (object keys)
  "Check exact schema keys once, without closures or per-key count scans."
  (unless (and (proper-list-p object) (= (length object) (length keys)))
    (error "Invalid or duplicate frequency state keys"))
  (let ((seen 0))
    (dolist (pair object)
      (unless (and (consp pair) (stringp (car pair)))
        (error "Invalid or duplicate frequency state keys"))
      (let ((remaining keys) (bit 1))
        (while (and remaining (not (equal (car pair) (car remaining))))
          (setq remaining (cdr remaining) bit (ash bit 1)))
        (unless (and remaining (zerop (logand seen bit)))
          (error "Invalid or duplicate frequency state keys"))
        (setq seen (logior seen bit))))))

(defun wnn-sync-frequency-state--text (value)
  (unless (and (stringp value) (< 0 (length value)) (<= (length value) 4096)
               (cl-loop for char across value
                        always (and (>= char 32) (/= char 127) (<= char #x10ffff)
                                    (not (<= #xd800 char #xdfff)))))
    (error "Invalid frequency state text")))
(defun wnn-sync-frequency-state--uuid (value)
  (unless (and (stringp value)
               (string-match-p
                "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'"
                value))
    (error "Invalid frequency state UUID")))
(defun wnn-sync-frequency-state--integer (value)
  (unless (and (integerp value) (<= 0 value wnn-sync-frequency-state--max-integer))
    (error "Invalid frequency state integer")))
(defun wnn-sync-frequency-state--frequency (value)
  (unless (and (integerp value) (memq value wnn-sync-frequency-state--frequencies))
    (error "Not a normal observable frequency; inspect before continuing")))
(defun wnn-sync-frequency-state--word (word)
  (wnn-sync-frequency-state--object
   word '("dictionary" "reading" "surface" "part_of_speech"))
  (unless (equal "ud" (wnn-sync-frequency-state--get "dictionary" word))
    (error "Only ud is supported"))
  (dolist (key '("reading" "surface" "part_of_speech"))
    (let ((value (wnn-sync-frequency-state--get key word)))
      (wnn-sync-frequency-state--text value)
      (when (> (length value) 255) (error "Word text too long"))))
  (mapcar (lambda (key) (wnn-sync-frequency-state--get key word))
          '("dictionary" "reading" "surface" "part_of_speech")))
(defun wnn-sync-frequency-state--identity (identity)
  (wnn-sync-frequency-state--object
   identity '("server_url" "auth_user" "source" "participant_id" "target"))
  (dolist (key '("server_url" "auth_user" "source"))
    (wnn-sync-frequency-state--text (wnn-sync-frequency-state--get key identity)))
  (unless (string-match-p "\\`https://[^/@?#[:space:]]+\\(?:/[^?#[:space:]]*\\)?\\'"
                          (wnn-sync-frequency-state--get "server_url" identity))
    (error "Expected HTTPS endpoint without credentials, query or fragment"))
  (wnn-sync-frequency-state--uuid
   (wnn-sync-frequency-state--get "participant_id" identity))
  (let ((target (wnn-sync-frequency-state--get "target" identity)))
    (wnn-sync-frequency-state--object
     target '("server_host" "server_service" "environment" "dictionary_path"))
    (dolist (key '("server_host" "server_service" "environment" "dictionary_path"))
      (wnn-sync-frequency-state--text (wnn-sync-frequency-state--get key target)))
    (unless (and (string-match-p "\\`[0-9]+\\'"
                                 (wnn-sync-frequency-state--get "server_service" target))
                 (<= 1 (string-to-number
                        (wnn-sync-frequency-state--get "server_service" target)) 65535)
                 (string-prefix-p "/" (wnn-sync-frequency-state--get "dictionary_path" target)))
      (error "Invalid jserver port or dictionary path"))
    ;; JSON object member order is not part of the endpoint identity.
    (append (mapcar (lambda (key) (wnn-sync-frequency-state--get key identity))
                    '("server_url" "auth_user" "source" "participant_id"))
            (mapcar (lambda (key) (wnn-sync-frequency-state--get key target))
                    '("server_host" "server_service" "environment" "dictionary_path")))))

(defun wnn-sync-frequency-state--quantize (value)
  "Return the normal observable value after Wnn compression of VALUE."
  (wnn-sync-frequency-state--integer value)
  (setq value (min value 2063))
  (if (<= value 4) value
    (let* ((twice (* 2 value))
           (c (logand (1+ (floor (sqrt (1+ twice)))) -2))
           (encoded (min 126 (+ c (/ twice c) -2)))
           (group (ash encoded -2)))
      (+ (* (- encoded (* 2 group)) (1+ group)) (ash group -1)))))

(defun wnn-sync-frequency-state--copy (value)
  (cond ((stringp value) (copy-sequence value))
        ((consp value) (cons (wnn-sync-frequency-state--copy (car value))
                            (wnn-sync-frequency-state--copy (cdr value))))
        ((vectorp value) (vconcat (mapcar #'wnn-sync-frequency-state--copy value)))
        (t value)))

(defvar wnn-sync-frequency-state--indexed-state nil)
(defvar wnn-sync-frequency-state--word-index nil)

(defun wnn-sync-frequency-state--find (state word)
  (let ((key (wnn-sync-frequency-state--word word)))
    (if (and (eq state wnn-sync-frequency-state--indexed-state)
             (hash-table-p wnn-sync-frequency-state--word-index))
        (gethash key wnn-sync-frequency-state--word-index)
      (cl-find key (wnn-sync-frequency-state--get "words" state) :test #'equal
               :key (lambda (row)
                      (wnn-sync-frequency-state--word
                       (wnn-sync-frequency-state--get "word" row)))))))

(defun wnn-sync-frequency-state--pending (state)
  (let ((pending (wnn-sync-frequency-state--get "pending" state)))
    (unless (eq pending :null)
      (wnn-sync-frequency-state--object
       pending '("transaction_id" "phase" "word" "word_generation" "entry_id"
                 "before_frequency" "before_now" "contribution_total"
                 "target_frequency" "expected_frequency" "readback_frequency"))
      (wnn-sync-frequency-state--uuid (wnn-sync-frequency-state--get "transaction_id" pending))
      (let* ((phase (wnn-sync-frequency-state--get "phase" pending))
             (row (wnn-sync-frequency-state--find
                   state (wnn-sync-frequency-state--get "word" pending)))
             (goal (wnn-sync-frequency-state--get "target_frequency" pending))
             (expected (wnn-sync-frequency-state--get "expected_frequency" pending))
             (readback (wnn-sync-frequency-state--get "readback_frequency" pending)))
        (unless (and row (member phase '("prepared" "writing" "applied" "saved" "complete")))
          (error "Invalid pending frequency phase or word"))
        (dolist (key '("word_generation" "entry_id" "contribution_total"))
          (unless (equal (wnn-sync-frequency-state--get key row)
                         (wnn-sync-frequency-state--get key pending))
            (error "Pending frequency identity changed")))
        (wnn-sync-frequency-state--frequency (wnn-sync-frequency-state--get "before_frequency" pending))
        (wnn-sync-frequency-state--frequency expected)
        (wnn-sync-frequency-state--integer goal)
        (unless (and (= (wnn-sync-frequency-state--get "reference_frequency" row)
                        (if (equal phase "complete") readback
                          (wnn-sync-frequency-state--get "before_frequency" pending)))
                     (memq (wnn-sync-frequency-state--get "before_now" pending) '(0 1))
                     (>= goal (+ (wnn-sync-frequency-state--get "initial_frequency" row)
                                 (wnn-sync-frequency-state--get "contribution_total" row)))
                     (>= expected (wnn-sync-frequency-state--get "before_frequency" pending))
                     (= expected (wnn-sync-frequency-state--quantize goal))
                     (if (member phase '("saved" "complete"))
                         (progn
                           (wnn-sync-frequency-state--frequency readback)
                           (>= readback (wnn-sync-frequency-state--get "before_frequency" pending)))
                       (eq readback :null))
                     (or (not (equal phase "complete"))
                         (memq (wnn-sync-frequency-state--get "frequency_state_version" state) '(3 4))))
          (error "Inconsistent pending frequency plan"))))))

(defun wnn-sync-frequency-state--validate (state identity epoch)
  ;; Build only while validating this exact state.  Every row is still fully
  ;; checked before pending/exchange validation uses the index.  Never cache
  ;; across reads: another state or a later revision must be validated anew.
  (let ((wnn-sync-frequency-state--indexed-state state)
        (wnn-sync-frequency-state--word-index (make-hash-table :test #'equal)))
    (wnn-sync-frequency-state--identity identity)
    (wnn-sync-frequency-state--uuid epoch)
    (let ((version (wnn-sync-frequency-state--get "frequency_state_version" state)))
      (unless (memq version '(1 2 3 4)) (error "Unknown frequency state version"))
      (wnn-sync-frequency-state--object
       state (append '("frequency_state_version" "identity" "epoch_id" "revision" "words")
                     (when (>= version 2) '("target_lock" "pending"))
                     (when (= version 4) '("exchange"))))
      (unless (and (equal (wnn-sync-frequency-state--identity identity)
                          (wnn-sync-frequency-state--identity
                           (wnn-sync-frequency-state--get "identity" state)))
                   (equal epoch (wnn-sync-frequency-state--get "epoch_id" state)))
	(error "Frequency state identity or epoch mismatch"))
      (wnn-sync-frequency-state--integer (wnn-sync-frequency-state--get "revision" state))
      (let ((words (wnn-sync-frequency-state--get "words" state))
            (seen wnn-sync-frequency-state--word-index))
	(unless (and (vectorp words) (<= (length words) wnn-sync-frequency-state--max-words))
          (error "Invalid frequency words array"))
	(mapc
	 (lambda (row)
           (wnn-sync-frequency-state--object
            row '("word" "word_generation" "entry_id" "initial_frequency"
                  "reference_frequency" "contribution_total"))
           (let ((key (wnn-sync-frequency-state--word
                       (wnn-sync-frequency-state--get "word" row))))
             (when (gethash key seen) (error "Duplicate logical word"))
             (puthash key row seen))
           (wnn-sync-frequency-state--uuid (wnn-sync-frequency-state--get "word_generation" row))
           (dolist (key '("entry_id" "contribution_total"))
             (wnn-sync-frequency-state--integer (wnn-sync-frequency-state--get key row)))
           (dolist (key '("initial_frequency" "reference_frequency"))
             (wnn-sync-frequency-state--frequency (wnn-sync-frequency-state--get key row))))
	 words))
      (when (>= version 2)
	(let ((lock (wnn-sync-frequency-state--get "target_lock" state)))
          (wnn-sync-frequency-state--text lock)
          (unless (and (file-name-absolute-p lock) (not (file-remote-p lock)))
            (error "Invalid bound target lock path")))
	(wnn-sync-frequency-state--pending state))
      (when (= version 4) (wnn-sync-frequency-protocol-validate-exchange state)))
    state))

(defun wnn-sync-frequency-state--path (&optional create)
  (when (file-remote-p wnn-sync-frequency-state-file)
    (error "Frequency state must be local"))
  (let* ((file (expand-file-name wnn-sync-frequency-state-file))
         (directory (directory-file-name (file-name-directory file))))
    (when (or (file-symlink-p file) (file-symlink-p directory))
      (error "Frequency file and dedicated directory must not be symlinks"))
    (when (and create (not (file-exists-p directory)))
      (make-directory directory t)
      (set-file-modes directory #o700))
    (when (file-exists-p directory)
      (let ((attributes (file-attributes directory 'integer)))
        (unless (and (eq t (file-attribute-type attributes))
                     (= (file-attribute-user-id attributes) (user-uid))
                     (= #o700 (logand #o777 (file-modes directory))))
          (error "Frequency directory must be owned by this user and mode 0700"))))
    file))

(defun wnn-sync-frequency-state--read-bytes (file)
  "Read bounded private FILE bytes without interpreting them; nil if absent."
  (when (file-symlink-p file) (error "Frequency file must not be a symlink"))
  (let ((attributes (file-attributes file 'integer)))
    (when attributes
      (unless (and (file-regular-p file) (null (file-attribute-type attributes))
                   (= 1 (file-attribute-link-number attributes))
                   (= (file-attribute-user-id attributes) (user-uid))
                   (= #o600 (logand #o777 (file-modes file)))
                   (<= (file-attribute-size attributes) wnn-sync-frequency-state--max-bytes))
        (error "Invalid frequency file type, owner, permissions or size"))
      (let ((raw (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (buffer-string))))
        (when (> (length raw) wnn-sync-frequency-state--max-bytes)
          (error "Frequency state grew beyond its size limit"))
        raw))))

(defun wnn-sync-frequency-state--parsed-object (value)
  "Convert native JSON alist keys to strings, preserving duplicate keys."
  (cond
   ((consp value)
    ;; This tree was just created by json-parse-buffer and has no callers yet.
    ;; Normalize it in place instead of allocating a second alist for every
    ;; object member.  Keep all pairs, including duplicate keys for rejection.
    (dolist (pair value)
      (setcar pair (symbol-name (car pair)))
      (setcdr pair (wnn-sync-frequency-state--parsed-object (cdr pair))))
    value)
   ((vectorp value)
    (dotimes (index (length value))
      (aset value index (wnn-sync-frequency-state--parsed-object (aref value index))))
    value)
   (t value)))

(defun wnn-sync-frequency-state--parse ()
  "Parse one JSON value without dropping duplicate object members.
Native alists preserve duplicates, unlike hash tables.  Normalize their
symbol keys for the existing strict validator.  Keep the Lisp parser as a
fallback on Emacs builds without native JSON support."
  (if (and (fboundp 'json-parse-buffer) (json-available-p))
      (wnn-sync-frequency-state--parsed-object
       (json-parse-buffer :object-type 'alist :array-type 'array
                          :null-object :null :false-object :false))
    (json-read)))

(defun wnn-sync-frequency-state--read (file identity epoch)
  "Read STATE and exact BYTES from FILE as a cons; return nil if absent."
  (let ((raw (wnn-sync-frequency-state--read-bytes file)))
    (when raw
      (let* ((decoded (decode-coding-string raw 'utf-8-unix))
             (json-object-type 'alist) (json-key-type 'string)
             (json-array-type 'vector) (json-false :false) (json-null :null))
        (unless (and (<= (length raw) wnn-sync-frequency-state--max-bytes)
                     (equal raw (encode-coding-string decoded 'utf-8-unix))
                     ;; cl-every on a string uses a variadic callback for
                     ;; every character.  Avoid allocating argument lists for
                     ;; the entire journal; preserve the exact scalar check.
                     (cl-loop for char across decoded
                              always (and (<= char #x10ffff)
                                          (not (<= #xd800 char #xdfff)))))
          (error "Frequency state is not bounded valid UTF-8"))
        (with-temp-buffer
          (insert decoded)
          (goto-char (point-min))
          (let ((state (wnn-sync-frequency-state--parse)))
            (skip-chars-forward " \t\r\n")
            (unless (eobp) (error "Trailing frequency state data"))
            (cons (wnn-sync-frequency-state--validate state identity epoch) raw)))))))

(defun wnn-sync-frequency-state-read (identity epoch)
  "Read IDENTITY/EPOCH state without creating it.  Reject corrupt state."
  (wnn-sync-frequency-state--identity identity)
  (wnn-sync-frequency-state--uuid epoch)
  (car (wnn-sync-frequency-state--read (wnn-sync-frequency-state--path) identity epoch)))

(defun wnn-sync-frequency-state--locked (create function)
  "Run FUNCTION under this data file's Emacs lock; never steal a lock."
  (let ((file (wnn-sync-frequency-state--path create))
        (create-lockfiles t) acquired)
    (unless (file-directory-p (file-name-directory file))
      (error "Frequency state has not been initialized"))
    (when (file-locked-p file) (error "Frequency state is in use"))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'ask-user-about-lock)
                     (lambda (&rest _) (error "Frequency state is in use"))))
            (lock-file file))
          (setq acquired (eq t (file-locked-p file)))
          (unless acquired (error "Could not acquire frequency state lock"))
          (funcall function file))
      (when acquired (unlock-file file)))))

(defun wnn-sync-frequency-state--native-object (value)
  "Make a native-serializer tree from already schema-validated VALUE.
Only validated schema keys are interned.  Do not mutate the caller's tree."
  (cond
   ((consp value)
    (mapcar (lambda (pair)
              (cons (intern (car pair))
                    (wnn-sync-frequency-state--native-object (cdr pair)))) value))
   ((vectorp value)
    (vconcat (mapcar #'wnn-sync-frequency-state--native-object value)))
   (t value)))

(defun wnn-sync-frequency-state--encode (state)
  "Encode validated STATE without Lisp per-character formatting allocations."
  (if (and (fboundp 'json-serialize) (json-available-p))
      ;; json-serialize returns raw UTF-8 bytes.  Convert to text before the
      ;; existing utf-8-unix writer; never encode those bytes a second time.
      (decode-coding-string
       (json-serialize (wnn-sync-frequency-state--native-object state)
                       :null-object :null :false-object :false) 'utf-8-unix)
    (json-encode state)))

(defun wnn-sync-frequency-state--write (file state previous-bytes identity epoch)
  "Replace FILE only if PREVIOUS-BYTES still match, under its Emacs lock.
Flush the temporary file before rename.  No jserver transaction or universal
power-loss durability is implied by a successful rename."
  (unless (eq t (file-locked-p file)) (error "Frequency state lock is required"))
  (wnn-sync-frequency-state--validate state identity epoch)
  (let* ((json-encoding-pretty-print t) (json-null :null) (json-false :false)
         (content (concat (wnn-sync-frequency-state--encode state) "\n")) temporary)
    (when (> (string-bytes content)
             wnn-sync-frequency-state--max-bytes)
      (error "Frequency state too large"))
    (unwind-protect
        (progn
          (setq temporary (make-temp-file
                           (expand-file-name ".frequency-" (file-name-directory file))
                           nil ".tmp"))
          (set-file-modes temporary #o600)
          (let ((coding-system-for-write 'utf-8-unix) (write-region-inhibit-fsync nil))
            (write-region content nil temporary nil 'silent))
          ;; Check again after writing the temporary file, before committing.
          (wnn-sync-frequency-state--path)
          (unless (equal previous-bytes
                         (wnn-sync-frequency-state--read-bytes file))
            (error "Frequency state changed unexpectedly"))
          (rename-file temporary file (not (null previous-bytes)))
          (setq temporary nil)
          state)
      (when (and temporary (file-exists-p temporary))
        (ignore-errors (delete-file temporary))))))

(defun wnn-sync-frequency-state-initialize (identity epoch rows)
  "Explicitly create observation state for IDENTITY/EPOCH and seed ROWS.
ROWS is a vector of enrolled words with reference=initial and total=0.
Never reset an existing file, create UUIDs, connect or inspect a dictionary."
  (let ((state `(("frequency_state_version" . 1) ("identity" . ,identity)
                 ("epoch_id" . ,epoch) ("revision" . 0) ("words" . ,rows))))
    (wnn-sync-frequency-state--validate state identity epoch)
    (mapc (lambda (row)
            (unless (and (= 0 (wnn-sync-frequency-state--get "contribution_total" row))
                         (= (wnn-sync-frequency-state--get "initial_frequency" row)
                            (wnn-sync-frequency-state--get "reference_frequency" row)))
              (error "Initialization requires zero contribution and initial reference"))) rows)
    (wnn-sync-frequency-state--locked
     t (lambda (file)
         (when (file-exists-p file) (error "Frequency state already exists; do not reset"))
         (wnn-sync-frequency-state--write file state nil identity epoch)))))

(defun wnn-sync-frequency-state-record-observation
    (identity epoch word generation entry-id frequency)
  "Persist an observation of an already enrolled WORD atomically.
Only advance its reference and cumulative observed growth.  No dictionary
changes, networking or receipts are performed.  Unknown words, generations,
entry IDs, disabled/noncanonical values and decreases require inspection."
  (let ((key (wnn-sync-frequency-state--word word)))
    (wnn-sync-frequency-state--identity identity)
    (wnn-sync-frequency-state--uuid epoch)
    (wnn-sync-frequency-state--uuid generation)
    (wnn-sync-frequency-state--integer entry-id)
    (wnn-sync-frequency-state--frequency frequency)
    (wnn-sync-frequency-state--locked
     nil
     (lambda (file)
       (let* ((loaded (wnn-sync-frequency-state--read file identity epoch))
              (state (car loaded))
              (row (and state
                        (cl-find key (wnn-sync-frequency-state--get "words" state)
                                 :test #'equal
                                 :key (lambda (item)
                                        (wnn-sync-frequency-state--word
                                         (wnn-sync-frequency-state--get "word" item)))))))
         (when (and state (>= (wnn-sync-frequency-state--get "frequency_state_version" state) 2))
           (error "Journal observations require the target-locked application component"))
         (unless row (error "Word has not been enrolled; do not initialize implicitly"))
         (unless (and (equal generation (wnn-sync-frequency-state--get "word_generation" row))
                      (= entry-id (wnn-sync-frequency-state--get "entry_id" row)))
           (error "Word generation or local entry changed"))
         (let ((difference (- frequency (wnn-sync-frequency-state--get "reference_frequency" row))))
           (when (< difference 0) (error "Frequency decreased; inspect without resetting"))
           (unless (= difference 0)
             (setf (alist-get "reference_frequency" row nil nil #'equal) frequency
                   (alist-get "contribution_total" row nil nil #'equal)
                   (+ difference (wnn-sync-frequency-state--get "contribution_total" row))
                   (alist-get "revision" state nil nil #'equal)
                   (1+ (wnn-sync-frequency-state--get "revision" state)))
             (wnn-sync-frequency-state--write file state (cdr loaded) identity epoch))
           state))))))

(provide 'wnn-sync-frequency-state)
;;; wnn-sync-frequency-state.el ends here
