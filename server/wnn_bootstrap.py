# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""初回状態を通常の履歴として準備・追記する。辞書への適用は別処理。"""
from copy import deepcopy
import datetime
import uuid
from wnn_change_log import append_change, validate_change, validate_word


def build_plan(entries, excluded, captured_at, source):
    """観測時刻を用い、観測後の実際の操作に勝たない初回操作を作る。"""
    observed = datetime.datetime.fromisoformat(captured_at)
    if observed.tzinfo is None:
        raise ValueError("snapshot time must include timezone")
    stamp = observed.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    result = []
    keys = set()
    for operation, words in (("add", entries), ("delete", excluded)):
        for value in words:
            word = {name: value[name] for name in ("reading", "surface", "part_of_speech")}
            word["dictionary"] = "ud"
            validate_word(word)
            key = tuple(word[name] for name in ("reading", "surface", "part_of_speech"))
            if key in keys:
                raise ValueError("duplicate or conflicting initial word")
            keys.add(key)
            change = {"schema_version": 2, "operation_id": str(uuid.uuid4()),
                      "source": source, "operation": operation,
                      "occurred_at": stamp, "word": word}
            validate_change(change)
            result.append(change)
    return result


def append_plan(history_path, changes):
    """保存済みの同一計画を再利用すれば、途中停止後も同じIDで再開できる。"""
    validated = [validate_change(deepcopy(change)) for change in changes]
    ids = [change["operation_id"] for change in validated]
    if len(ids) != len(set(ids)):
        raise ValueError("duplicate operation ID in plan")
    return [append_change(history_path, change) for change in validated]
