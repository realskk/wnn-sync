;;; test-wnn-sync-build.el --- Builder path regression -*- lexical-binding: t; -*-
;; Copyright (C) 2026 realskk
;; SPDX-License-Identifier: GPL-2.0-or-later
(require 'ert)
(require 'cl-lib)
(require 'wnn-sync-build)
(ert-deftest wnn-sync-build-passes-absolute-home-path-to-child ()
  (let ((user-emacs-directory "~/.emacs.d/")
        (wnn-sync-build--process nil)
        captured)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args) (setq captured (plist-get args :command)) 'stub))
              ((symbol-function 'display-buffer) (lambda (&rest _) nil)))
      (wnn-sync-build-helpers))
    (let ((data (cadr (member "--data-directory" captured))))
      (should (equal data (expand-file-name "~/.emacs.d/wnn-sync/")))
      (should (file-name-absolute-p data))
      (should-not (string-prefix-p "~" data)))
    (should (equal (cadr (member "--platform" captured)) system-configuration))))
