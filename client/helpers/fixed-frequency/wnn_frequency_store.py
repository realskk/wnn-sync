# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""H-05d-1: 明示初期化した履歴DB内の頻度台帳。HTTP/RPC/実辞書は操作しない。"""
import datetime
import json
import re
import uuid

from wnn_change_log import open_database, validate_text, validate_word, normalize_occurred_at

MAX_INTEGER = 9007199254740991
_UUID4 = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
SCHEMA = (
    """CREATE TABLE frequency_config (
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL CHECK(version=1),
        epoch_id TEXT NOT NULL, principal TEXT NOT NULL)""",
    """CREATE TABLE frequency_participants (
        participant_id TEXT PRIMARY KEY, source TEXT NOT NULL, principal TEXT NOT NULL,
        UNIQUE(principal, source))""",
    """CREATE TABLE frequency_words (
        generation TEXT PRIMARY KEY, word_key TEXT NOT NULL, boundary TEXT NOT NULL,
        base INTEGER NOT NULL CHECK(base BETWEEN 0 AND 2063),
        initialized_sequence INTEGER NOT NULL CHECK(initialized_sequence>=0),
        revision INTEGER NOT NULL CHECK(revision BETWEEN 0 AND 9007199254740991),
        UNIQUE(word_key, boundary))""",
    """CREATE TABLE frequency_contributions (
        generation TEXT NOT NULL REFERENCES frequency_words(generation),
        participant_id TEXT NOT NULL REFERENCES frequency_participants(participant_id),
        total INTEGER NOT NULL CHECK(total BETWEEN 0 AND 9007199254740991),
        PRIMARY KEY(generation, participant_id))""",
    """CREATE TABLE frequency_receipts (
        request_id TEXT PRIMARY KEY, body TEXT NOT NULL, accepted_revision INTEGER NOT NULL,
        result TEXT NOT NULL CHECK(result IN ('accepted','unchanged')), recorded_at TEXT NOT NULL)""",
)


class FrequencyConflict(ValueError):
    def __init__(self, code):
        super().__init__(code)
        self.code = code


class FrequencyNotReady(FrequencyConflict):
    """状態を推測して書き換えず、再照合・明示初期化が必要。"""


def integer(value):
    if type(value) is not int or not 0 <= value <= MAX_INTEGER:
        raise ValueError("frequency integer out of range")
    return value


def identifier(value):
    if not isinstance(value, str) or _UUID4.fullmatch(value) is None:
        raise ValueError("canonical UUIDv4 required")
    return value


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def validate_contribution(body):
    if not isinstance(body, dict) or set(body) != {
        "frequency_version", "kind", "request_id", "epoch_id", "word_generation",
        "participant_id", "source", "word", "contribution_total", "observed_at"
    }:
        raise ValueError("unexpected frequency contribution members")
    if type(body["frequency_version"]) is not int or body["frequency_version"] != 1:
        raise ValueError("unsupported frequency version")
    if body["kind"] != "contribution":
        raise ValueError("unsupported frequency kind")
    for key in ("request_id", "epoch_id", "word_generation", "participant_id"):
        identifier(body[key])
    validate_text(body["source"], "source", 255)
    validate_word(body["word"])
    integer(body["contribution_total"])
    result = dict(body, word=dict(body["word"]))
    result["observed_at"] = normalize_occurred_at(body["observed_at"])
    return result


def _open(path, writable=False):
    try:
        return open_database(path, writable=writable)
    except ValueError as error:
        raise FrequencyNotReady("history_version_unsupported") from error


def initialize_frequency(path, epoch_id, principal):
    """管理用の明示操作。既存履歴DBの語彙テーブルと版を変えず、台帳を追加する。"""
    identifier(epoch_id)
    validate_text(principal, "principal", 255)
    connection = _open(path, writable=True)
    try:
        with connection:
            connection.execute("BEGIN IMMEDIATE")
            for statement in SCHEMA:
                connection.execute(statement)
            connection.execute("INSERT INTO frequency_config VALUES (1,1,?,?)", (epoch_id, principal))
    finally:
        connection.close()


def _config(connection, principal):
    if connection.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='frequency_config'").fetchone() is None:
        raise FrequencyNotReady("frequency_not_initialized")
    config = connection.execute("SELECT * FROM frequency_config WHERE singleton=1").fetchone()
    if config is None or config["version"] != 1:
        raise FrequencyNotReady("frequency_not_initialized")
    if config["principal"] != principal:
        raise FrequencyConflict("principal_mismatch")
    return config


def _write(path):
    connection = _open(path, writable=True)
    connection.execute("PRAGMA foreign_keys=ON")
    return connection


def register_participant(path, principal, participant_id, source):
    """管理用。HTTPから無認証で参加IDを自己登録できる入口は提供しない。"""
    identifier(participant_id)
    validate_text(source, "source", 255)
    connection = _write(path)
    try:
        with connection:
            connection.execute("BEGIN IMMEDIATE")
            _config(connection, principal)
            old = connection.execute("SELECT * FROM frequency_participants WHERE participant_id=?",
                                     (participant_id,)).fetchone()
            other = connection.execute("SELECT participant_id FROM frequency_participants WHERE principal=? AND source=?",
                                       (principal, source)).fetchone()
            if ((old is not None and (old["principal"], old["source"]) != (principal, source))
                    or (other is not None and other["participant_id"] != participant_id)):
                raise FrequencyConflict("participant_identity_conflict")
            if old is None:
                connection.execute("INSERT INTO frequency_participants VALUES (?,?,?)",
                                   (participant_id, source, principal))
    finally:
        connection.close()


def _lifecycle(connection, word):
    rows = connection.execute(
        """SELECT sequence, operation_id, operation, occurred_at FROM changes
        WHERE dictionary=? AND reading=? AND surface=? AND part_of_speech=?
        ORDER BY occurred_at COLLATE BINARY, operation_id COLLATE BINARY""",
        tuple(word[key] for key in ("dictionary", "reading", "surface", "part_of_speech")),
    ).fetchall()
    if not rows:
        raise FrequencyNotReady("word_unknown")
    if rows[-1]["operation"] == "delete":
        raise FrequencyNotReady("word_deleted")
    deletion = next((row for row in reversed(rows) if row["operation"] == "delete"), None)
    boundary = "initial" if deletion is None else deletion["operation_id"]
    if deletion is not None:
        # 遅着削除の前から基準を持つ台帳があり、削除より後のaddが先に届いていた。
        # 過去の学習を新しい世代へ黙って持ち越したり、初期化して捨てたりしない。
        old = connection.execute(
            "SELECT 1 FROM frequency_words WHERE word_key=? AND initialized_sequence<? LIMIT 1",
            (canonical(word), deletion["sequence"]),
        ).fetchone()
        order = (deletion["occurred_at"], deletion["operation_id"])
        late = any(row["operation"] == "add" and row["sequence"] < deletion["sequence"]
                   and (row["occurred_at"], row["operation_id"]) > order for row in rows)
        if old is not None and late:
            raise FrequencyNotReady("frequency_rebase_required")
    latest = connection.execute("SELECT COALESCE(MAX(sequence),0) FROM changes").fetchone()[0]
    return boundary, latest


def _word_row(connection, word):
    boundary, sequence = _lifecycle(connection, word)
    row = connection.execute("SELECT * FROM frequency_words WHERE word_key=? AND boundary=?",
                             (canonical(word), boundary)).fetchone()
    if row is None:
        raise FrequencyNotReady("word_frequency_not_initialized")
    return row, sequence


def _snapshot(connection, config, word, generation=None):
    row, sequence = _word_row(connection, word)
    if generation is not None and row["generation"] != generation:
        raise FrequencyConflict("word_generation_mismatch")
    contributions = [dict(participant_id=r["participant_id"], source=r["source"], contribution_total=r["total"])
                     for r in connection.execute(
                         """SELECT c.participant_id, p.source, c.total FROM frequency_contributions c
                         JOIN frequency_participants p USING(participant_id)
                         WHERE generation=? ORDER BY c.participant_id""", (row["generation"],))]
    target = integer(row["base"] + sum(r["contribution_total"] for r in contributions))
    return dict(frequency_version=1, epoch_id=config["epoch_id"], word=dict(word),
                word_generation=row["generation"], initial_frequency=row["base"],
                contributions=contributions, revision=row["revision"], target_frequency=target,
                vocabulary_sequence=sequence)


def enroll_word(path, principal, word, initial_frequency, *,
                expected_add_operation_id=None, expected_sequence=None):
    """管理用。保全・完全一致一件・使用禁止でないことは導入時に別途確認する。
    initial_frequencyは各端末の初期観測値の最大を渡す。既存世代を再初期化しない。
    expected_*を対で指定すると、同じ取引内で比較時の語彙位置と最新addを照合する。
    """
    validate_word(word)
    canonical_values = {b if b <= 4 else (b - 2 * (b >> 2)) * (1 + (b >> 2)) + (b >> 3)
                        for b in range(127)}
    if type(initial_frequency) is not int or initial_frequency not in canonical_values:
        raise ValueError("initial frequency must be a normal representable value")
    if (expected_add_operation_id is None) != (expected_sequence is None):
        raise ValueError("both enrollment snapshot guards are required")
    if expected_add_operation_id is not None:
        identifier(expected_add_operation_id)
        integer(expected_sequence)
    connection = _write(path)
    try:
        with connection:
            connection.execute("BEGIN IMMEDIATE")
            config = _config(connection, principal)
            boundary, sequence = _lifecycle(connection, word)
            if expected_add_operation_id is not None:
                current = connection.execute(
                    """SELECT operation_id FROM changes
                    WHERE dictionary=? AND reading=? AND surface=? AND part_of_speech=?
                    ORDER BY occurred_at COLLATE BINARY DESC, operation_id COLLATE BINARY DESC LIMIT 1""",
                    tuple(word[k] for k in ("dictionary", "reading", "surface", "part_of_speech")),
                ).fetchone()
                if sequence != expected_sequence or current["operation_id"] != expected_add_operation_id:
                    raise FrequencyNotReady("enrollment_snapshot_mismatch")
            old = connection.execute("SELECT 1 FROM frequency_words WHERE word_key=? AND boundary=?",
                                     (canonical(word), boundary)).fetchone()
            if old is not None:
                raise FrequencyConflict("word_already_initialized")
            connection.execute("INSERT INTO frequency_words VALUES (?,?,?,?,?,0)",
                               (str(uuid.uuid4()), canonical(word), boundary, initial_frequency, sequence))
            result = _snapshot(connection, config, word)
        return result
    finally:
        connection.close()


MAX_STATE_WORDS = 32


def validate_state_words(words):
    """照会語を先に全件検証し、重複や上限超過をDBアクセス前に拒否する。"""
    if not isinstance(words, list) or not 1 <= len(words) <= MAX_STATE_WORDS:
        raise ValueError("state query must contain 1..32 words")
    seen = set()
    for word in words:
        validate_word(word)
        key = canonical(word)
        if key in seen:
            raise ValueError("duplicate state query word")
        seen.add(key)
    return words


def get_frequency_states(path, principal, words):
    """複数語を一つの読取トランザクションで照会し、要求順で返す。
    不明/削除済みなどの語が一つでもあれば全体を失敗させ、部分結果は返さない。
    DB・頻度・受付・辞書は作成も変更もしない。
    """
    words = validate_state_words(words)
    connection = _open(path)
    try:
        connection.execute("BEGIN")
        config = _config(connection, principal)
        return [_snapshot(connection, config, word) for word in words]
    finally:
        connection.close()


def get_frequency_state(path, principal, word):
    """一つのDBスナップショットで語彙と共通頻度を返す。DBを新規作成しない。"""
    validate_word(word)
    connection = _open(path)
    try:
        connection.execute("BEGIN")
        return _snapshot(connection, _config(connection, principal), word)
    finally:
        connection.close()


def accept_contribution(path, principal, body, checkpoint=None):
    """本文照合・最大累積・版・受付記録を一つのSQLiteトランザクションで確定する。
    checkpointは試験用であり、HTTP/RPC待ちを入れない。戻り値は辞書保存済みを意味しない。
    """
    body = validate_contribution(body)
    connection = _write(path)
    try:
        with connection:
            connection.execute("BEGIN IMMEDIATE")
            config = _config(connection, principal)
            participant = connection.execute("SELECT * FROM frequency_participants WHERE participant_id=?",
                                             (body["participant_id"],)).fetchone()
            if (participant is None or participant["principal"] != principal
                    or participant["source"] != body["source"]):
                raise FrequencyConflict("participant_not_registered")
            encoded = canonical(body)
            receipt = connection.execute("SELECT * FROM frequency_receipts WHERE request_id=?",
                                         (body["request_id"],)).fetchone()
            replay = receipt is not None
            if replay:
                if receipt["body"] != encoded:
                    raise FrequencyConflict("request_id_conflict")
            else:
                if body["epoch_id"] != config["epoch_id"]:
                    raise FrequencyConflict("epoch_mismatch")
                row, _ = _word_row(connection, body["word"])
                if row["generation"] != body["word_generation"]:
                    raise FrequencyConflict("word_generation_mismatch")
                previous = connection.execute(
                    "SELECT total FROM frequency_contributions WHERE generation=? AND participant_id=?",
                    (row["generation"], body["participant_id"]),
                ).fetchone()
                previous = 0 if previous is None else previous["total"]
                changed = body["contribution_total"] > previous
                state = _snapshot(connection, config, body["word"], row["generation"])
                integer(state["target_frequency"] + max(0, body["contribution_total"] - previous))
                if changed:
                    revision = integer(row["revision"] + 1)
                    connection.execute("INSERT INTO frequency_contributions VALUES (?,?,?) ON CONFLICT(generation,participant_id) DO UPDATE SET total=excluded.total",
                                       (row["generation"], body["participant_id"], body["contribution_total"]))
                    connection.execute("UPDATE frequency_words SET revision=? WHERE generation=?",
                                       (revision, row["generation"]))
                else:
                    revision = row["revision"]
                if checkpoint:
                    checkpoint("after_contribution")
                result = "accepted" if changed else "unchanged"
                recorded_at = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")
                connection.execute("INSERT INTO frequency_receipts VALUES (?,?,?,?,?)",
                                   (body["request_id"], encoded, revision, result, recorded_at))
                if checkpoint:
                    checkpoint("after_receipt")
                receipt = connection.execute("SELECT * FROM frequency_receipts WHERE request_id=?",
                                             (body["request_id"],)).fetchone()
            try:
                if body["epoch_id"] != config["epoch_id"]:
                    raise FrequencyConflict("epoch_mismatch")
                state = _snapshot(connection, config, body["word"], body["word_generation"])
                state_status = "ready"
            except FrequencyConflict as error:
                # 過去に受付済みの再送は受付記録を返すが、新世代へは転用しない。
                if not replay:
                    raise
                state, state_status = None, error.code
            response = dict(frequency_version=1, status="replayed" if replay else receipt["result"],
                            persisted=True, applied=False,
                            receipt=dict(request_id=body["request_id"], epoch_id=body["epoch_id"],
                                         word_generation=body["word_generation"], participant_id=body["participant_id"],
                                         contribution_total=body["contribution_total"], accepted_revision=receipt["accepted_revision"],
                                         result=receipt["result"], recorded_at=receipt["recorded_at"]),
                            state=state, state_status=state_status)
        if checkpoint:
            checkpoint("after_commit")
        return response
    finally:
        connection.close()
