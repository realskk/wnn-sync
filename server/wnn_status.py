# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""受付履歴とmariの適用記録を読む。辞書や進捗を更新しない。"""
from wnn_apply import get_progress
from wnn_change_log import get_current_change, open_database, record_from_row

PAGE_SIZE = 50


def load_status(history_path, journal_path=None, host=None, before=None):
    if bool(journal_path) != bool(host):
        raise ValueError("journal and host must be configured together")
    connection = open_database(history_path)
    try:
        total = connection.execute("SELECT COUNT(*) FROM changes").fetchone()[0]
        if before is None:
            rows = connection.execute(
                "SELECT * FROM changes ORDER BY sequence DESC LIMIT ?", (PAGE_SIZE + 1,)
            ).fetchall()
        else:
            rows = connection.execute(
                "SELECT * FROM changes WHERE sequence < ? ORDER BY sequence DESC LIMIT ?",
                (before, PAGE_SIZE + 1),
            ).fetchall()
        records = []
        for row in rows[:PAGE_SIZE]:
            record = record_from_row(row)
            change = record["change"]
            current = get_current_change(history_path, change["word"])
            if current["change"]["operation_id"] != change["operation_id"]:
                status = "後続の操作あり"
            elif journal_path is None:
                status = "履歴受付のみ"
            else:
                progress = get_progress(journal_path, host, change["word"])
                if progress and progress["operation_id"] == change["operation_id"]:
                    status = "mari 保存済み" if progress["status"] == "saved" else "mari 反映待ち"
                else:
                    status = "mari 反映待ち"
            records.append({"record": record, "status": status})
        next_before = records[-1]["record"]["sequence"] if len(rows) > PAGE_SIZE else None
        return {"total": total, "records": records, "next_before": next_before}
    finally:
        connection.close()
