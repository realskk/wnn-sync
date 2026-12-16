# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""語彙履歴から頻度未参加語を探す。DB・辞書・進捗は変更しない。"""
from wnn_frequency_store import (
    _open, _config, _lifecycle, canonical, integer, FrequencyNotReady,
)


def discover_words(path, principal, *, after=0, limit=128):
    """一貫した読取スナップショットから、次の参加候補を列挙する。

    after/next_sequenceは走査位置であり、登録済み・適用済みの意味ではない。
    呼出側は候補を永続化または再照会してから走査位置を進める必要がある。
    ページ内で触れた語は、全履歴の最終有効操作で判定する。
    初期頻度の決定・実辞書照合・参加要求は別段階で行う。
    """
    integer(after)
    if type(limit) is not int or not 1 <= limit <= 512:
        raise ValueError("discovery limit must be between 1 and 512")
    connection = _open(path)
    try:
        connection.execute("BEGIN")
        config = _config(connection, principal)
        latest = connection.execute(
            "SELECT COALESCE(MAX(sequence),0) FROM changes").fetchone()[0]
        if after > latest:
            raise ValueError("discovery cursor is ahead of history")
        rows = connection.execute(
            "SELECT * FROM changes WHERE sequence>? ORDER BY sequence LIMIT ?",
            (after, limit),
        ).fetchall()
        next_sequence = rows[-1]["sequence"] if rows else after
        candidates, held, seen = [], [], set()
        for event in rows:
            word = {key: event[key] for key in
                    ("dictionary", "reading", "surface", "part_of_speech")}
            key = canonical(word)
            if word["dictionary"] != "ud" or key in seen:
                continue
            seen.add(key)
            try:
                boundary, _ = _lifecycle(connection, word)
            except FrequencyNotReady as error:
                if error.code == "word_deleted":
                    continue
                if error.code != "frequency_rebase_required":
                    raise
                held.append(dict(word=word, reason=error.code))
                continue
            if connection.execute(
                "SELECT 1 FROM frequency_words WHERE word_key=? AND boundary=?",
                (key, boundary),
            ).fetchone() is not None:
                continue
            # 削除前の学習や台帳を新世代へ勝手に持ち越さない。
            if boundary != "initial":
                held.append(dict(word=word, reason="word_readded_requires_review"))
                continue
            current = connection.execute(
                """SELECT sequence,operation_id,source FROM changes
                WHERE dictionary=? AND reading=? AND surface=? AND part_of_speech=?
                ORDER BY occurred_at COLLATE BINARY DESC,
                         operation_id COLLATE BINARY DESC LIMIT 1""",
                tuple(word.values()),
            ).fetchone()
            candidates.append(dict(word=word,
                add_operation_id=current["operation_id"],
                add_sequence=current["sequence"], source=current["source"],
                initial_frequency=None))
        return dict(discovery_version=1, epoch_id=config["epoch_id"], after=after,
                    next_sequence=next_sequence, latest_sequence=latest,
                    has_more=next_sequence < latest, candidates=candidates, held=held)
    finally:
        connection.close()
