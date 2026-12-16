;;; client.el --- WnnSync configuration example -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-2.0-or-later
;; These settings alone do not enroll a new machine or create dictionaries.
(require 'wnn-sync)
(setq wnn-sync-server-url "https://sync.example.invalid/wnn/sync/"
      wnn-sync-auth-user "your-account"
      wnn-sync-ud-dictionary "/path/on/jserver/to/usr/your-user/ud")
;; Leave wnn-sync-source nil to use system-name, or choose a distinct stable ID.
;; Passwords belong in auth-source, never in this file.
;; First make and commit a Tamago conversion, then M-x wnn-sync-now.
;; Enable automatic work only after inspecting the local and server setup.
;; (wnn-sync-mode 1)
;; M-x wnn-sync-setup reports helper readiness and existing enrollment.
;; Build native helpers with M-x wnn-sync-build-helpers before enabling.
