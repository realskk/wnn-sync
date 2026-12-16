# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""受け付け済みの変更履歴を読み取り専用でページ取得する。辞書は操作しない。"""
from wnn_change_log import open_database, record_from_row

MAX_SEQUENCE = 9223372036854775807
MAX_PAGE_SIZE = 100
DEFAULT_PAGE_SIZE = 50


class HistoryPositionAheadError(ValueError):
    """取得位置が現在の履歴より先。空ページとして黙って受け入れない。"""
    def __init__(self, latest_sequence):
        super().__init__("requested position is ahead of available history")
        self.latest_sequence = latest_sequence


def read_changes_page(path, after=0, limit=DEFAULT_PAGE_SIZE):
    """AFTERより後の履歴を受付番号順で返す。同一ページは単一スナップショット。

    古い操作や自ホストの操作も返す。取得番号は有効な操作の日時順ではなく、
    適用済み位置でもない。辞書反映の成否にかかわらず受け付け済み履歴を返す。
    """
    if type(after) is not int or not 0 <= after <= MAX_SEQUENCE:
        raise ValueError("after must be a nonnegative signed-64-bit integer")
    if type(limit) is not int or not 1 <= limit <= MAX_PAGE_SIZE:
        raise ValueError("limit must be an integer between 1 and 100")
    connection = open_database(path)
    try:
        connection.execute("BEGIN")
        latest = connection.execute(
            "SELECT COALESCE(MAX(sequence), 0) FROM changes"
        ).fetchone()[0]
        if after > latest:
            raise HistoryPositionAheadError(latest)
        rows = connection.execute(
            "SELECT * FROM changes WHERE sequence > ? ORDER BY sequence ASC LIMIT ?",
            (after, limit + 1),
        ).fetchall()
        records = [record_from_row(row) for row in rows[:limit]]
        return {
            "feed_version": 1,
            "after": after,
            "records": records,
            "next_sequence": records[-1]["sequence"] if records else after,
            "latest_sequence": latest,
            "has_more": len(rows) > limit,
        }
    finally:
        connection.close()
