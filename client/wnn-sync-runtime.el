;;; wnn-sync-runtime.el --- Host-local generated helpers -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-2.0-or-later
;;; Code:
(require 'json)
(defconst wnn-sync-runtime--library
  (file-name-directory (or load-file-name buffer-file-name)))
(defun wnn-sync-runtime-package-p ()
  "Whether this is a versioned package.el layout, without loading package.el."
  (and (file-readable-p (expand-file-name "wnn-sync-pkg.el" wnn-sync-runtime--library))
       (string-match-p "\\`wnn-sync-[0-9]" (file-name-nondirectory
                                             (directory-file-name wnn-sync-runtime--library)))))
(defun wnn-sync-runtime-key ()
  "Identify the source manifest and native platform used by the helper builder."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally (expand-file-name "manifest.json" wnn-sync-runtime--library))
    (goto-char (point-max))
    (insert (string 0) (encode-coding-string system-configuration 'utf-8-unix))
    (secure-hash 'sha256 (current-buffer))))
(defun wnn-sync-runtime-path (relative)
  "Resolve RELATIVE below host-local helpers or a legacy source layout.
No compilation, dictionary or network operation. Missing builds fail explicitly."
  (unless (and (stringp relative) (not (file-name-absolute-p relative))
               (not (member ".." (split-string relative "/"))))
    (error "Invalid helper path"))
  (let ((root (if (wnn-sync-runtime-package-p)
                  (let* ((key (wnn-sync-runtime-key))
                         (directory (locate-user-emacs-file (concat "wnn-sync/build/" key "/")))
                         (ready (expand-file-name "ready.json" directory)))
                    (unless (and (not (file-symlink-p directory)) (file-readable-p ready))
                      (user-error "この版のC補助が未準備です。M-x wnn-sync-build-helpersを実行してください"))
                    (let* ((json-object-type 'alist) (record (json-read-file ready)))
                      (unless (and (equal (alist-get 'key record) key)
                                   (equal (alist-get 'platform record) system-configuration))
                        (error "Host helper build identity differs")))
                    (expand-file-name "helpers/" directory))
                (expand-file-name "helpers/" wnn-sync-runtime--library))))
    (expand-file-name relative root)))
(provide 'wnn-sync-runtime)
;;; wnn-sync-runtime.el ends here
