# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""新規0作成の局所記録。呼出側が辞書の共有ロックを保持して使用する。

この部品はRPC/HTTP/辞書更新を行わない。保存したJSONは設定ではなく端末データ。
現段階ではサーバー側Python用の部品であり、通常経路へは接続しない。
"""
from contextlib import contextmanager
from copy import deepcopy
from dataclasses import dataclass
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import stat
import tempfile

from wnn_change_log import validate_change, validate_text, unique_object
from wnn_frequency_store import identifier

MAX_BYTES = 65536


def _identity(value):
    if not isinstance(value, dict) or set(value) != {"source", "server_url", "auth_user", "target"}:
        raise ValueError("invalid local origin identity")
    for key in ("source", "server_url", "auth_user"):
        validate_text(value[key], key, 1024)
    if not value["server_url"].startswith("https://"):
        raise ValueError("HTTPS origin endpoint required")
    target = value["target"]
    if not isinstance(target, dict) or set(target) != {
            "server_host", "server_service", "environment", "dictionary_path"}:
        raise ValueError("invalid origin target")
    for key, item in target.items():
        validate_text(item, key, 1024)
    if (not target["server_service"].isascii() or not target["server_service"].isdigit()
            or not 1 <= int(target["server_service"]) <= 65535
            or not target["dictionary_path"].startswith("/")):
        raise ValueError("invalid origin target port or dictionary")
    return deepcopy(value)


def _count(value):
    if type(value) is not int or not 0 <= value <= 10000:
        raise ValueError("invalid exact-match count")
    return value


def _time():
    return datetime.now(timezone.utc).isoformat(timespec="microseconds")


@dataclass(frozen=True)
class OriginAttempt:
    operation_id: str
    prepared_bytes: bytes
    # Only the invocation that durably prepared the attempt can confirm it.
    fresh: bool


class OriginJournal:
    """Private JSON records; same-ID publication is serialized with flock.

    shared_guard must verify that the caller still holds the shared target lock
    and that its target/vocabulary context remains valid.  It must return True.
    This class cannot prove jserver replies: the integration must validate them.
    """
    def __init__(self, directory, identity, shared_guard):
        supplied = Path(directory).expanduser()
        if not supplied.is_absolute() or not callable(shared_guard):
            raise ValueError("absolute local directory and shared guard required")
        self.directory = supplied.resolve()
        self.identity = _identity(identity)
        self.guard = shared_guard

    def _guard(self):
        if self.guard() is not True:
            raise ValueError("origin target lock/context not confirmed")

    def _private(self, metadata, directory=False):
        expected = stat.S_ISDIR if directory else stat.S_ISREG
        if (not expected(metadata.st_mode) or metadata.st_uid != os.getuid()
                or stat.S_IMODE(metadata.st_mode) != (0o700 if directory else 0o600)
                or (not directory and metadata.st_nlink != 1)):
            raise ValueError("private owner-only origin storage required")

    @contextmanager
    def _locked(self, operation_id):
        identifier(operation_id)
        self._guard()
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self._private(self.directory.stat(), directory=True)
        path = self.directory / (operation_id + ".lock")
        descriptor = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            self._private(os.fstat(descriptor))
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self._guard()
            yield self.directory / (operation_id + ".json")
        finally:
            os.close(descriptor)

    def _read(self, path):
        try:
            descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        except FileNotFoundError:
            return None
        with os.fdopen(descriptor, "rb") as stream:
            self._private(os.fstat(stream.fileno()))
            raw = stream.read(MAX_BYTES + 1)
        if len(raw) > MAX_BYTES:
            raise ValueError("origin record too large")
        record = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)
        self._validate(record)
        if record["change"]["operation_id"] != path.stem:
            raise ValueError("origin filename and operation ID differ")
        return record, raw

    def _validate(self, record):
        keys = {"origin_version", "identity", "change", "before_match_count", "state",
                "entry_id", "initial_frequency", "prepared_at", "confirmed_at"}
        if (not isinstance(record, dict) or set(record) != keys
                or type(record["origin_version"]) is not int or record["origin_version"] != 1
                or record["identity"] != self.identity):
            raise ValueError("origin identity/schema mismatch")
        change = validate_change(record["change"])
        if change["operation"] != "add" or change["word"]["dictionary"] != "ud":
            raise ValueError("only ud add has a creation origin")
        count = _count(record["before_match_count"])
        if datetime.fromisoformat(record["prepared_at"]).tzinfo is None:
            raise ValueError("origin timestamp requires timezone")
        if record["state"] == "prepared":
            if any(record[key] is not None for key in ("entry_id", "initial_frequency", "confirmed_at")):
                raise ValueError("prepared origin contains a completion")
        elif record["state"] == "created_zero":
            if (count != 0 or type(record["entry_id"]) is not int or record["entry_id"] < 0
                    or type(record["initial_frequency"]) is not int or record["initial_frequency"] != 0
                    or not isinstance(record["confirmed_at"], str)
                    or datetime.fromisoformat(record["confirmed_at"]).tzinfo is None):
                raise ValueError("invalid zero-creation confirmation")
        elif record["state"] == "existing":
            if (count == 0 or record["entry_id"] is not None or record["initial_frequency"] is not None
                    or not isinstance(record["confirmed_at"], str)
                    or datetime.fromisoformat(record["confirmed_at"]).tzinfo is None):
                raise ValueError("existing origin cannot claim zero creation")
        else:
            raise ValueError("unknown origin state")
        return record

    def _publish(self, path, record):
        self._validate(record)
        raw = (json.dumps(record, ensure_ascii=False, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
        if len(raw) > MAX_BYTES:
            raise ValueError("origin record too large")
        descriptor, temporary = tempfile.mkstemp(prefix=".origin-", dir=self.directory)
        try:
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(raw)
                stream.flush()
                os.fsync(stream.fileno())
            self._guard()
            os.replace(temporary, path)
            directory_fd = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
        return raw

    def begin(self, change, before_match_count):
        change = validate_change(change)
        if change["operation"] != "add" or change["word"]["dictionary"] != "ud":
            raise ValueError("only ud add has a creation origin")
        count = _count(before_match_count)
        operation_id = change["operation_id"]
        with self._locked(operation_id) as path:
            old = self._read(path)
            if old is not None:
                if old[0]["change"] != change:
                    raise ValueError("origin operation ID reused with different content")
                # A retry does not replace the captured pre-operation observation.
                return OriginAttempt(operation_id, old[1], False)
            record = dict(origin_version=1, identity=self.identity, change=change,
                          before_match_count=count, state="prepared", entry_id=None,
                          initial_frequency=None, prepared_at=_time(), confirmed_at=None)
            raw = self._publish(path, record)
            return OriginAttempt(operation_id, raw, True)

    def confirm(self, attempt, *, match_count, entry_id=None, frequency=None,
                add_confirmed=False, dictionary_saved=False):
        if not isinstance(attempt, OriginAttempt) or not attempt.fresh:
            raise ValueError("replayed/unknown attempts cannot infer creation success")
        _count(match_count)
        with self._locked(attempt.operation_id) as path:
            old = self._read(path)
            if old is None or old[1] != attempt.prepared_bytes or old[0]["state"] != "prepared":
                raise ValueError("origin preparation changed")
            record = deepcopy(old[0])
            if dictionary_saved is not True:
                raise ValueError("dictionary save is unconfirmed")
            if record["before_match_count"] == 0:
                if (add_confirmed is not True or match_count != 1
                        or type(entry_id) is not int or entry_id < 0
                        or type(frequency) is not int or frequency != 0):
                    raise ValueError("fresh zero creation is unconfirmed")
                record.update(state="created_zero", entry_id=entry_id, initial_frequency=0)
            else:
                if match_count != record["before_match_count"] or add_confirmed is not False:
                    raise ValueError("existing match set changed or an add was attempted")
                record["state"] = "existing"
            record["confirmed_at"] = _time()
            self._publish(path, record)
            return deepcopy(record)

    def read(self, operation_id):
        """Read without creating a directory, lock, file or inferred completion."""
        identifier(operation_id)
        self._guard()
        if not self.directory.exists():
            return None
        self._private(self.directory.stat(), directory=True)
        result = self._read(self.directory / (operation_id + ".json"))
        return None if result is None else deepcopy(result[0])
