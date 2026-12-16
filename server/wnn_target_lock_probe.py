# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""共有ロックの実行ユーザー別確認。辞書・DB・停止印を書き換えない。"""
import json
import os
import sys
from wnn_target_lock import TargetBusy, TargetPending, TargetLockError, vocabulary_lock


def main(arguments=None):
    arguments = sys.argv[1:] if arguments is None else arguments
    if len(arguments) != 1:
        print("usage: python -B -m wnn_target_lock_probe /absolute/target.lock", file=sys.stderr)
        return 3
    try:
        with vocabulary_lock(arguments[0]) as handle:
            handle.check()
            result, code = "ready", 0
    except TargetBusy:
        result, code = "busy", 1
    except TargetPending:
        result, code = "pending", 2
    except (TargetLockError, OSError, ValueError):
        result, code = "unavailable", 3
    print(json.dumps({"target_lock": result, "effective_uid": os.geteuid()}))
    return code


if __name__ == "__main__":
    raise SystemExit(main())
