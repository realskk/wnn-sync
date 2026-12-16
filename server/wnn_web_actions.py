# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Web操作の受付台帳。固定辞書の制御状態を学習頻度の台帳から分離する。"""
from contextlib import closing
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import sqlite3
import uuid

from wnn_fixed_frequency_store import word as fixed_word


class Conflict(ValueError):
    pass


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(',', ':'))


def operation_id(value):
    if not isinstance(value, str) or str(uuid.UUID(value)) != value:
        raise ValueError('操作IDが不正です')
    return value


class Actions:
    def __init__(self, path):
        self.path = Path(path).resolve()
        with closing(self.connect()) as db:
            if db.execute('PRAGMA user_version').fetchone()[0] != 2:
                raise ValueError('Web操作台帳の準備が必要です')

    def connect(self):
        db = sqlite3.connect(self.path.as_uri() + '?mode=rw', uri=True, timeout=2)
        db.row_factory = sqlite3.Row
        db.execute('PRAGMA synchronous=FULL')
        return db

    @staticmethod
    def initialize(path):
        path = Path(path)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.close(fd)
        with closing(sqlite3.connect(path)) as db:
            db.executescript('''
                CREATE TABLE operations(
                    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                    operation_id TEXT UNIQUE NOT NULL,body TEXT NOT NULL,result TEXT NOT NULL,
                    created_at TEXT NOT NULL);
                CREATE TABLE controls(
                    dictionary TEXT NOT NULL,version TEXT NOT NULL,serial INTEGER NOT NULL,
                    disabled INTEGER NOT NULL CHECK(disabled IN (0,1)),revision INTEGER NOT NULL,
                    PRIMARY KEY(dictionary,version,serial));
                CREATE TABLE acknowledgements(
                    dictionary TEXT NOT NULL,version TEXT NOT NULL,serial INTEGER NOT NULL,
                    target TEXT NOT NULL,revision INTEGER NOT NULL,
                    PRIMARY KEY(dictionary,version,serial,target));
                CREATE TABLE control_revisions(dictionary TEXT NOT NULL,version TEXT NOT NULL,
                    serial INTEGER NOT NULL,revision INTEGER NOT NULL,disabled INTEGER NOT NULL,
                    PRIMARY KEY(dictionary,version,serial,revision));
                CREATE TABLE control_stream(stream_id TEXT NOT NULL);
                PRAGMA user_version=2;
            ''')
            db.execute("INSERT INTO control_stream VALUES(?)", (str(uuid.uuid4()),))
            db.commit()

    def states(self, keys):
        result = []
        with closing(self.connect()) as db:
            db.execute('BEGIN')
            for key in keys:
                fixed_word(key)
                row = db.execute('SELECT disabled,revision FROM controls WHERE dictionary=? AND version=? AND serial=?',
                                 (key['dictionary'], key['dictionary_version'], key['serial'])).fetchone()
                result.append(dict(word=key, disabled=bool(row['disabled']) if row else False,
                                   revision=row['revision'] if row else 0))
        return result

    def accept(self, identity, operation, action, expected):
        operation_id(operation)
        if not identity or action not in ('disable', 'restore') or not 1 <= len(expected) <= 100:
            raise ValueError('操作が不正です')
        seen = set()
        for item in expected:
            if set(item) != {'word', 'revision'} or type(item['revision']) is not int or item['revision'] < 0:
                raise ValueError('確認時の状態が不正です')
            fixed_word(item['word'])
            marker = canonical(item['word'])
            if marker in seen:
                raise ValueError('対象が重複しています')
            seen.add(marker)
        # 順序に意味は持たせず、同じIDの再送を同一操作として扱う。
        expected = sorted(expected, key=lambda item: canonical(item['word']))
        body = canonical(dict(identity=identity, action=action, expected=expected))
        with closing(self.connect()) as db:
            with db:
                db.execute('BEGIN IMMEDIATE')
                previous = db.execute('SELECT body,result FROM operations WHERE operation_id=?', (operation,)).fetchone()
                if previous:
                    if previous['body'] != body:
                        raise Conflict('同じ操作IDに異なる内容が指定されました')
                    return json.loads(previous['result'])
                plans = []
                for item in expected:
                    key = item['word']
                    row = db.execute('SELECT disabled,revision FROM controls WHERE dictionary=? AND version=? AND serial=?',
                                     (key['dictionary'], key['dictionary_version'], key['serial'])).fetchone()
                    revision = row['revision'] if row else 0
                    if revision != item['revision']:
                        raise Conflict('確認後に状態が変わりました。選択し直してください')
                    disabled = action == 'disable'
                    changed = bool(row['disabled']) != disabled if row else disabled
                    plans.append(dict(word=key, disabled=disabled, revision=revision + int(changed)))
                result = dict(operation_id=operation, action=action, status='accepted', targets=plans)
                db.execute('INSERT INTO operations(operation_id,body,result,created_at) VALUES(?,?,?,?)',
                           (operation, body, canonical(result), datetime.now(timezone.utc).isoformat()))
                for item in plans:
                    key = item['word']
                    db.execute('INSERT INTO controls VALUES(?,?,?,?,?) ON CONFLICT(dictionary,version,serial) '
                               'DO UPDATE SET disabled=excluded.disabled,revision=excluded.revision',
                               (key['dictionary'], key['dictionary_version'], key['serial'], int(item['disabled']), item['revision']))
                    db.execute('INSERT OR IGNORE INTO control_revisions VALUES(?,?,?,?,?)',
                               (key['dictionary'],key['dictionary_version'],key['serial'],item['revision'],int(item['disabled'])))
                return result

    def recent(self):
        with closing(self.connect()) as db:
            rows = db.execute('SELECT operation_id,result,created_at FROM operations ORDER BY sequence DESC LIMIT 30').fetchall()
            return [dict(operation_id=row['operation_id'], result=json.loads(row['result']), created_at=row['created_at']) for row in rows]

    def acknowledge(self, target, stream, records):
        """Authenticated route validates the enrolled target before this call.

        Old confirmations are retained as old, never mistaken for a newer edit.
        The response echoes the exact receipt batch for safe idempotent replay.
        """
        from wnn_fixed_frequency_controls import check_state
        operation_id(target); operation_id(stream)
        if not isinstance(records, list) or not 1 <= len(records) <= 100:
            raise ValueError('Bounded saved control receipts required')
        seen=set()
        with closing(self.connect()) as db, db:
            db.execute('BEGIN IMMEDIATE')
            if db.execute('SELECT stream_id FROM control_stream').fetchone()[0] != stream:
                raise Conflict('Control receipt stream differs')
            for item in records:
                check_state(item)
                key=item['word']; marker=canonical(key)
                if marker in seen: raise ValueError('Duplicate control receipt')
                seen.add(marker)
                published=db.execute('SELECT disabled FROM control_revisions '
                    'WHERE dictionary=? AND version=? AND serial=? AND revision=?',
                    (key['dictionary'],key['dictionary_version'],key['serial'],item['revision'])).fetchone()
                if published is None or bool(published['disabled']) != item['disabled']:
                    raise Conflict('Unpublished control receipt')
                db.execute('INSERT INTO acknowledgements VALUES(?,?,?,?,?) '
                           'ON CONFLICT(dictionary,version,serial,target) DO UPDATE '
                           'SET revision=max(acknowledgements.revision,excluded.revision)',
                           (key['dictionary'],key['dictionary_version'],key['serial'],target,item['revision']))
        return dict(control_version=1,stream_id=stream,target=target,status='saved',records=records)

    def delivery(self, keys, targets):
        """An absent receipt means unconfirmed, not a successful application."""
        result=[]
        with closing(self.connect()) as db:
            db.execute('BEGIN')
            for key in keys:
                fixed_word(key)
                current=db.execute('SELECT disabled,revision FROM controls WHERE dictionary=? AND version=? AND serial=?',
                    (key['dictionary'],key['dictionary_version'],key['serial'])).fetchone()
                state=dict(word=key,disabled=bool(current['disabled']) if current else False,
                           revision=current['revision'] if current else 0)
                rows=db.execute('SELECT target,revision FROM acknowledgements '
                                'WHERE dictionary=? AND version=? AND serial=?',
                                (key['dictionary'],key['dictionary_version'],key['serial'])).fetchall()
                confirmed={row['target']:row['revision'] for row in rows}
                result.append(dict(state,targets=[dict(target=target,label=label,
                    confirmed=state['revision']>0 and confirmed.get(target,-1)>=state['revision'])
                    for target,label in targets.items()]))
        return result

    def changes(self, dictionary, version, after, limit=1):
        """One operation per page: at most 100 row controls, no learned totals.

        The cursor advances past unrelated dictionaries too. Distribution is an
        explicit opt-in: older databases without control_stream cannot serve it.
        """
        fixed_word(dict(dictionary=dictionary, dictionary_version=version, serial=0))
        if type(after) is not int or after < 0 or type(limit) is not int or limit != 1:
            raise ValueError('Bounded fixed control cursor required')
        with closing(self.connect()) as db:
            db.execute('BEGIN')
            stream = db.execute('SELECT stream_id FROM control_stream').fetchone()
            rows = db.execute('SELECT sequence,result FROM operations WHERE sequence>? ORDER BY sequence LIMIT 2', (after,)).fetchall()
            latest = db.execute('SELECT coalesce(max(sequence),0) FROM operations').fetchone()[0]
            if stream is None or after > latest:
                raise ValueError('Control stream or cursor differs')
            records = []
            for row in rows[:1]:
                for item in json.loads(row['result'])['targets']:
                    if item['word']['dictionary'] == dictionary and item['word']['dictionary_version'] == version:
                        records.append(item)
            return dict(control_version=1, stream_id=stream['stream_id'], after=after,
                        next_sequence=rows[0]['sequence'] if rows else after,
                        has_more=len(rows)>1, records=records)
