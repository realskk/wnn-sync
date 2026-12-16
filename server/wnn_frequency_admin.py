# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""頻度台帳の明示初期登録。既定は照合のみ。語・頻度・jserverを変更しない。"""
import argparse
import json
import os
from pathlib import Path
import stat

from wnn_change_log import open_database, unique_object, validate_text
from wnn_frequency_store import (
    FrequencyConflict, identifier, initialize_frequency, register_participant,
)

TABLES = {
    "frequency_config", "frequency_participants", "frequency_words",
    "frequency_contributions", "frequency_receipts",
}


def validate_plan(plan):
    if not isinstance(plan, dict) or set(plan) != {
        "bootstrap_version", "epoch_id", "principal", "participants"
    }:
        raise ValueError("unexpected bootstrap plan members")
    if type(plan["bootstrap_version"]) is not int or plan["bootstrap_version"] != 1:
        raise ValueError("unsupported bootstrap plan version")
    identifier(plan["epoch_id"])
    validate_text(plan["principal"], "principal", 255)
    participants = plan["participants"]
    if not isinstance(participants, list) or not 1 <= len(participants) <= 1000:
        raise ValueError("one to 1000 explicit participants required")
    ids, sources = set(), set()
    for participant in participants:
        if not isinstance(participant, dict) or set(participant) != {"participant_id", "source"}:
            raise ValueError("unexpected participant members")
        identifier(participant["participant_id"])
        validate_text(participant["source"], "source", 255)
        if participant["participant_id"] in ids or participant["source"] in sources:
            raise ValueError("duplicate participant ID or source")
        ids.add(participant["participant_id"])
        sources.add(participant["source"])
    return json.loads(json.dumps(plan, ensure_ascii=False))


def load_plan(path):
    """管理者本人の600・通常・単一リンクの計画ファイルだけ読む。"""
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    with os.fdopen(descriptor, "rb") as stream:
        attributes = os.fstat(stream.fileno())
        if (not stat.S_ISREG(attributes.st_mode) or attributes.st_nlink != 1
                or attributes.st_uid != os.geteuid()
                or stat.S_IMODE(attributes.st_mode) != 0o600
                or attributes.st_size > 65536):
            raise ValueError("bootstrap plan must be an owner-only regular file (0600)")
        raw = stream.read(65537)
    if len(raw) > 65536:
        raise ValueError("bootstrap plan too large")
    return validate_plan(json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object))


def inspect_bootstrap(path, plan):
    """既存履歴DBを読取専用で照合。IDを生成・推測・置換しない。"""
    plan = validate_plan(plan)
    connection = open_database(path)
    try:
        connection.execute("BEGIN")
        tables = {row[0] for row in connection.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name GLOB 'frequency_*'")}
        if tables and tables != TABLES:
            raise FrequencyConflict("bootstrap_partial_or_unknown_schema")
        registered = []
        counts = dict(words=0, contributions=0, receipts=0)
        if tables:
            config = connection.execute("SELECT * FROM frequency_config WHERE singleton=1").fetchone()
            if config is None or config["version"] != 1:
                raise FrequencyConflict("bootstrap_config_invalid")
            if config["principal"] != plan["principal"]:
                raise FrequencyConflict("principal_mismatch")
            if config["epoch_id"] != plan["epoch_id"]:
                raise FrequencyConflict("bootstrap_epoch_mismatch")
            registered = [dict(row) for row in connection.execute("SELECT * FROM frequency_participants")]
            for key, table in (("words", "frequency_words"),
                               ("contributions", "frequency_contributions"),
                               ("receipts", "frequency_receipts")):
                counts[key] = connection.execute("SELECT COUNT(*) FROM " + table).fetchone()[0]
        missing = []
        for participant in plan["participants"]:
            old = next((row for row in registered if row["participant_id"] == participant["participant_id"]), None)
            other = next((row for row in registered if row["principal"] == plan["principal"]
                          and row["source"] == participant["source"]), None)
            if ((old and (old["principal"], old["source"]) != (plan["principal"], participant["source"]))
                    or (other and other["participant_id"] != participant["participant_id"])):
                raise FrequencyConflict("participant_identity_conflict")
            if old is None:
                missing.append(participant)
        return dict(status="uninitialized" if not tables else ("participants_pending" if missing else "ready"),
                    epoch_id=plan["epoch_id"], missing_participants=missing,
                    registered_participant_count=len(registered), **counts)
    finally:
        connection.close()


def _backup(path, destination):
    """SQLiteの整合したスナップショットを新規600ファイルに保存する。"""
    destination = Path(destination).expanduser()
    descriptor = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    os.fchmod(descriptor, 0o600)
    os.close(descriptor)
    source = open_database(path)
    try:
        # Destination was exclusively created; SQLite must not create another file.
        import sqlite3
        backup = sqlite3.connect(destination.resolve().as_uri() + "?mode=rw", uri=True)
        try:
            source.backup(backup)
        finally:
            backup.close()
    finally:
        source.close()


def apply_bootstrap(path, plan, backup_path):
    """退避後に既存の明示管理関数を使用。同じ計画で中断後も再開できる。
    各処理は個別にcommitするため途中状態はあり得る。完了済みのepochや
    参加IDを再作成せず、既存の語・寄与・受付記録は保持する。
    """
    plan = validate_plan(plan)
    before = inspect_bootstrap(path, plan)
    if before["status"] == "ready":
        return dict(before, changed=False, backup_created=False)
    _backup(path, backup_path)
    current = inspect_bootstrap(path, plan)
    if current["status"] == "uninitialized":
        initialize_frequency(path, plan["epoch_id"], plan["principal"])
    for participant in plan["participants"]:
        register_participant(path, plan["principal"], participant["participant_id"], participant["source"])
    after = inspect_bootstrap(path, plan)
    if after["status"] != "ready":
        raise FrequencyConflict("bootstrap_incomplete")
    return dict(after, changed=True, backup_created=True, backup=str(backup_path))


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db", required=True)
    parser.add_argument("--plan", required=True, help="既存のowner-only初期登録計画JSON")
    parser.add_argument("--apply", action="store_true", help="明示的に初期登録する。既定は読取照合だけ")
    parser.add_argument("--backup", help="--apply時に必須の新規退避ファイル")
    args = parser.parse_args(arguments)
    if args.apply and not args.backup:
        parser.error("--apply requires --backup")
    plan = load_plan(args.plan)
    result = (apply_bootstrap(args.db, plan, args.backup) if args.apply
              else inspect_bootstrap(args.db, plan))
    print(json.dumps(result, ensure_ascii=False, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
