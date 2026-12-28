;;; test-wnn-sync-slow-http.el --- Retained fixed write recovery -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-2.0-or-later
(require 'ert)
(require 'fixed-frequency-auto-trial)

(ert-deftest wnn-fixed-http-retained-write-recovery ()
  (let* ((base (expand-file-name "~/tmp/codex/"))
         (_ (make-directory base t))
         (file (make-temp-file (expand-file-name "http-review-" base)))
         (job (list :report file :paused t)))
    (unwind-protect
        (dolist (code '(408 429 502 503 504 400 401 403 409 500))
          (with-temp-file file
            (insert (json-encode `((error_type . "TransportError")
                                   (http_failure (code . "http_status") (http_status . ,code))))))
          (should (eq (and (wnn-fixed-auto--recoverable-p job) t)
                      (and (memq code '(408 429 502 503 504)) t))))
      (delete-file file))))
