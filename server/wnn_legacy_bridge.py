# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""切替前クライアントの単語登録だけをjserver経由の新処理へ渡す。"""
import datetime
import uuid
from wnn_change_log import append_change, validate_change


def register_legacy(history_path, applier, reading, surface, part_of_speech):
    change = {"schema_version": 2, "operation_id": str(uuid.uuid4()),
              "source": "legacy-toroku-compat", "operation": "add",
              "occurred_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
              "word": {"dictionary": "ud", "reading": reading,
                       "surface": surface, "part_of_speech": part_of_speech}}
    validate_change(change)
    record = append_change(history_path, change)
    result = applier(history_path, change["word"])
    return {"received_sequence": record["sequence"], "result": result}
