# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""固定辞書の頻度台帳。明示した保存先だけを使い、辞書RPCは実行しない。"""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import sys
import tempfile

from wnn_frequency_store import canonical, identifier, integer, FrequencyConflict
from wnn_frequency_model import expand, quantize

NORMAL = bytes(range(127))


def word(value):
    if not isinstance(value, dict) or set(value) != {'dictionary', 'dictionary_version', 'serial'}:
        raise ValueError('Fixed word identity required')
    name = value['dictionary']
    if not isinstance(name, str) or not re.fullmatch('[a-z0-9][a-z0-9-]{0,127}', name) or name == 'ud':
        raise ValueError('Fixed dictionary name required')
    if not isinstance(value['dictionary_version'], str) or not re.fullmatch('[0-9a-f]{64}', value['dictionary_version']):
        raise ValueError('Dictionary content version required')
    integer(value['serial'])
    return dict(value)


def text(value):
    if not isinstance(value, str) or not value or len(value)>255 or any(ord(c)<32 for c in value):
        raise ValueError('Nonempty text required')
    return value


def contribution(body):
    if not isinstance(body, dict) or set(body) != {
        'fixed_frequency_version', 'kind', 'request_id', 'epoch_id', 'participant_id',
        'source', 'word', 'contribution_total'
    }:
        raise ValueError('Unexpected fixed contribution members')
    if type(body['fixed_frequency_version']) is not int or body['fixed_frequency_version'] != 1 or body['kind'] != 'contribution':
        raise ValueError('Unsupported fixed contribution')
    for key in ('request_id', 'epoch_id', 'participant_id'):
        identifier(body[key])
    text(body['source']); integer(body['contribution_total'])
    return dict(body, word=word(body['word']))


def signature(st):
    return [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns]


class Ledger:
    def __init__(self, root):
        # Web起動では保存先やDBを作らない。管理処理が別途準備する。
        raw = Path(root)
        if not raw.is_absolute() or raw.is_symlink():
            raise ValueError('Explicit local ledger directory required')
        self._configured_root = raw
        self.root = raw.resolve(strict=True)
        self._root_identity = None
        self._check_root()
        self.path = self.root/'fixed.sqlite3'

    def _check_root(self):
        if self._configured_root.is_symlink() or self._configured_root.resolve(strict=True) != self.root:
            raise ValueError('Ledger directory changed')
        st = self.root.lstat()
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) != 0o700:
            raise ValueError('Owned private ledger directory required')
        identity = (st.st_dev, st.st_ino)
        if self._root_identity is not None and identity != self._root_identity:
            raise ValueError('Ledger directory replaced')
        self._root_identity = identity

    @contextmanager
    def connection(self):
        self._check_root()
        st = self.path.lstat()
        if not self.path.is_file() or self.path.is_symlink() or st.st_nlink != 1 or st.st_uid != os.geteuid() or st.st_mode & 0o077:
            raise ValueError('Private ledger file required')
        connection = sqlite3.connect(self.path.as_uri()+'?mode=rw', uri=True, timeout=0)
        connection.row_factory = sqlite3.Row
        try:
            connection.execute('PRAGMA synchronous=FULL')
            connection.execute('PRAGMA foreign_keys=ON')
            yield connection
        finally:
            connection.close()

    def initialize(self, principal, epoch):
        self._check_root()
        text(principal); identifier(epoch)
        fd = os.open(self.path, os.O_CREAT|os.O_EXCL|os.O_WRONLY|os.O_NOFOLLOW, 0o600)
        os.close(fd)
        with self.connection() as connection:
            with connection:
                connection.execute('BEGIN IMMEDIATE')
                connection.execute('CREATE TABLE config (singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL, principal TEXT NOT NULL, epoch TEXT NOT NULL)')
                connection.execute('CREATE TABLE participants (id TEXT PRIMARY KEY, source TEXT NOT NULL UNIQUE)')
                connection.execute('CREATE TABLE dictionaries (name TEXT NOT NULL, version TEXT NOT NULL, count INTEGER NOT NULL, base_file TEXT NOT NULL, base_sha256 TEXT NOT NULL, signature TEXT NOT NULL, provenance TEXT NOT NULL, active INTEGER NOT NULL, PRIMARY KEY(name,version))')
                connection.execute('CREATE TABLE totals (name TEXT NOT NULL, version TEXT NOT NULL, serial INTEGER NOT NULL, participant TEXT NOT NULL REFERENCES participants(id), total INTEGER NOT NULL, PRIMARY KEY(name,version,serial,participant), FOREIGN KEY(name,version) REFERENCES dictionaries(name,version))')
                connection.execute('CREATE TABLE revisions (name TEXT NOT NULL, version TEXT NOT NULL, serial INTEGER NOT NULL, revision INTEGER NOT NULL, PRIMARY KEY(name,version,serial))')
                connection.execute('CREATE TABLE receipts (request_id TEXT PRIMARY KEY, body TEXT NOT NULL, revision INTEGER NOT NULL, result TEXT NOT NULL)')
                connection.execute('CREATE TABLE changes (sequence INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, version TEXT NOT NULL, serial INTEGER NOT NULL, revision INTEGER NOT NULL)')
                connection.execute('CREATE INDEX changes_dictionary_sequence ON changes(name,version,sequence)')
                connection.execute('INSERT INTO config VALUES (1,1,?,?)', (principal, epoch))

    def _config(self, connection, principal):
        row = connection.execute('SELECT * FROM config WHERE singleton=1').fetchone()
        if row is None or row['version'] != 1:
            raise FrequencyConflict('fixed_not_initialized')
        if row['principal'] != principal:
            raise FrequencyConflict('principal_mismatch')
        return row

    def register(self, principal, participant, source):
        identifier(participant); text(source)
        with self.connection() as connection:
            with connection:
                connection.execute('BEGIN IMMEDIATE'); self._config(connection, principal)
                row = connection.execute('SELECT * FROM participants WHERE id=? OR source=?', (participant, source)).fetchall()
                if row:
                    if len(row) != 1 or row[0]['id'] != participant or row[0]['source'] != source:
                        raise FrequencyConflict('participant_identity_conflict')
                    return
                connection.execute('INSERT INTO participants VALUES (?,?)', (participant, source))

    def enroll(self, principal, dictionary, version, candidate, provenance):
        word(dict(dictionary=dictionary, dictionary_version=version, serial=0))
        # 呼出側が照合/承認した候補だけを登録。既存学習を足す規則をここで推測しない。
        if (not isinstance(candidate, bytes) or not 0<len(candidate)<=10000000
                or candidate.translate(None, NORMAL)):
            raise ValueError('Normalized enabled base array required')
        if not isinstance(provenance, dict) or provenance.get('reviewed') is not True:
            raise ValueError('Reviewed initialization provenance required')
        sha = hashlib.sha256(candidate).hexdigest()
        with self.connection() as connection:
            with connection:
                connection.execute('BEGIN IMMEDIATE'); self._config(connection, principal)
                old = connection.execute('SELECT * FROM dictionaries WHERE name=? AND version=?', (dictionary, version)).fetchone()
                if old:
                    if old['base_sha256'] != sha or old['provenance'] != canonical(provenance):
                        raise FrequencyConflict('initial_base_conflict')
                    return
                fd, filename = tempfile.mkstemp(prefix='base-', suffix='.bin', dir=self.root)
                with os.fdopen(fd, 'wb') as stream:
                    stream.write(candidate); stream.flush(); os.fsync(stream.fileno())
                    captured = signature(os.fstat(stream.fileno()))
                directory = os.open(self.root, os.O_RDONLY|os.O_DIRECTORY)
                try: os.fsync(directory)
                finally: os.close(directory)
                connection.execute('INSERT INTO dictionaries VALUES (?,?,?,?,?,?,?,1)',
                                   (dictionary, version, len(candidate), Path(filename).name, sha,
                                    canonical(captured), canonical(provenance)))

    def _snapshot(self, connection, principal, key):
        config = self._config(connection, principal)
        row = connection.execute('SELECT * FROM dictionaries WHERE name=? AND version=?',
                                 (key['dictionary'], key['dictionary_version'])).fetchone()
        if row is None:
            raise FrequencyConflict('dictionary_version_unknown')
        if not row['active']:
            raise FrequencyConflict('dictionary_inactive')
        if key['serial'] >= row['count']:
            raise FrequencyConflict('serial_out_of_range')
        filename = row['base_file']
        if Path(filename).name != filename:
            raise ValueError('Invalid base reference')
        fd = os.open(self.root/filename, os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
        try:
            st = os.fstat(fd)
            if (signature(st) != json.loads(row['signature']) or st.st_nlink != 1
                    or st.st_uid != os.geteuid() or st.st_mode & 0o077):
                raise FrequencyConflict('initial_base_changed')
            value = os.pread(fd, 1, key['serial'])
            if (len(value) != 1 or value[0] >= 127 or signature(os.fstat(fd)) != signature(st)
                    or signature(os.stat(self.root/filename, follow_symlinks=False)) != signature(st)):
                raise FrequencyConflict('initial_base_changed')
        finally:
            os.close(fd)
        base = expand(value[0])
        args = (key['dictionary'], key['dictionary_version'], key['serial'])
        contributions = []
        target = base
        for item in connection.execute('SELECT participant,total FROM totals WHERE name=? AND version=? AND serial=? ORDER BY participant', args):
            contributions.append(dict(participant_id=item['participant'], contribution_total=item['total']))
            target = integer(target+item['total'])
        revision = connection.execute('SELECT revision FROM revisions WHERE name=? AND version=? AND serial=?', args).fetchone()
        return dict(epoch_id=config['epoch'], word=dict(key), initial_frequency=base,
                    target_frequency=target, expected_frequency=quantize(target),
                    revision=revision['revision'] if revision else 0, contributions=contributions)

    def state(self, principal, key):
        key = word(key)
        with self.connection() as connection:
            connection.execute('BEGIN')
            return self._snapshot(connection, principal, key)

    def accept(self, principal, body, checkpoint=lambda _: None):
        body = contribution(body)
        with self.connection() as connection:
            with connection:
                connection.execute('BEGIN IMMEDIATE')
                config = self._config(connection, principal)
                participant = connection.execute('SELECT * FROM participants WHERE id=?', (body['participant_id'],)).fetchone()
                if participant is None or participant['source'] != body['source']:
                    raise FrequencyConflict('participant_not_registered')
                encoded = canonical(body)
                receipt = connection.execute('SELECT * FROM receipts WHERE request_id=?', (body['request_id'],)).fetchone()
                replay = receipt is not None
                if replay:
                    if receipt['body'] != encoded:
                        raise FrequencyConflict('request_id_conflict')
                else:
                    if config['epoch'] != body['epoch_id']:
                        raise FrequencyConflict('epoch_mismatch')
                    state = self._snapshot(connection, principal, body['word'])
                    args = (body['word']['dictionary'], body['word']['dictionary_version'], body['word']['serial'])
                    previous = connection.execute('SELECT total FROM totals WHERE name=? AND version=? AND serial=? AND participant=?', (*args, body['participant_id'])).fetchone()
                    previous = previous['total'] if previous else 0
                    changed = body['contribution_total'] > previous
                    integer(state['target_frequency']+max(0, body['contribution_total']-previous))
                    revision = integer(state['revision']+int(changed))
                    if changed:
                        connection.execute('INSERT INTO totals VALUES (?,?,?,?,?) ON CONFLICT(name,version,serial,participant) DO UPDATE SET total=excluded.total', (*args, body['participant_id'], body['contribution_total']))
                        connection.execute('INSERT INTO revisions VALUES (?,?,?,?) ON CONFLICT(name,version,serial) DO UPDATE SET revision=excluded.revision', (*args, revision))
                    if changed:
                        connection.execute('INSERT INTO changes (name,version,serial,revision) VALUES (?,?,?,?)', (*args, revision))
                    checkpoint('total-staged')
                    connection.execute('INSERT INTO receipts VALUES (?,?,?,?)', (body['request_id'], encoded, revision, 'accepted' if changed else 'unchanged'))
                    checkpoint('receipt-staged')
                    receipt = connection.execute('SELECT * FROM receipts WHERE request_id=?', (body['request_id'],)).fetchone()
                state = self._snapshot(connection, principal, body['word'])
                result = dict(fixed_frequency_version=1, status='replayed' if replay else receipt['result'],
                              persisted=True, applied=False,
                              receipt=dict(request_id=body['request_id'], accepted_revision=receipt['revision'], result=receipt['result']),
                              state=state)
            checkpoint('committed')
            return result


    def changes(self, principal, dictionary, version, after, limit=8):
        """Bounded sparse changes, in the same transaction as current word states."""
        word(dict(dictionary=dictionary,dictionary_version=version,serial=0));integer(after)
        if type(limit) is not int or not 1<=limit<=8:raise ValueError('Bounded change page required')
        with self.connection() as connection:
            connection.execute('BEGIN');config=self._config(connection,principal)
            self._snapshot(connection,principal,dict(dictionary=dictionary,dictionary_version=version,serial=0))
            latest=connection.execute('SELECT coalesce(max(sequence),0) FROM changes').fetchone()[0]
            if after>latest:raise FrequencyConflict('change_cursor_ahead')
            rows=connection.execute('SELECT * FROM changes WHERE name=? AND version=? AND sequence>? ORDER BY sequence LIMIT ?',
                                    (dictionary,version,after,limit+1)).fetchall()
            records=[]
            for row in rows[:limit]:
                key=dict(dictionary=dictionary,dictionary_version=version,serial=row['serial'])
                records.append(dict(sequence=row['sequence'],state=self._snapshot(connection,principal,key)))
            more=len(rows)>limit
            return dict(epoch_id=config['epoch'],after=after,next_sequence=records[-1]['sequence'] if more else latest,
                        has_more=more,records=records)
