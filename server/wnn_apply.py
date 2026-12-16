# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""C-17: 1ホストで登録・削除を再開する処理。runは指定した実辞書を変更する。"""
import argparse
from contextlib import contextmanager
import datetime
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import sys

from wnn_change_log import database_path, get_current_change, validate_text, validate_word

JOURNAL_VERSION = 1
JOURNAL_SCHEMA = """
CREATE TABLE registration_progress (
    host TEXT NOT NULL,
    dictionary TEXT NOT NULL,
    reading TEXT NOT NULL,
    surface TEXT NOT NULL,
    part_of_speech TEXT NOT NULL,
    operation_id TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('pending', 'saved')),
    last_error TEXT,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (host, dictionary, reading, surface, part_of_speech)
)
"""


class ApplyDeferredError(RuntimeError):
    """新しい操作が届いた等の理由で完了にできない。"""


def key_values(host, word):
    validate_text(host, "host", 255)
    validate_word(word)
    return (host, word["dictionary"], word["reading"], word["surface"], word["part_of_speech"])


def initialize_journal(path):
    path = database_path(path)
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.close(descriptor)
    connection = sqlite3.connect(path)
    try:
        connection.execute("BEGIN IMMEDIATE")
        connection.execute(JOURNAL_SCHEMA)
        connection.execute("PRAGMA user_version = 1")
        connection.commit()
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()


def open_journal(path, writable=False):
    mode = "rw" if writable else "ro"
    connection = sqlite3.connect(database_path(path).as_uri() + "?mode=" + mode, uri=True, timeout=5)
    try:
        connection.row_factory = sqlite3.Row
        if connection.execute("PRAGMA user_version").fetchone()[0] != JOURNAL_VERSION:
            raise ValueError("unsupported application journal version")
        return connection
    except Exception:
        connection.close()
        raise


def get_progress(path, host, word):
    values = key_values(host, word)
    connection = open_journal(path)
    try:
        row = connection.execute(
            """SELECT operation_id, status, last_error, updated_at
            FROM registration_progress
            WHERE host = ? AND dictionary = ? AND reading = ?
              AND surface = ? AND part_of_speech = ?""", values,
        ).fetchone()
        return None if row is None else dict(row)
    finally:
        connection.close()


def write_progress(path, host, word, operation_id, status, error=None):
    values = key_values(host, word)
    updated_at = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")
    connection = open_journal(path, writable=True)
    try:
        with connection:
            connection.execute(
                """INSERT INTO registration_progress
                (host, dictionary, reading, surface, part_of_speech,
                 operation_id, status, last_error, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (host, dictionary, reading, surface, part_of_speech)
                DO UPDATE SET operation_id = excluded.operation_id,
                  status = excluded.status, last_error = excluded.last_error,
                  updated_at = excluded.updated_at""",
                values + (operation_id, status, error, updated_at),
            )
    finally:
        connection.close()


@contextmanager
def application_lock(journal_path):
    """同じ記録を使う適用処理を1つにする。プロセス終了時にはOSが解除する。"""
    lock_path = Path(str(database_path(journal_path)) + ".lock")
    descriptor = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ApplyDeferredError("another application is running for this journal") from error
        yield
    finally:
        os.close(descriptor)


def require_current_operation(history_path, word, operation_id):
    current = get_current_change(history_path, word)
    if current is None or current["change"]["operation_id"] != operation_id:
        raise ApplyDeferredError("a newer operation arrived; pending until the next attempt")


def dictionary_count(backend, word):
    count = backend.count(word)
    if type(count) is not int or count < 0:
        raise ValueError("dictionary lookup did not return a valid count")
    return count


def apply_current(history_path, journal_path, host, word, backend, checkpoint=None,
                  _required_operation=None, origin_factory=None):
    """最新のaddなら1件以上、deleteなら0件へ揃えて保存する。

    backend.count(word)は完全一致件数、add(word)は登録、delete_one(word)は
    完全一致の1件だけを削除する。save()は明示保存の成功確認後だけ戻る。
    checkpointは停止試験用。CommandBackendを指定すると実jserverを操作する。
    origin_factoryは共有対象ロックの内側で作る局所記録用。省略時は従来経路。
    """
    key_values(host, word)

    def point(name):
        if checkpoint is not None:
            checkpoint(name)

    with application_lock(journal_path):
        current = get_current_change(history_path, word)
        if current is None:
            raise ValueError("no history for this word")
        operation_id = current["change"]["operation_id"]
        operation = current["change"]["operation"]
        # 実コマンド接続では、保存済みの早期終了より前に接続先との対応を確認する。
        bind_target = getattr(backend, "bind_target", None)
        if bind_target is not None:
            bind_target(journal_path, host)
        previous = get_progress(journal_path, host, word)
        if _required_operation is not None and operation != _required_operation:
            write_progress(journal_path, host, word, operation_id, "pending",
                           "registration-only call cannot apply delete")
            raise ApplyDeferredError("latest operation is delete; no registration requested")
        if previous and previous["operation_id"] == operation_id and previous["status"] == "saved":
            return previous

        write_progress(journal_path, host, word, operation_id, "pending")
        origin = attempt = add_result = None
        try:
            point("after_pending")
            require_current_operation(history_path, word, operation_id)
            count = dictionary_count(backend, word)
            if operation == "add":
                if origin_factory is not None:
                    if not callable(getattr(backend, "matches", None)) or not callable(getattr(backend, "add_with_result", None)):
                        raise ValueError("origin recording needs a verified command backend")
                    origin = origin_factory(current["change"])
                    attempt = origin.begin(current["change"], count)
                    point("after_origin_prepared")
                    require_current_operation(history_path, word, operation_id)
                if count == 0:
                    if origin is None:
                        backend.add(word)
                    else:
                        add_result = backend.add_with_result(word)
                point("after_registration")
                require_current_operation(history_path, word, operation_id)
                # 同期のaddは存在を確保する。重複の整理や頻度の初期化はしない。
                if dictionary_count(backend, word) < 1:
                    raise ApplyDeferredError("registration verification failed")
            else:
                while count > 0:
                    require_current_operation(history_path, word, operation_id)
                    backend.delete_one(word)
                    point("after_deletion")
                    require_current_operation(history_path, word, operation_id)
                    remaining = dictionary_count(backend, word)
                    if remaining != count - 1:
                        raise ApplyDeferredError(
                            "deletion count changed unexpectedly; inspect before retrying"
                        )
                    count = remaining
                point("after_deletions")
                require_current_operation(history_path, word, operation_id)
                if dictionary_count(backend, word) != 0:
                    raise ApplyDeferredError("deletion verification failed")
            # 既に存在する/存在しない場合も、pendingなら明示保存してから完了にする。
            backend.save()
            point("after_save")
            require_current_operation(history_path, word, operation_id)
            if origin is not None and attempt.fresh:
                entries = backend.matches(word)
                require_current_operation(history_path, word, operation_id)
                if (count == 0 and add_result is not None and add_result["created"]
                        and add_result["frequency"] == 0 and len(entries) == 1
                        and entries[0]["entry_id"] == add_result["entry_id"]
                        and entries[0]["frequency"] == 0):
                    origin.confirm(attempt, match_count=1, entry_id=entries[0]["entry_id"],
                                   frequency=0, add_confirmed=True, dictionary_saved=True)
                elif count > 0 and len(entries) == count and add_result is None:
                    origin.confirm(attempt, match_count=count, dictionary_saved=True)
                # 非0/重複/既存応答等は推測せずpreparedを維持。語彙保存は完了可能。
                point("after_origin_confirmed")
                require_current_operation(history_path, word, operation_id)
            write_progress(journal_path, host, word, operation_id, "saved")
            point("after_complete")
        except Exception as error:
            write_progress(journal_path, host, word, operation_id, "pending", str(error))
            raise
        return get_progress(journal_path, host, word)


def apply_registration(history_path, journal_path, host, word, backend, checkpoint=None):
    """C-17aの登録専用呼出しを維持する。deleteを誤って適用しない。"""
    return apply_current(
        history_path, journal_path, host, word, backend,
        checkpoint=checkpoint, _required_operation="add",
    )


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    initialize = commands.add_parser("init")
    initialize.add_argument("--journal", required=True)
    for action in ("status", "run"):
        command = commands.add_parser(action)
        command.add_argument("--journal", required=True)
        command.add_argument("--history", required=True)
        command.add_argument("--host", required=True)
        if action == "run":
            command.add_argument("--bin-dir", required=True)
            command.add_argument("--server", required=True)
            command.add_argument("--environment", required=True)
            command.add_argument("--dictionary", required=True, help="absolute path on jserver host")
        for name in ("dictionary_name", "reading", "surface", "part_of_speech"):
            command.add_argument(name)
    args = parser.parse_args(argv)
    try:
        if args.command == "init":
            initialize_journal(args.journal)
            result = {"initialized": str(database_path(args.journal))}
        else:
            word = {
                "dictionary": args.dictionary_name, "reading": args.reading,
                "surface": args.surface, "part_of_speech": args.part_of_speech,
            }
            if args.command == "run":
                from wnn_command_backend import CommandBackend
                backend = CommandBackend(
                    args.bin_dir, args.server, args.environment, args.dictionary
                )
                result = apply_current(
                    args.history, args.journal, args.host, word, backend
                )
            else:
                progress = get_progress(args.journal, args.host, word)
                current = get_current_change(args.history, word)
                result = {"progress": progress, "current": current, "up_to_date": False}
                if progress and current:
                    result["up_to_date"] = (
                        progress["status"] == "saved"
                        and progress["operation_id"] == current["change"]["operation_id"]
                    )
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    except (OSError, ValueError, RuntimeError, sqlite3.Error) as error:
        print("error: " + str(error), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
