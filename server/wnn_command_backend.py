# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""既存Cコマンドを呼ぶ同期適用用backend。シェルや常駐プロセスを使わない。"""
import os
import re
from pathlib import Path
import sqlite3
import subprocess

from wnn_change_log import database_path, validate_text, validate_word


class CommandError(RuntimeError):
    """Cコマンドが失敗、応答不明、または結果形式が想定と異なる。"""


class CommandBackend:
    def __init__(self, binary_dir, server, environment, dictionary):
        self.binary_dir = Path(binary_dir).expanduser().resolve()
        for name, value in (("server", server), ("environment", environment), ("dictionary", dictionary)):
            validate_text(value, name, 1024)
        if not dictionary.startswith("/"):
            raise ValueError("dictionary must be an absolute path on the jserver host")
        self.server = server
        self.environment = environment
        self.dictionary = dictionary
        for action in ("search", "add", "delete", "save"):
            path = self.binary_dir / ("wnn-dic-" + action)
            if not path.is_file() or not os.access(path, os.X_OK):
                raise ValueError("executable not found: " + str(path))

    def bind_target(self, journal_path, host):
        """同じ進捗DB・ホスト識別名を別の実辞書へ誤適用しない。"""
        connection = sqlite3.connect(database_path(journal_path).as_uri() + "?mode=rw", uri=True)
        try:
            with connection:
                connection.execute("BEGIN IMMEDIATE")
                if connection.execute("PRAGMA user_version").fetchone()[0] != 1:
                    raise ValueError("unsupported application journal version")
                connection.execute("""CREATE TABLE IF NOT EXISTS command_targets (
                    host TEXT PRIMARY KEY, server TEXT NOT NULL, environment TEXT NOT NULL,
                    dictionary TEXT NOT NULL, binary_dir TEXT NOT NULL
                )""")
                target = (self.server, self.environment, self.dictionary, str(self.binary_dir))
                row = connection.execute(
                    "SELECT server, environment, dictionary, binary_dir FROM command_targets WHERE host = ?",
                    (host,),
                ).fetchone()
                if row is None:
                    connection.execute(
                        "INSERT INTO command_targets VALUES (?, ?, ?, ?, ?)", (host,) + target
                    )
                elif tuple(row) != target:
                    raise ValueError("journal host is already bound to another command target")
        finally:
            connection.close()

    def run(self, action, arguments=(), accepted=(0,)):
        argv = [
            str(self.binary_dir / ("wnn-dic-" + action)),
            "-s", self.server, "-e", self.environment, "-d", self.dictionary,
        ]
        argv.extend(arguments)
        try:
            result = subprocess.run(
                argv, capture_output=True, text=True, encoding="utf-8",
                timeout=15, check=False,
            )
        except subprocess.TimeoutExpired as error:
            raise CommandError(action + " timed out; result may be unknown; no automatic retry") from error
        if result.returncode not in accepted:
            diagnostic = result.stderr.strip()
            raise CommandError(
                action + " failed (exit " + str(result.returncode) + "): "
                + diagnostic + "; inspect before retrying"
            )
        return result

    def matches(self, word):
        """完全一致語の番号と頻度を返す。頻度は変更しない。"""
        validate_word(word)
        result = self.run("search", ["--", word["reading"]], accepted=(0, 1))
        if result.returncode == 1:
            if result.stdout:
                raise CommandError("search returned no-match status with unexpected output")
            return []
        lines = result.stdout.splitlines()
        if not lines or lines[0] != "reading\tword\tpart_of_speech\tfrequency\tentry_id":
            raise CommandError("unexpected search header")
        if len(lines) < 2:
            raise CommandError("search returned success without entries")
        matches = []
        ids = set()
        for line in lines[1:]:
            fields = line.split("\t")
            if len(fields) != 5 or fields[0] != word["reading"]:
                raise CommandError("unexpected search row")
            try:
                frequency = int(fields[3])
                serial = int(fields[4])
            except ValueError as error:
                raise CommandError("invalid numeric field in search result") from error
            if serial < 0 or serial in ids:
                raise CommandError("invalid or duplicate entry_id in search result")
            ids.add(serial)
            if fields[1] == word["surface"] and fields[2] == word["part_of_speech"]:
                matches.append(dict(entry_id=serial, frequency=frequency))
        return matches

    def count(self, word):
        return len(self.matches(word))

    def add_with_result(self, word):
        """新規/既存をCの返答で区別する。結果不明時は成功を推測しない。"""
        validate_word(word)
        result = self.run("add", ["--", word["reading"], word["surface"], word["part_of_speech"]],
                          accepted=(0, 1))
        if result.returncode == 0:
            prefix = "registered: " + " / ".join(word[k] for k in
                                                   ("reading", "surface", "part_of_speech"))
            pattern = re.escape(prefix) + r"; entry_id=([0-9]+) frequency=(-?[0-9]+); no explicit save requested\n?"
        else:
            pattern = r"already exists: entry_id=([0-9]+) frequency=(-?[0-9]+) \(unchanged\)\n?"
        match = re.fullmatch(pattern, result.stdout)
        if match is None:
            raise CommandError("unexpected add acknowledgement; inspect before retrying")
        return dict(created=result.returncode == 0, entry_id=int(match[1]), frequency=int(match[2]))

    def add(self, word):
        validate_word(word)
        # 重複が別の操作で先に登録された場合の終了コード1も、再検索で確認する。
        self.run("add", ["--", word["reading"], word["surface"], word["part_of_speech"]], accepted=(0, 1))

    def delete_one(self, word):
        validate_word(word)
        # 同期deleteは全件を消す意思が明確なので、使用禁止を含む重複も1件ずつ消す。
        self.run("delete", ["-U", "--", word["reading"], word["surface"], word["part_of_speech"]])

    def save(self):
        self.run("save")
