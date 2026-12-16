;;; wnn-sync-frequency-join-pending.el --- Discover one durable join to resume -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
;; Package-Requires: ((emacs "30.1"))
;;; Commentary:
;; Explicit bounded read-only discovery.  Pending local installation has
;; priority; otherwise select the first unfinished request in name order.
;; No timer, implicit auth or automatic runner start.  Historic completed
;; entries are validated incrementally, not rechecked on every poll tick.
;;; Code:
(require 'wnn-sync-frequency-join-reader)
(require 'wnn-sync-frequency-join-runner)

(cl-defstruct (wnn-fjp--scan (:constructor wnn-fjp--create))
  identity epoch lock plan key locations pins names archive-index queue (cursor 0)
  (phase 'reading) selected held)

(defun wnn-fjp--pin (directory)
  (if (or (file-exists-p directory) (file-symlink-p directory))
      (wnn-fjr--signature (directory-file-name directory) t)
    'absent))

(defun wnn-fjp--names (directory archive)
  (if (eq 'absent (wnn-fjp--pin directory)) (list nil nil)
    (let ((names (delete "." (delete ".." (directory-files directory nil nil t 1028)))) joins installs)
      (when (and (not archive) (member "completed" names))
        (setq names (delete "completed" names)))
      (when (> (length names) 1024) (error "Join directory exceeds pending scan limit"))
      (dolist (name names)
        (let* ((install (string-suffix-p ".install.json" name))
               (suffix (if install ".install.json" ".json")))
          (unless (and (string-suffix-p suffix name) (or (not archive) install))
            (error "Unexpected or busy join metadata"))
          (let ((id (substring name 0 (- (length suffix)))))
            (wnn-sync-frequency-state--uuid id)
            (if install (push id installs) (push id joins)))))
      (list (sort joins #'string-lessp) (sort installs #'string-lessp)))))

(defun wnn-fjp--check (scan)
  ;; The shared-target wrapper temporarily binds this one option to its
  ;; actual held lock.  Validate the real guard before normalizing that slot;
  ;; outside the wrapper, ordinary configuration changes remain failures.
  (let ((key (wnn-fjoin-client--context-key)))
    (when (and (functionp wnn-sync-vocabulary-lock--guard)
               (equal wnn-sync-vocabulary-lock--held-file (wnn-fjp--scan-lock scan))
               (equal wnn-sync-vocabulary-lock-file (wnn-fjp--scan-lock scan)))
      (wnn-origin--guard)
      (setf (nth 7 key) (nth 7 (wnn-fjp--scan-key scan))))
  (unless (and (equal (wnn-fjp--scan-key scan) key)
               (cl-every
                (lambda (item)
                  (equal (cdr item) (file-name-as-directory (file-truename (car item)))))
                (wnn-fjp--scan-locations scan))
               (cl-every (lambda (item) (equal (cdr item) (wnn-fjp--pin (car item))))
                         (wnn-fjp--scan-pins scan)))
    (error "Pending join configuration or record set changed"))))

(defun wnn-fjp--read (file function)
  (let ((before (wnn-fjr--signature file nil)) (value (funcall function)))
    (unless (equal before (wnn-fjr--signature file nil)) (error "Join record changed during read"))
    value))

(defun wnn-sync-frequency-join-pending-begin (identity epoch lock plan-file)
  "Prepare bounded discovery without creating storage or modifying metadata.
Call step to read one operation at a time.  Automatic modes must already be
paused.  This discovery does not validate live state; the runner does that
again before execution.  At most 1024 entries per join directory are allowed."
  (wnn-fjoin-client--idle)
  (wnn-fclient--config identity)
  (wnn-sync-frequency-state--uuid epoch)
  (let* ((directory (file-name-directory (wnn-fjoin--file "00000000-0000-4000-8000-000000000000" nil)))
         (archive (expand-file-name "completed/" directory))
         (origin (file-name-as-directory (file-truename wnn-sync-word-origin-directory)))
         (pins (mapcar (lambda (dir) (cons dir (wnn-fjp--pin dir))) (list directory archive origin)))
         (names (wnn-fjp--names directory nil))
         (completed (wnn-fjp--names archive t))
         (joins (car names)) (installs (cadr names)) (archived (cadr completed))
         (index (make-hash-table :test #'equal))
         (archive-index (make-hash-table :test #'equal)) scan)
    (when (> (length installs) 1) (error "Multiple local installations require review"))
    (dolist (id joins) (puthash id t index))
    (dolist (id (append installs archived))
      (unless (gethash id index) (error "Installation has no matching join request")))
    (dolist (id archived) (puthash id t archive-index))
    (when (and installs (gethash (car installs) archive-index))
      (error "Both pending and archived installation records exist"))
    (setq scan (wnn-fjp--create
                :identity (wnn-sync-frequency-state--copy identity) :epoch (copy-sequence epoch)
                :lock (wnn-sync-frequency-apply--lock-path lock) :plan (expand-file-name plan-file)
                :key (wnn-sync-frequency-state--copy (wnn-fjoin-client--context-key))
                :locations (list (cons wnn-sync-frequency-join-directory directory)
                                 (cons wnn-sync-word-origin-directory origin))
                :pins pins :names (list directory archive joins installs archived)
                :archive-index archive-index
                :queue (vconcat (or installs joins))))
    (wnn-fjp--check scan)
    scan))

(defun wnn-sync-frequency-join-pending-step (scan)
  "Inspect at most one operation in SCAN and return bounded progress.
An operation may read its origin, join and installation metadata.  A pending
install wins over other joins.  Without one, skip verified completed entries
and retain held entries until the first resumable request or end of set.
Errors or C-g invalidate the scan.  No partial selection is usable."
  (unless (and (wnn-fjp--scan-p scan) (eq 'reading (wnn-fjp--scan-phase scan)))
    (error "Pending join scan is not active"))
  (setf (wnn-fjp--scan-phase scan) 'failed)
  (wnn-fjoin-client--idle)
  (wnn-fjp--check scan)
  (let ((queue (wnn-fjp--scan-queue scan)))
    (when (< (wnn-fjp--scan-cursor scan) (length queue))
      (let* ((id (aref queue (wnn-fjp--scan-cursor scan)))
             (identity (wnn-fjp--scan-identity scan)) (epoch (wnn-fjp--scan-epoch scan))
             (names (wnn-fjp--scan-names scan))
             (origin-file (wnn-origin--file id nil))
             (origin (wnn-fjp--read origin-file (lambda () (wnn-fjoin--origin identity id))))
             (file (expand-file-name (concat id ".json") (car names)))
             (loaded (wnn-fjp--read file (lambda () (wnn-fjoin--read file identity epoch id origin))))
             (join (car loaded)) (phase (wnn-fjoin--get "phase" join))
             (active (equal id (car (nth 3 names))))
             (archived (gethash id (wnn-fjp--scan-archive-index scan)))
             (job-file (when (or active archived)
                         (expand-file-name (concat id ".install.json")
                                           (if active (car names) (cadr names))))))
        (when job-file
          (unless (equal "accepted" phase) (error "Installation lacks accepted join receipt"))
          (let* ((job (car (wnn-fjp--read job-file (lambda () (wnn-fjinstall--read job-file)))))
                 (seed (wnn-fjinstall--seed join)))
            (wnn-fjinstall--job job identity epoch id loaded (wnn-fjp--scan-plan scan)
                                (wnn-fjp--scan-lock scan) seed)
            (when (and archived (not (equal "done" (wnn-fjoin--get "phase" job))))
              (error "Archived installation is unfinished"))))
        (cond
         (archived nil)
         ((equal "held" phase)
          (push (list :operation-id id :reason (wnn-fjoin--get "state_status" join))
                (wnn-fjp--scan-held scan)))
         (t (setf (wnn-fjp--scan-selected scan)
                  (list :operation-id id :request-id (wnn-fjoin--get "request_id" (wnn-fjoin--get "body" join))
                        :kind (if active 'pending-install 'pending-join)))))
        (cl-incf (wnn-fjp--scan-cursor scan))))
    (wnn-fjp--check scan)
    (setf (wnn-fjp--scan-phase scan)
          (if (or (wnn-fjp--scan-selected scan) (= (wnn-fjp--scan-cursor scan) (length queue)))
              'done 'reading)))
  (list :phase (wnn-fjp--scan-phase scan) :checked (wnn-fjp--scan-cursor scan)
        :total (length (wnn-fjp--scan-queue scan))))

(defun wnn-sync-frequency-join-pending-result (scan)
  "Return only a completed advisory selection, with independent output data."
  (unless (and (wnn-fjp--scan-p scan) (eq 'done (wnn-fjp--scan-phase scan)))
    (error "No completed pending-join selection"))
  (wnn-fjp--check scan)
  (wnn-sync-frequency-state--copy
   (list :selected (wnn-fjp--scan-selected scan) :held (vconcat (reverse (wnn-fjp--scan-held scan)))
         :checked (wnn-fjp--scan-cursor scan))))

(defun wnn-sync-frequency-join-pending-start (scan reader ready-p)
  "Explicitly prepare the selected request's runner, without starting IO.
No fresh join request can replace this selection: pin its saved request ID.
The runner re-inspects current state/plan/vocabulary after readiness allows it."
  (let ((selected (plist-get (wnn-sync-frequency-join-pending-result scan) :selected)))
    (unless selected (error "No unfinished join selected"))
    (wnn-sync-frequency-join-runner-start
     (wnn-fjp--scan-identity scan) (wnn-fjp--scan-epoch scan) (wnn-fjp--scan-lock scan)
     (plist-get selected :operation-id) (wnn-fjp--scan-plan scan) reader ready-p
     (plist-get selected :request-id))))

(defun wnn-sync-frequency-join-pending-cancel (scan)
  "Invalidate SCAN without deleting any durable records."
  (unless (wnn-fjp--scan-p scan) (error "Invalid pending scan"))
  (setf (wnn-fjp--scan-phase scan) 'cancelled (wnn-fjp--scan-selected scan) nil)
  t)

(provide 'wnn-sync-frequency-join-pending)
;;; wnn-sync-frequency-join-pending.el ends here
