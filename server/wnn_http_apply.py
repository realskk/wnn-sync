# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""HTTP受付と既存の停止回復処理をつなぐ。backendはサーバー側が指定する。"""
from contextlib import nullcontext
from copy import deepcopy
from wnn_target_lock import TargetLockError, vocabulary_lock

from wnn_apply import ApplyDeferredError, apply_current, require_current_operation
from wnn_change_log import get_current_change


class CurrentApplier:
    def __init__(self, journal_path, host, backend, target_lock_file=None, *,
                 origin_directory=None, origin_identity=None):
        self.journal_path = journal_path
        self.host = host
        self.backend = backend
        self.target_lock_file = target_lock_file
        if (origin_directory is None) != (origin_identity is None):
            raise ValueError("both origin directory and identity are required")
        if origin_directory is not None and target_lock_file is None:
            raise ValueError("origin recording requires the shared target lock")
        self.origin_directory = origin_directory
        self.origin_identity = deepcopy(origin_identity)
        if origin_directory is not None:
            self._check_origin_target()

    def _check_origin_target(self):
        from wnn_word_origin import _identity
        identity = _identity(self.origin_identity)
        target = identity["target"]
        # このCommandBackendは既存Cコマンドの既定サービスを利用する。
        if (target["server_host"] != self.backend.server
                or target["environment"] != self.backend.environment
                or target["dictionary_path"] != self.backend.dictionary
                or target["server_service"] != "22273"):
            raise ValueError("origin target differs from command backend")
        if not callable(getattr(self.backend, "matches", None)) or not callable(getattr(self.backend, "add_with_result", None)):
            raise ValueError("origin recording needs a verified command backend")

    def __call__(self, history_path, word):
        # 対象ロック→既存の適用journalロックの順。設定されるまでは既存経路。
        try:
            with (vocabulary_lock(self.target_lock_file)
                  if self.target_lock_file is not None else nullcontext()) as target_lock:
                return self._apply(history_path, word, target_lock)
        except TargetLockError as error:
            raise ApplyDeferredError("frequency gate prevents vocabulary application") from error

    def _apply(self, history_path, word, target_lock=None):
        origin_factory = None
        if self.origin_directory is not None:
            from wnn_word_origin import OriginJournal

            def origin_factory(change):
                def guard():
                    target_lock.require_clear()
                    self._check_origin_target()
                    require_current_operation(history_path, word, change["operation_id"])
                    return True
                return OriginJournal(self.origin_directory, self.origin_identity, guard)

        progress = apply_current(
            history_path, self.journal_path, self.host, word, self.backend,
            origin_factory=origin_factory,
        )
        # 完了直後に別操作が届いていたら、その新しい操作まで完了したとは返さない。
        current = get_current_change(history_path, word)
        if (current is None or progress["status"] != "saved"
                or progress["operation_id"] != current["change"]["operation_id"]):
            raise ApplyDeferredError("latest operation is not confirmed saved")
        return {
            "operation_id": progress["operation_id"],
            "operation": current["change"]["operation"],
            "status": "saved",
        }
