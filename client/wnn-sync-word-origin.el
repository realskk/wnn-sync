;;; wnn-sync-word-origin.el --- Opt-in local word creation evidence -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;; Loading this library does not enable callbacks or change any files.
;;; Code:
(require 'wnn-sync-frequency-state)
(require 'wnn-sync-vocabulary-lock)

(defgroup wnn-sync-word-origin nil "Local ud creation records." :group 'wnn-sync)
(defcustom wnn-sync-word-origin-recording t
  "Enable creation records with the configured daily frequency client.
When non-nil, daily activation enables recording.
Loading the module alone does not enable recording or create any files.
After changing this option, re-enable the daily client or explicitly disable
recording with `wnn-sync-word-origin-disable'."
  :type 'boolean :group 'wnn-sync-word-origin)
(defcustom wnn-sync-word-origin-directory
  (locate-user-emacs-file "wnn-sync/word-origin/")
  "Private local creation records.  Do not share through SVN."
  :type 'directory :group 'wnn-sync-word-origin)
(cl-defstruct (wnn-origin--attempt (:constructor wnn-origin--attempt-create))
  file raw fresh identity)

(defun wnn-origin--guard ()
  "Require the caller's shared target lock, including its unresolved gate."
  (unless (and (functionp wnn-sync-vocabulary-lock--guard)
               (equal wnn-sync-vocabulary-lock--held-file wnn-sync-vocabulary-lock-file))
    (error "Origin records require the shared vocabulary target lock"))
  (wnn-sync-vocabulary-lock--check)
  t)

(defun wnn-origin--identity (env)
  (let ((source (or wnn-sync-source (system-name))))
    (unless (equal source (system-name)) (error "Origin source differs from this host"))
    (dolist (value (list source wnn-sync-server-url wnn-sync-auth-user))
      (wnn-sync--text value "origin identity" 1024))
    (unless (string-prefix-p "https://" wnn-sync-server-url) (error "HTTPS required"))
    `(("source" . ,source) ("server_url" . ,wnn-sync-server-url)
      ("auth_user" . ,wnn-sync-auth-user) ("target" . ,(wnn-sync--tamago-target env)))))

(defun wnn-origin--same-identity (a b)
  (dolist (object (list a b))
    (wnn-sync-frequency-state--object object '("source" "server_url" "auth_user" "target"))
    (wnn-sync-frequency-state--object (alist-get "target" object nil nil #'equal)
     '("server_host" "server_service" "environment" "dictionary_path")))
  (and (cl-every (lambda (key) (equal (alist-get key a nil nil #'equal)
                                     (alist-get key b nil nil #'equal)))
                 '("source" "server_url" "auth_user"))
       (let ((ta (alist-get "target" a nil nil #'equal)) (tb (alist-get "target" b nil nil #'equal)))
         (cl-every (lambda (key) (equal (alist-get key ta nil nil #'equal)
                                       (alist-get key tb nil nil #'equal)))
                   '("server_host" "server_service" "environment" "dictionary_path")))))

(defun wnn-origin--timestamp-p (value)
  "Accept the UTC forms written by the Lisp and Python journal writers."
  (and (stringp value)
       (wnn-sync--timestamp-p
        (if (string-suffix-p "+00:00" value)
            (concat (substring value 0 -6) "Z") value))))

(defun wnn-origin--private (file directory)
  (let ((a (file-attributes file 'integer)))
    (unless (and a (not (file-symlink-p file))
                 (if directory (eq t (car a)) (null (car a)))
                 (= (file-attribute-user-id a) (user-uid))
                 (= (logand #o777 (file-modes file)) (if directory #o700 #o600))
                 (or directory (= 1 (file-attribute-link-number a))))
      (error "Private origin storage required"))))

(defun wnn-origin--file (operation-id create)
  (wnn-sync-frequency-state--uuid operation-id)
  (unless (and (file-name-absolute-p wnn-sync-word-origin-directory)
               (not (file-remote-p wnn-sync-word-origin-directory)))
    (error "Absolute local origin directory required"))
  ;; Resolve intended local SVN/home symlinks; do not constrain to HOME.
  (let ((directory (file-name-as-directory (file-truename wnn-sync-word-origin-directory))))
    (when (and create (not (file-exists-p directory)))
      (make-directory directory t) (set-file-modes directory #o700))
    (when (file-exists-p directory) (wnn-origin--private (directory-file-name directory) t))
    (expand-file-name (concat operation-id ".json") directory)))

(defun wnn-origin--validate (record identity file)
  (wnn-sync-frequency-state--object record
   '("origin_version" "identity" "change" "before_match_count" "state"
     "entry_id" "initial_frequency" "prepared_at" "confirmed_at"))
  (let* ((change (alist-get "change" record nil nil #'equal))
         (count (alist-get "before_match_count" record nil nil #'equal))
         (status (alist-get "state" record nil nil #'equal)))
    (wnn-sync--check-change change)
    (unless (and (eql 1 (alist-get "origin_version" record nil nil #'equal))
                 ;; Python and Lisp need not use the same JSON member order.
                 (wnn-origin--same-identity identity (alist-get "identity" record nil nil #'equal))
                 (equal "add" (alist-get "operation" change nil nil #'equal))
                 (equal (file-name-base file) (alist-get "operation_id" change nil nil #'equal))
                 (integerp count) (<= 0 count 10000)
                 (wnn-origin--timestamp-p (alist-get "prepared_at" record nil nil #'equal)))
      (error "Origin record target or operation differs"))
    (let ((entry (alist-get "entry_id" record nil nil #'equal))
          (frequency (alist-get "initial_frequency" record nil nil #'equal))
          (confirmed (alist-get "confirmed_at" record nil nil #'equal)))
      (cond
       ((equal status "prepared")
        (unless (and (eq :null entry) (eq :null frequency) (eq :null confirmed))
          (error "Prepared origin contains confirmation")))
       ((equal status "created_zero")
        (unless (and (= count 0) (integerp entry) (>= entry 0) (eql 0 frequency)
                     (wnn-origin--timestamp-p confirmed))
          (error "Invalid zero creation confirmation")))
       ((equal status "existing")
        (unless (and (> count 0) (eq :null entry) (eq :null frequency)
                     (wnn-origin--timestamp-p confirmed))
          (error "Existing word cannot claim new creation")))
       (t (error "Unknown origin state")))))
  record)

(defun wnn-origin--read (file identity)
  (when (or (file-exists-p file) (file-symlink-p file))
    (wnn-origin--private file nil)
    (when (> (file-attribute-size (file-attributes file)) 65536) (error "Origin record too large"))
    (let ((raw (with-temp-buffer
                 (set-buffer-multibyte nil) (insert-file-contents-literally file) (buffer-string))))
      (with-temp-buffer
        (insert (decode-coding-string raw 'utf-8-unix)) (goto-char (point-min))
        (let* ((json-object-type 'alist) (json-key-type 'string) (json-array-type 'vector)
               (json-null :null) (json-false :false)
               (record (wnn-sync-frequency-state--parse)))
          (skip-chars-forward " \t\r\n") (unless (eobp) (error "Trailing origin JSON"))
          (wnn-origin--validate record identity file)
          (cons record raw))))))

(defun wnn-origin--locked (file function)
  "Local Emacs lock is additional to the mandatory cross-language target lock."
  (wnn-origin--guard)
  (when (file-locked-p file) (error "Origin record is busy"))
  (let (acquired)
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'ask-user-about-lock) (lambda (&rest _) (error "Origin record is busy"))))
            (lock-file file))
          (setq acquired (eq t (file-locked-p file)))
          (unless acquired (error "Origin record lock was not acquired"))
          (wnn-origin--guard) (funcall function))
      (when acquired (unlock-file file)))))

(defun wnn-origin--write (file record identity previous)
  (unless (eq t (file-locked-p file)) (error "Origin lock required"))
  (wnn-origin--validate record identity file)
  (unless (equal previous (cdr (wnn-origin--read file identity))) (error "Origin record changed"))
  (let* ((json-null :null) (json-false :false)
         (content (concat (json-encode record) "\n")) temporary)
    (when (> (string-bytes content) 65536) (error "Origin record too large"))
    (unwind-protect
        (progn
          (setq temporary (make-temp-file (expand-file-name ".origin-" (file-name-directory file))))
          (set-file-modes temporary #o600)
          (let ((coding-system-for-write 'utf-8-unix) (write-region-inhibit-fsync nil))
            (write-region content nil temporary nil 'silent))
          (wnn-origin--guard)
          (rename-file temporary file (not (null previous)))
          (setq temporary nil)
          (encode-coding-string content 'utf-8-unix))
      (when (and temporary (file-exists-p temporary)) (delete-file temporary)))))

(defun wnn-origin--begin (change env entries)
  "Capture pre-operation matches, before any add RPC.  No RPC here."
  (wnn-origin--guard)
  (wnn-sync--check-change change)
  (let* ((identity (wnn-origin--identity env))
         (file (wnn-origin--file (alist-get "operation_id" change nil nil #'equal) t)))
    (wnn-origin--locked
     file
     (lambda ()
       (let ((old (wnn-origin--read file identity)))
         (if old
             (progn
               (unless (wnn-sync--same-change-p change (alist-get "change" (car old) nil nil #'equal))
                 (error "Origin operation ID reused"))
               (wnn-origin--attempt-create :file file :raw (cdr old) :fresh nil :identity identity))
           (let* ((record `(("origin_version" . 1) ("identity" . ,identity) ("change" . ,change)
                            ("before_match_count" . ,(length entries)) ("state" . "prepared")
                            ("entry_id" . :null) ("initial_frequency" . :null)
                            ("prepared_at" . ,(wnn-sync--timestamp)) ("confirmed_at" . :null)))
                  (raw (wnn-origin--write file record identity nil)))
             (wnn-origin--attempt-create :file file :raw raw :fresh t :identity identity))))))))

(defun wnn-origin--confirm (attempt env entries added saved)
  "Record proven outcomes.  Unknown/replayed attempts remain unconfirmed."
  (wnn-origin--guard)
  (when (wnn-origin--attempt-fresh attempt)
    (let ((file (wnn-origin--attempt-file attempt)) (identity (wnn-origin--identity env)))
      (unless (wnn-origin--same-identity identity (wnn-origin--attempt-identity attempt))
        (error "Origin target changed"))
      (wnn-origin--locked
       file
       (lambda ()
         (let* ((old (wnn-origin--read file identity)) (record (car old))
                (count (alist-get "before_match_count" record nil nil #'equal)))
           (unless (and (equal (cdr old) (wnn-origin--attempt-raw attempt))
                        (equal "prepared" (alist-get "state" record nil nil #'equal)))
             (error "Origin attempt became stale"))
           ;; A word may already have learned while a reply was delivered.
           ;; Preserve its value and leave the evidence incomplete in that case.
           (when (and (eq t saved)
                      (if (= count 0)
                          (and (eq t added) (= 1 (length entries))
                               (integerp (aref (car entries) 1)) (>= (aref (car entries) 1) 0)
                               (eql 0 (aref (car entries) 3)))
                        (and (not added) (= count (length entries)))))
             (setf (alist-get "state" record nil nil #'equal) (if (= count 0) "created_zero" "existing")
                   (alist-get "confirmed_at" record nil nil #'equal) (wnn-sync--timestamp))
             (when (= count 0)
               (setf (alist-get "entry_id" record nil nil #'equal) (aref (car entries) 1)
                     (alist-get "initial_frequency" record nil nil #'equal) 0))
             (wnn-origin--write file record identity (cdr old))
             record)))))))

(defun wnn-sync-word-origin-enable ()
  "Explicitly enable creation evidence for guarded registration and receive.
No file creation, network, frequency enrollment or settings edits here."
  (interactive)
  (when (or wnn-sync--local-operation wnn-sync--rpc-busy wnn-sync--running wnn-sync--async-run)
    (user-error "登録・同期処理が終わってから有効にしてください"))
  (when (or (and wnn-sync--origin-begin-function
                 (not (eq wnn-sync--origin-begin-function #'wnn-origin--begin)))
            (and wnn-sync--origin-confirm-function
                 (not (eq wnn-sync--origin-confirm-function #'wnn-origin--confirm))))
    (error "Different origin callbacks are already installed"))
  (unless (and (advice-member-p #'wnn-sync-vocabulary-lock--unit 'wnn-sync--tamago-register)
               (advice-member-p #'wnn-sync-vocabulary-lock--unit 'wnn-sync--progress-run-one))
    (user-error "先に共有ターゲットロックを有効にしてください"))
  (setq wnn-sync--origin-begin-function #'wnn-origin--begin
        wnn-sync--origin-confirm-function #'wnn-origin--confirm))
(defun wnn-sync-word-origin-disable ()
  "Disable only our callbacks after any current registration has finished."
  (interactive)
  (when (or wnn-sync--local-operation wnn-sync--rpc-busy wnn-sync--running wnn-sync--async-run)
    (user-error "登録・同期処理が終わってから停止してください"))
  (when (eq wnn-sync--origin-begin-function #'wnn-origin--begin)
    (setq wnn-sync--origin-begin-function nil))
  (when (eq wnn-sync--origin-confirm-function #'wnn-origin--confirm)
    (setq wnn-sync--origin-confirm-function nil)))

(provide 'wnn-sync-word-origin)
;;; wnn-sync-word-origin.el ends here
