# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""対象辞書の協調用flock。importや取得時にファイルを作成・再初期化しない。

この部品単独では、非協調クライアントの学習や結果不明の書込を回復しない。
"""
from contextlib import contextmanager
import errno
import fcntl
import os
from pathlib import Path
import stat
import re


class TargetLockError(RuntimeError):
    pass


class TargetBusy(TargetLockError):
    pass


class TargetPending(TargetLockError):
    """頻度書込の結果が未確認。時間経過では解除しない。"""


_GATE = re.compile(rb"[BC][0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\n")


def _path(path):
    path = Path(path)
    if not path.is_absolute():
        raise TargetLockError("target lock path must be absolute")
    return path


def _valid(attributes):
    mode = stat.S_IMODE(attributes.st_mode)
    if not stat.S_ISREG(attributes.st_mode) or attributes.st_nlink != 1:
        return False
    if mode == 0o600:
        return attributes.st_uid == os.geteuid()
    if mode == 0o660:
        return (attributes.st_uid == os.geteuid()
                or attributes.st_gid in {os.getegid(), *os.getgroups()})
    return False


def initialize_target_lock(path, group=None):
    """明示初期化専用。既存の親ディレクトリに一度だけ作る。

    group指定は呼出ユーザー自身が所属するGIDのみ。sudoや権限昇格は行わない。
    導入時には対象ごとに同じファイルを設定する。既存ファイルは触らない。
    """
    path = _path(path)
    if group is not None and (type(group) is not int
                              or group not in {os.getegid(), *os.getgroups()}):
        raise TargetLockError("shared group must belong to the current user")
    descriptor = os.open(path, os.O_CREAT | os.O_EXCL | os.O_RDWR
                         | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    opened = os.fstat(descriptor)
    try:
        if group is not None:
            os.fchown(descriptor, -1, group)
        os.fchmod(descriptor, 0o660 if group is not None else 0o600)
        os.fsync(descriptor)
    except BaseException:
        try:
            current = path.lstat()
            if (current.st_dev, current.st_ino) == (opened.st_dev, opened.st_ino):
                path.unlink()
        except FileNotFoundError:
            pass
        raise
    finally:
        os.close(descriptor)


class TargetLock:
    def __init__(self, descriptor, path):
        self._descriptor = descriptor
        self.path = path

    def check(self):
        """同じファイルを保持中か確認する。破損時は処理を続けない。"""
        try:
            opened = os.fstat(self._descriptor)
            named = self.path.lstat()
        except (OSError, TypeError) as error:
            raise TargetLockError("lock disappeared or was closed") from error
        if (not _valid(opened) or not _valid(named)
                or (opened.st_dev, opened.st_ino) != (named.st_dev, named.st_ino)):
            raise TargetLockError("lock file identity or permissions changed")


    def require_clear(self):
        """共通ファイルの停止情報だけ読む。本人用の観測JSONは参照しない。"""
        self.check()
        size = os.fstat(self._descriptor).st_size
        if size not in (0, 38):
            raise TargetPending("frequency gate is corrupt; inspect before applying")
        record = os.pread(self._descriptor, 39, 0)
        if record and (not _GATE.fullmatch(record) or record[:1] == b"B"):
            raise TargetPending("frequency application is pending or gate is corrupt")
        if len(record) != size:
            raise TargetPending("frequency gate changed unexpectedly")
        self.check()


@contextmanager
def target_lock(path):
    """既存の同一ファイルをノンブロッキングで取得し、異常終了でも解放する。"""
    path = _path(path)
    descriptor = None
    handle = None
    try:
        try:
            descriptor = os.open(path, os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
            handle = TargetLock(descriptor, path)
            handle.check()
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as error:
                if error.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
                    raise TargetBusy("target lock busy; defer application") from error
                raise
            handle.check()
        except OSError as error:
            raise TargetLockError("target lock acquisition failed") from error
        yield handle
        handle.check()
    finally:
        if descriptor is not None:
            os.close(descriptor)
        if handle is not None:
            handle._descriptor = None


@contextmanager
def vocabulary_lock(path):
    """対象ロックと停止確認を一緒に行う。既存ファイルの初期化はしない。"""
    with target_lock(path) as handle:
        handle.require_clear()
        yield handle
        handle.require_clear()
