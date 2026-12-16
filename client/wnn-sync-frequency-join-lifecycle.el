;;; wnn-sync-frequency-join-lifecycle.el --- Durable mode restoration intent -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit one-cycle wrapper.  Persist non-secret mode intent before pausing;
;; reconstruct from that record after restart, then use existing join discovery.
;; No daily scheduler/startup integration or new participant is installed here.
;;; Code:
(require 'wnn-sync-frequency-join-manage)
(require 'wnn-sync-frequency-join-tamago)
(defcustom wnn-sync-frequency-join-lifecycle-file
  (locate-user-emacs-file "wnn-sync/frequency/lifecycle/active.json")
  "Private local work journal, separate from settings and join discovery."
  :type 'file :group 'wnn-sync-frequency-state)
(defvar wnn-fjlife--active nil)

(defun wnn-fjlife--path (&optional create)
  (let* ((file wnn-sync-frequency-join-lifecycle-file)
         (parent (and (stringp file) (file-name-directory file))))
    (unless (and parent (file-name-absolute-p file) (not (file-remote-p file))
                 (not (file-symlink-p file)))
      (error "Absolute local lifecycle journal required"))
    (when (and create (not (file-exists-p parent)))
      (make-directory parent t) (set-file-modes parent #o700))
    (when (file-exists-p parent) (wnn-origin--private (directory-file-name parent) t))
    (when (file-exists-p file) (wnn-origin--private file nil))
    (expand-file-name file)))

(defun wnn-fjlife--args (identity epoch lock plan-file)
  (wnn-fclient--config identity)
  (wnn-sync-frequency-state--uuid epoch)
  (unless (and (stringp plan-file) (file-name-absolute-p plan-file)
               (not (file-remote-p plan-file)))
    (error "Absolute local enrollment plan required"))
  (list (wnn-sync-frequency-state--copy identity) (copy-sequence epoch)
        (wnn-sync-frequency-apply--lock-path lock) nil nil (expand-file-name plan-file)))

(defun wnn-fjlife--key (args)
  "Pin configuration, treating nil and this explicit target lock as equivalent."
  (let* ((lock (nth 2 args))
         (context (wnn-sync-frequency-state--copy (wnn-fjoin-client--context-key))))
    (when (and wnn-sync-vocabulary-lock-file
               (not (equal lock wnn-sync-vocabulary-lock-file)))
      (error "Lifecycle target lock changed"))
    ;; The shared lock wrapper temporarily binds this one option to LOCK.
    ;; All other options remain pinned, and a different explicit lock is refused.
    (setf (nth 7 context) lock)
    (list (wnn-fjlife--path) args context)))

(defun wnn-fjlife--digest (key)
  (let ((print-length nil) (print-level nil))
    (secure-hash 'sha256 (prin1-to-string key))))

(defun wnn-fjlife--read (file args key)
  (when (file-exists-p file)
    (wnn-origin--private file nil)
    (unless (<= (file-attribute-size (file-attributes file)) 65536)
      (error "Lifecycle journal is too large")))
  (when-let* ((loaded (wnn-fjinstall--read file)))
    (let ((record (car loaded)))
      (wnn-sync-frequency-state--object
       record '("lifecycle_version" "control_id" "identity" "epoch_id" "target_lock"
                "plan_file" "context_sha256" "vocabulary_wanted" "frequency_wanted"))
      (wnn-sync-frequency-state--uuid (wnn-fjoin--get "control_id" record))
      (unless (and (eql 1 (wnn-fjoin--get "lifecycle_version" record))
                   (equal (nth 0 args) (wnn-fjoin--get "identity" record))
                   (equal (nth 1 args) (wnn-fjoin--get "epoch_id" record))
                   (equal (nth 2 args) (wnn-fjoin--get "target_lock" record))
                   (equal (nth 5 args) (wnn-fjoin--get "plan_file" record))
                   (equal (wnn-fjlife--digest key) (wnn-fjoin--get "context_sha256" record))
                   (memq (wnn-fjoin--get "vocabulary_wanted" record) '(t :false))
                   (memq (wnn-fjoin--get "frequency_wanted" record) '(t :false)))
        (error "Lifecycle journal identity or configuration changed")))
    loaded))

(defun wnn-fjlife--busy ()
  (or (and wnn-fjlife--active
           (plist-get (plist-get wnn-fjlife--active :manager) :active))
      wnn-fjmanage--active wnn-fjrunner--active wnn-fjoin-client--active
      wnn-fjoin-session--active wnn-sync--running wnn-sync--async-run
      wnn-sync--local-operation wnn-sync--rpc-busy wnn-fexchange--active))

(defun wnn-fjlife--launch (file args key loaded factory ready)
  (unless (equal key (wnn-fjlife--key args)) (error "Lifecycle context changed before start"))
  (unless (equal loaded (wnn-fjlife--read file args key))
    (error "Lifecycle journal changed before start"))
  (let* ((record (car loaded))
         (reader (or factory (wnn-sync-frequency-join-tamago-reader-factory
                              (nth 0 args) (nth 1 args) (nth 2 args))))
         (manager (wnn-fjmanage--start
                   args reader (eq t (wnn-fjoin--get "vocabulary_wanted" record))
                   (eq t (wnn-fjoin--get "frequency_wanted" record)) ready))
         (handle (list :file file :args args :key key :loaded loaded
                       :manager manager :retired nil)))
    (setq wnn-fjlife--active handle)
    handle))

(defun wnn-sync-frequency-join-lifecycle-start
    (identity epoch lock plan-file &optional reader-factory checkpoint ready)
  "Persist mode intent, then start one explicit managed join cycle.
Return an opaque handle; print only lifecycle-status.  READER-FACTORY defaults
to the checked Tamago reader.  CHECKPOINT is for failure injection after intent.
No automatic scheduling or startup hooks are installed."
  (when (wnn-fjlife--busy) (error "Another enrollment or synchronization is active"))
  (let* ((args (wnn-fjlife--args identity epoch lock plan-file))
         (file (wnn-fjlife--path t)) (key (wnn-fjlife--key args))
         (record `(("lifecycle_version" . 1) ("control_id" . ,(wnn-sync--uuid))
                   ("identity" . ,(nth 0 args)) ("epoch_id" . ,(nth 1 args))
                   ("target_lock" . ,(nth 2 args)) ("plan_file" . ,(nth 5 args))
                   ("context_sha256" . ,(wnn-fjlife--digest key))
                   ("vocabulary_wanted" . ,(if wnn-sync-auto-mode t :false))
                   ("frequency_wanted" . ,(if wnn-sync-frequency-auto-mode t :false)))))
    (wnn-fjinstall--target
     lock (lambda (guard)
            (funcall guard)
            (unless (equal key (wnn-fjlife--key args)) (error "Lifecycle context changed"))
            (when (file-exists-p file) (error "Resume the existing lifecycle journal first"))
            (wnn-froll--new file record)))
    (when checkpoint (funcall checkpoint 'after-intent))
    (wnn-fjlife--launch file args key (wnn-fjlife--read file args key) reader-factory ready)))

(defun wnn-sync-frequency-join-lifecycle-resume
    (identity epoch lock plan-file &optional reader-factory ready)
  "Reconstruct a managed cycle from private intent, without an old handle.
Retain saved mode intentions and discover durable join/install requests first.
Never replace request IDs, initialize frequency state, or create a participant."
  (when (wnn-fjlife--busy) (error "Another enrollment or synchronization is active"))
  (let* ((args (wnn-fjlife--args identity epoch lock plan-file))
         (file (wnn-fjlife--path)) (key (wnn-fjlife--key args))
         (loaded (or (wnn-fjlife--read file args key) (error "Lifecycle journal is missing"))))
    (wnn-fjlife--launch file args key loaded reader-factory ready)))

(defun wnn-sync-frequency-join-lifecycle-settle (handle)
  "Archive intent after the cycle stops and safe mode restoration finishes.
During idle/HTTP waiting return bounded status with no file IO.  Held
restoration keeps intent for explicit restart recovery.  Archives never
alter join receipts."
  (unless (plist-get handle :retired)
    (let ((manager (plist-get handle :manager)) (args (plist-get handle :args)))
      (unless (or (plist-get manager :active)
                  (not (plist-get manager :restored))
                  (memq 'held (list (plist-get manager :vocabulary) (plist-get manager :frequency))))
        (unless (and (eq handle wnn-fjlife--active)
                     (equal (plist-get handle :key) (wnn-fjlife--key args)))
          (error "Lifecycle owner or configuration changed"))
        (wnn-fjinstall--target
         (nth 2 args)
         (lambda (guard)
           (let* ((file (plist-get handle :file))
                  (loaded (plist-get handle :loaded))
                  (current (wnn-fjlife--read file args (plist-get handle :key)))
                  (directory (expand-file-name "completed/" (file-name-directory file)))
                  (archive (expand-file-name
                            (concat (wnn-fjoin--get "control_id" (car loaded)) ".json") directory)))
             (unless (equal (plist-get handle :key) (wnn-fjlife--key args))
               (error "Lifecycle context changed before archive"))
             (when (file-exists-p directory) (wnn-origin--private (directory-file-name directory) t))
             (cond
              ((equal current loaded)
               (unless (file-exists-p directory)
                 (make-directory directory) (set-file-modes directory #o700))
               (funcall guard)
               (rename-file file archive nil))
              ((and (not current) (equal loaded (wnn-fjlife--read archive args (plist-get handle :key)))) nil)
              (t (error "Lifecycle journal changed; retain it for review"))))))
        (setf (plist-get handle :retired) t)
        (setq wnn-fjlife--active nil))))
  (wnn-sync-frequency-join-lifecycle-status handle))

(defun wnn-sync-frequency-join-lifecycle-stop (handle)
  "Stop owned work; keep durable intent until safe restoration can be confirmed."
  (unless (or (plist-get handle :retired) (eq handle wnn-fjlife--active))
    (error "Another lifecycle owns active work"))
  (wnn-sync-frequency-join-manage-stop (plist-get handle :manager))
  (wnn-sync-frequency-join-lifecycle-settle handle))

(defun wnn-sync-frequency-join-lifecycle-status (handle)
  "Return bounded status without handles, credentials, file IO or RPC."
  (append (wnn-sync-frequency-join-manage-status (plist-get handle :manager))
          (list :intent-retained (not (plist-get handle :retired)))))

(provide 'wnn-sync-frequency-join-lifecycle)
;;; wnn-sync-frequency-join-lifecycle.el ends here
