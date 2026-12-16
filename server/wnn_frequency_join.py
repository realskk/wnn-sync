# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""新規ud語の世代確保。明示初期化した台帳のみ更新し、RPCは行わない。

originは認証済み所有者の端末による申告で、サーバーがRPCを追認した証明ではない。
呼出端末は共有ロック内で確定したcreated_zero記録から要求を作り、要求IDを先に保存する。
既存の管理用enroll_wordや273語の基準を、この経路から初期化し直さない。
"""
from copy import deepcopy
from datetime import datetime, timezone
import uuid

from wnn_change_log import validate_text, validate_word
from wnn_frequency_store import (
    _write, _config, _lifecycle, _snapshot, canonical, identifier, integer,
    FrequencyConflict, FrequencyNotReady,
)

SCHEMA = """CREATE TABLE frequency_join_receipts (
    request_id TEXT PRIMARY KEY, body TEXT NOT NULL,
    generation TEXT NOT NULL REFERENCES frequency_words(generation),
    recorded_at TEXT NOT NULL)"""


def initialize_join_store(path, principal):
    """管理用の明示操作。HTTP受付でテーブルを自動作成しない。"""
    connection = _write(path)
    try:
        with connection:
            connection.execute("BEGIN IMMEDIATE")
            _config(connection, principal)
            connection.execute(SCHEMA)
            connection.execute("CREATE INDEX frequency_join_generation ON frequency_join_receipts(generation)")
    finally:
        connection.close()


def validate_join(body):
    if not isinstance(body, dict) or set(body) != {
        "frequency_version", "kind", "request_id", "epoch_id", "participant_id",
        "source", "word", "expected_add_operation_id", "origin",
    }:
        raise ValueError("unexpected join members")
    if type(body["frequency_version"]) is not int or body["frequency_version"] != 1 or body["kind"] != "join":
        raise ValueError("unsupported join request")
    for key in ("request_id", "epoch_id", "participant_id", "expected_add_operation_id"):
        identifier(body[key])
    validate_text(body["source"], "source", 255)
    validate_word(body["word"])
    if body["word"]["dictionary"] != "ud":
        raise ValueError("only ud words may join")
    origin = body["origin"]
    if not isinstance(origin, dict) or set(origin) != {
        "operation_id", "state", "before_match_count", "entry_id", "initial_frequency",
    }:
        raise ValueError("unexpected origin assertion")
    identifier(origin["operation_id"])
    integer(origin["entry_id"])
    if (origin["state"] != "created_zero"
            or type(origin["before_match_count"]) is not int or origin["before_match_count"] != 0
            or type(origin["initial_frequency"]) is not int or origin["initial_frequency"] != 0):
        raise ValueError("a confirmed zero creation assertion is required")
    return deepcopy(body)


def _require_store(connection):
    if connection.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='frequency_join_receipts'").fetchone() is None:
        raise FrequencyNotReady("join_not_initialized")


def _current_add(connection, word):
    return connection.execute(
        """SELECT operation_id FROM changes
        WHERE dictionary=? AND reading=? AND surface=? AND part_of_speech=?
        ORDER BY occurred_at COLLATE BINARY DESC, operation_id COLLATE BINARY DESC LIMIT 1""",
        tuple(word[k] for k in ("dictionary", "reading", "surface", "part_of_speech")),
    ).fetchone()["operation_id"]


def accept_join(path, principal, body, checkpoint=None):
    """世代と受付を一取引で確定。応答喪失後も同ID・同本文で再開する。

    新しい要求は現在のaddと初回世代だけを対象とする。再送は削除後でも元の受付を
    返すが、古い世代のstateを現在へ転用せずstate_statusで保留理由を示す。
    entry_idは申告した端末内の番号であり、サーバー辞書の番号とは比較しない。
    """
    body = validate_join(body)
    connection = _write(path)
    try:
        with connection:
            connection.execute("BEGIN IMMEDIATE")
            config = _config(connection, principal)
            _require_store(connection)
            participant = connection.execute(
                "SELECT * FROM frequency_participants WHERE participant_id=?",
                (body["participant_id"],),
            ).fetchone()
            if (participant is None or participant["principal"] != principal
                    or participant["source"] != body["source"]):
                raise FrequencyConflict("participant_not_registered")
            encoded = canonical(body)
            receipt = connection.execute(
                "SELECT * FROM frequency_join_receipts WHERE request_id=?", (body["request_id"],)
            ).fetchone()
            replay = receipt is not None
            if replay:
                if receipt["body"] != encoded:
                    raise FrequencyConflict("request_id_conflict")
            else:
                if body["epoch_id"] != config["epoch_id"]:
                    raise FrequencyConflict("epoch_mismatch")
                boundary, sequence = _lifecycle(connection, body["word"])
                if boundary != "initial":
                    raise FrequencyNotReady("word_readded_requires_review")
                if _current_add(connection, body["word"]) != body["expected_add_operation_id"]:
                    raise FrequencyNotReady("join_vocabulary_changed")
                origin = connection.execute(
                    "SELECT * FROM changes WHERE operation_id=?", (body["origin"]["operation_id"],)
                ).fetchone()
                if (origin is None or origin["operation"] != "add"
                        or any(origin[key] != value for key, value in body["word"].items())):
                    raise FrequencyConflict("origin_operation_mismatch")
                row = connection.execute(
                    "SELECT * FROM frequency_words WHERE word_key=? AND boundary=?",
                    (canonical(body["word"]), boundary),
                ).fetchone()
                if row is None:
                    generation = str(uuid.uuid4())
                    connection.execute("INSERT INTO frequency_words VALUES (?,?,?,?,?,0)",
                                       (generation, canonical(body["word"]), boundary, 0, sequence))
                else:
                    # 管理導入済み語を、未証明の基準0へ読み替えて参加させない。
                    managed = connection.execute(
                        "SELECT 1 FROM frequency_join_receipts WHERE generation=? LIMIT 1",
                        (row["generation"],),
                    ).fetchone()
                    if row["base"] != 0 or managed is None:
                        raise FrequencyNotReady("existing_word_requires_review")
                    generation = row["generation"]
                if checkpoint:
                    checkpoint("after_generation")
                connection.execute("INSERT INTO frequency_join_receipts VALUES (?,?,?,?)", (
                    body["request_id"], encoded, generation,
                    datetime.now(timezone.utc).isoformat(timespec="microseconds"),
                ))
                if checkpoint:
                    checkpoint("after_receipt")
                receipt = connection.execute(
                    "SELECT * FROM frequency_join_receipts WHERE request_id=?", (body["request_id"],)
                ).fetchone()
            try:
                if body["epoch_id"] != config["epoch_id"]:
                    raise FrequencyConflict("epoch_mismatch")
                state = _snapshot(connection, config, body["word"], receipt["generation"])
                state_status = "ready"
            except FrequencyConflict as error:
                if not replay:
                    raise
                state, state_status = None, error.code
            response = dict(
                frequency_version=1, status="replayed" if replay else "joined",
                persisted=True, applied=False,
                receipt=dict(request_id=body["request_id"], epoch_id=body["epoch_id"],
                             participant_id=body["participant_id"], word_generation=receipt["generation"],
                             recorded_at=receipt["recorded_at"]),
                state=state, state_status=state_status,
            )
        if checkpoint:
            checkpoint("after_commit")
        return response
    finally:
        connection.close()
