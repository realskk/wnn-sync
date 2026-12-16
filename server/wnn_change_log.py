# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""FreeWnn変更履歴の試験用保存。HTTP通信や辞書操作は行わない。"""
import argparse
import datetime
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import uuid

SCHEMA_VERSION = 2
DATABASE_VERSION = 2
MAX_JSON_BYTES = 65536
SCHEMA = """
CREATE TABLE changes (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    schema_version INTEGER NOT NULL CHECK (schema_version = 2),
    operation_id TEXT NOT NULL UNIQUE,
    source TEXT NOT NULL,
    operation TEXT NOT NULL CHECK (operation IN ('add', 'delete')),
    dictionary TEXT NOT NULL,
    reading TEXT NOT NULL,
    surface TEXT NOT NULL,
    part_of_speech TEXT NOT NULL,
    occurred_at TEXT NOT NULL,
    recorded_at TEXT NOT NULL
)
"""


class OperationConflictError(ValueError):
    """同じ操作IDに異なる内容が指定された。"""


class ImportPreconditionError(ValueError):
    """点検後に有効操作が変わった。履歴を追加せず再確認を求める。"""


_UNCONDITIONAL = object()


def validate_import(change, expected_operation_id):
    change = validate_change(change)
    if change["operation"] != "add":
        raise ValueError("import supports add only")
    if expected_operation_id is not None:
        validate_text(expected_operation_id, "expected_operation_id", 36)
        if str(uuid.UUID(expected_operation_id)) != expected_operation_id:
            raise ValueError("expected_operation_id must be a canonical UUID or null")
    return change


def _current_row(connection, word):
    # 通常の有効操作と同じ順序。受信sequenceの大小では判定しない。
    return connection.execute(
        """SELECT * FROM changes
        WHERE dictionary = ? AND reading = ? AND surface = ? AND part_of_speech = ?
        ORDER BY occurred_at COLLATE BINARY DESC, operation_id COLLATE BINARY DESC
        LIMIT 1""",
        (word["dictionary"], word["reading"], word["surface"], word["part_of_speech"]),
    ).fetchone()


def append_import(path, change, expected_operation_id):
    """既存語の共有取込み。前提確認と追記を同一トランザクションで行う。"""
    change = validate_import(change, expected_operation_id)
    return append_change(path, change, _expected_operation_id=expected_operation_id)


def unique_object(pairs):
    """同じキーが複数あるJSONを、最後の値で上書きせずに拒否する。"""
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON key: " + key)
        result[key] = value
    return result


def validate_text(value, label, limit):
    if not isinstance(value, str) or not value or len(value) > limit:
        raise ValueError(label + " must be a nonempty string (max " + str(limit) + " characters)")
    for char in value:
        if ord(char) < 32 or ord(char) == 127:
            raise ValueError(label + " contains a control character")
    value.encode("utf-8")  # 孤立サロゲートなど、不正なUnicode文字列も拒否する。


def normalize_occurred_at(value):
    """UTCの操作日時をマイクロ秒固定桁のZ表記へ揃える。精度は切り捨てない。"""
    validate_text(value, "occurred_at", 40)
    if re.fullmatch(
        r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"
        r"(?:\.[0-9]{1,6})?(?:Z|\+00:00)", value
    ) is None:
        raise ValueError(
            "occurred_at must be a UTC timestamp (Z or +00:00, up to 6 fractional digits)"
        )
    try:
        occurred = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as error:
        raise ValueError("occurred_at is not a valid date and time") from error
    return occurred.isoformat(timespec="microseconds").replace("+00:00", "Z")


def validate_word(word):
    """同期で同じ語を識別する4項目を確認する。"""
    if not isinstance(word, dict) or set(word) != {
        "dictionary", "reading", "surface", "part_of_speech"
    }:
        raise ValueError("word must contain exactly dictionary, reading, surface, part_of_speech")
    if word["dictionary"] != "ud":
        raise ValueError("only dictionary ud is supported at this step")
    for name in ("dictionary", "reading", "surface", "part_of_speech"):
        validate_text(word[name], "word." + name, 255)


def validate_change(change):
    """保存形式だけを検証する。Wnnで登録可能かどうかの検査ではない。"""
    if not isinstance(change, dict) or set(change) != {
        "schema_version", "operation_id", "source", "operation", "word", "occurred_at"
    }:
        raise ValueError("change must contain exactly schema_version, operation_id, source, operation, word, occurred_at")
    if type(change["schema_version"]) is not int or change["schema_version"] != SCHEMA_VERSION:
        raise ValueError("unsupported schema_version (expected integer 2; occurred_at is required)")
    validate_text(change["operation_id"], "operation_id", 36)
    if str(uuid.UUID(change["operation_id"])) != change["operation_id"]:
        raise ValueError("operation_id must be a canonical UUID")
    validate_text(change["source"], "source", 255)
    if change["operation"] not in ("add", "delete"):
        raise ValueError("operation must be add or delete")
    validate_word(change["word"])
    normalized = dict(change)
    normalized["occurred_at"] = normalize_occurred_at(change["occurred_at"])
    return normalized


def load_change(path):
    with Path(path).open("rb") as stream:
        raw = stream.read(MAX_JSON_BYTES + 1)
    if len(raw) > MAX_JSON_BYTES:
        raise ValueError("JSON input exceeds 65536 bytes")
    change = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)
    return validate_change(change)


def database_path(path):
    return Path(path).expanduser().resolve()


def initialize_database(path):
    """明示指定した新規ファイルだけを初期化する。既存DBは上書きしない。"""
    path = database_path(path)
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.close(descriptor)
    connection = sqlite3.connect(path)
    try:
        connection.execute("BEGIN IMMEDIATE")
        connection.execute(SCHEMA)
        connection.execute("PRAGMA user_version = " + str(DATABASE_VERSION))
        connection.commit()
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()


def open_database(path, writable=False):
    """読み出しや追記時に、パスの誤りで空DBを自動作成しない。"""
    path = database_path(path)
    mode = "rw" if writable else "ro"
    connection = sqlite3.connect(path.as_uri() + "?mode=" + mode, uri=True, timeout=5)
    try:
        connection.row_factory = sqlite3.Row
        version = connection.execute("PRAGMA user_version").fetchone()[0]
        if version != DATABASE_VERSION:
            raise ValueError("unsupported database version (expected 2; legacy databases are not modified)")
        return connection
    except Exception:
        connection.close()
        raise


def record_from_row(row):
    return {
        "sequence": row["sequence"],
        "recorded_at": row["recorded_at"],
        "change": {
            "schema_version": row["schema_version"],
            "operation_id": row["operation_id"],
            "source": row["source"],
            "operation": row["operation"],
            "occurred_at": row["occurred_at"],
            "word": {
                "dictionary": row["dictionary"],
                "reading": row["reading"],
                "surface": row["surface"],
                "part_of_speech": row["part_of_speech"],
            },
        },
    }


def append_change(path, change, *, _expected_operation_id=_UNCONDITIONAL):
    """新規操作を保存し、同じ内容の再送なら以前の記録を返す。"""
    change = validate_change(change)
    word = change["word"]
    connection = open_database(path, writable=True)
    try:
        with connection:
            # 照会と追記を同じ書き込みトランザクションにし、同時再送を直列化する。
            connection.execute("BEGIN IMMEDIATE")
            row = connection.execute(
                "SELECT * FROM changes WHERE operation_id = ?", (change["operation_id"],)
            ).fetchone()
            if row is not None:
                record = record_from_row(row)
                if record["change"] != change:
                    raise OperationConflictError(
                        "operation_id conflict: existing change has different content"
                    )
            else:
                if _expected_operation_id is not _UNCONDITIONAL:
                    current = _current_row(connection, word)
                    current_id = None if current is None else current["operation_id"]
                    if (current_id != _expected_operation_id
                            or (current is not None and current["operation"] == "delete")):
                        raise ImportPreconditionError("shared word changed; confirm again")
                recorded_at = datetime.datetime.now(
                    datetime.timezone.utc
                ).isoformat(timespec="microseconds")
                cursor = connection.execute(
                    """INSERT INTO changes
                    (schema_version, operation_id, source, operation, dictionary,
                     reading, surface, part_of_speech, occurred_at, recorded_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                    (
                        change["schema_version"], change["operation_id"], change["source"],
                        change["operation"], word["dictionary"], word["reading"],
                        word["surface"], word["part_of_speech"], change["occurred_at"], recorded_at,
                    ),
                )
                row = connection.execute(
                    "SELECT * FROM changes WHERE sequence = ?", (cursor.lastrowid,)
                ).fetchone()
                record = record_from_row(row)
        # トランザクションの確定後に結果を返す。辞書の適用完了は意味しない。
        return record
    finally:
        connection.close()


def get_change(path, sequence):
    if type(sequence) is not int or sequence <= 0:
        raise ValueError("sequence must be a positive integer")
    connection = open_database(path)
    try:
        row = connection.execute(
            "SELECT * FROM changes WHERE sequence = ?", (sequence,)
        ).fetchone()
        return None if row is None else record_from_row(row)
    finally:
        connection.close()


def get_current_change(path, word):
    """対象語の最新操作を返す。削除も残し、到着順や受信日時では選ばない。"""
    validate_word(word)
    connection = open_database(path)
    try:
        row = _current_row(connection, word)
        return None if row is None else record_from_row(row)
    finally:
        connection.close()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("init", "append", "get", "current"):
        command = commands.add_parser(name)
        command.add_argument("--db", required=True, help="SQLite file; no implicit default")
        if name == "append":
            command.add_argument("json_file", help="UTF-8 change JSON file")
        if name == "get":
            command.add_argument("sequence", type=int)
        if name == "current":
            command.add_argument("dictionary")
            command.add_argument("reading")
            command.add_argument("surface")
            command.add_argument("part_of_speech")
    args = parser.parse_args(argv)
    try:
        if args.command == "init":
            initialize_database(args.db)
            result = {"initialized": str(database_path(args.db))}
        elif args.command == "append":
            result = append_change(args.db, load_change(args.json_file))
        elif args.command == "get":
            result = get_change(args.db, args.sequence)
        else:
            result = get_current_change(args.db, {
                "dictionary": args.dictionary, "reading": args.reading,
                "surface": args.surface, "part_of_speech": args.part_of_speech,
            })
        if result is None:
            print("not found", file=sys.stderr)
            return 1
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    except (OSError, ValueError, sqlite3.Error) as error:
        print("error: " + str(error), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
