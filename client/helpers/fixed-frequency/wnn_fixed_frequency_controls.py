# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""固定辞書の使用禁止を学習値から分離する、明示導入用の端末側処理。

通常頻度のworkerと同じapplication-worker.lockの内側で使う。
現用の起動設定・HTTP接続・タイマーをこの部品から作らない。
"""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import struct
import tempfile
import uuid

from wnn_fixed_frequency_observation import locked, target_locked
from wnn_fixed_frequency_store import word
from wnn_frequency_model import expand
from wnn_frequency_store import canonical, identifier as operation_id, integer


def check_state(item):
    if (not isinstance(item, dict) or set(item) != {'word', 'disabled', 'revision'}
            or type(item['disabled']) is not bool or type(item['revision']) is not int
            or item['revision'] < 0):
        raise ValueError('Invalid fixed control state')
    word(item['word'])
    integer(item['revision'])
    return item


def array_offset(data, count):
    if not isinstance(data, bytes) or len(data) < 192:
        raise ValueError('Saved external frequency required')
    comments, size = struct.unpack('!II', data[156:164])
    offset = 192 + 2 * comments
    if size != count or comments > 100000 or len(data) != offset + count:
        raise ValueError('External frequency shape differs')
    return offset


class Controls:
    def __init__(self, observation, dictionary):
        self.observation = observation
        self.dictionary = dictionary
        word(dict(self.identity(), serial=0))
        self.path = observation.root / 'controls.sqlite3'
        with closing(self.connect()) as db:
            if db.execute('PRAGMA user_version').fetchone()[0] != 2:
                raise ValueError('Explicit receipt-capable control database required')
            row = db.execute('SELECT identity FROM meta').fetchone()
            if row is None or row['identity'] != canonical(self.identity()):
                raise ValueError('Explicit matching fixed control enrollment required')

    def identity(self):
        return dict(dictionary=self.dictionary,
                    dictionary_version=self.observation.pin['dictionary_version'])

    @classmethod
    def initialize(cls, observation, dictionary):
        path = observation.root / 'controls.sqlite3'
        fd, temporary = tempfile.mkstemp(prefix='.controls-', dir=observation.root)
        os.close(fd)
        with closing(sqlite3.connect(temporary)) as db:
            db.executescript('''
                CREATE TABLE meta(identity TEXT NOT NULL,stream TEXT,cursor INTEGER NOT NULL);
                CREATE TABLE inbox(serial INTEGER PRIMARY KEY,body TEXT NOT NULL);
                CREATE TABLE settled(serial INTEGER PRIMARY KEY,revision INTEGER NOT NULL,
                                     disabled INTEGER NOT NULL,saved INTEGER NOT NULL);
                CREATE TABLE reported(serial INTEGER PRIMARY KEY,revision INTEGER NOT NULL);
                CREATE TABLE intent(singleton INTEGER PRIMARY KEY CHECK(singleton=1),body TEXT NOT NULL);
                PRAGMA user_version=2;
            ''')
            identity = dict(dictionary=dictionary,
                            dictionary_version=observation.pin['dictionary_version'])
            db.execute('INSERT INTO meta VALUES(?,NULL,0)', (canonical(identity),))
            db.commit()
        with open(temporary,'rb') as stream: os.fsync(stream.fileno())
        try:
            # Publish a fully committed SQLite file, refusing an existing DB.
            os.link(temporary,path,follow_symlinks=False)
        finally:
            os.unlink(temporary)
        directory=os.open(observation.root,os.O_RDONLY|os.O_DIRECTORY)
        try: os.fsync(directory)
        finally: os.close(directory)
        return cls(observation, dictionary)

    def connect(self):
        st = self.path.lstat()
        if self.path.is_symlink() or not self.path.is_file() or st.st_nlink != 1 or st.st_uid != os.geteuid() or st.st_mode & 0o077:
            raise ValueError('Private control database required')
        db = sqlite3.connect(self.path.as_uri() + '?mode=rw', uri=True, timeout=0)
        db.row_factory = sqlite3.Row
        db.execute('PRAGMA synchronous=FULL')
        return db

    def cursor(self):
        with closing(self.connect()) as db:
            return db.execute('SELECT cursor FROM meta').fetchone()['cursor']

    def receive(self, page):
        if not isinstance(page, dict) or set(page) != {'control_version', 'stream_id', 'after', 'next_sequence', 'has_more', 'records'}:
            raise ValueError('Explicit control page required')
        operation_id(page['stream_id'])
        if (type(page['control_version']) is not int or page['control_version'] != 1
                or type(page['after']) is not int or type(page['next_sequence']) is not int
                or not 0 <= page['after'] <= page['next_sequence']
                or type(page['has_more']) is not bool or not isinstance(page['records'], list)
                or len(page['records']) > 100):
            raise ValueError('Bounded control page required')
        states = [check_state(item) for item in page['records']]
        if any({k: item['word'][k] for k in self.identity()} != self.identity() for item in states):
            raise ValueError('Control belongs to another dictionary version')
        with closing(self.connect()) as db, db:
            db.execute('BEGIN IMMEDIATE')
            meta = db.execute('SELECT * FROM meta').fetchone()
            if meta['cursor'] != page['after'] or (meta['stream'] and meta['stream'] != page['stream_id']):
                raise ValueError('Control stream changed; retained for review')
            if (page['records'] or page['has_more']) and page['next_sequence'] == page['after']:
                raise ValueError('Nonempty control page made no progress')
            for item in states:
                serial = item['word']['serial']
                row = db.execute('SELECT body FROM inbox WHERE serial=?', (serial,)).fetchone()
                settled = db.execute('SELECT revision,disabled FROM settled WHERE serial=?', (serial,)).fetchone()
                previous = json.loads(row['body']) if row else None
                for revision, disabled in ([(previous['revision'], previous['disabled'])] if previous else []) + ([(settled['revision'], bool(settled['disabled']))] if settled else []):
                    if item['revision'] < revision or (item['revision'] == revision and item['disabled'] != disabled):
                        raise ValueError('Control revision regressed or changed')
                if settled and settled['revision'] == item['revision']:
                    continue
                db.execute('INSERT INTO inbox VALUES(?,?) ON CONFLICT(serial) DO UPDATE SET body=excluded.body',
                           (serial, canonical(item)))
            db.execute('UPDATE meta SET stream=?,cursor=?', (page['stream_id'], page['next_sequence']))

    def receipts(self):
        """Only saved, settled states; at most 32 outstanding acknowledgements."""
        with closing(self.connect()) as db:
            if db.execute('SELECT 1 FROM intent').fetchone():
                raise ValueError('Recover control intent before reporting')
            rows = db.execute('SELECT s.serial,s.revision,s.disabled FROM settled s '
                              'LEFT JOIN reported r ON r.serial=s.serial '
                              'WHERE r.serial IS NULL OR r.revision<s.revision '
                              'ORDER BY s.serial LIMIT 32').fetchall()
            stream = db.execute('SELECT stream FROM meta').fetchone()[0]
        return stream, [dict(word=dict(self.identity(), serial=row['serial']),
                             revision=row['revision'], disabled=bool(row['disabled'])) for row in rows]

    def reported(self, stream, records):
        # A lost server response leaves the same receipts pending for next round.
        with closing(self.connect()) as db, db:
            db.execute('BEGIN IMMEDIATE')
            if db.execute('SELECT stream FROM meta').fetchone()[0] != stream:
                raise ValueError('Receipt stream differs')
            for item in records:
                check_state(item)
                if any(item['word'][key] != value for key,value in self.identity().items()):
                    raise ValueError('Receipt dictionary differs')
                row = db.execute('SELECT revision,disabled FROM settled WHERE serial=?',
                                 (item['word']['serial'],)).fetchone()
                if row is None or row['revision'] != item['revision'] or bool(row['disabled']) != item['disabled']:
                    raise ValueError('Receipt no longer matches settled control')
                db.execute('INSERT INTO reported VALUES(?,?) ON CONFLICT(serial) DO UPDATE '
                           'SET revision=max(reported.revision,excluded.revision)',
                           (item['word']['serial'],item['revision']))

    def disabled_serials(self):
        with closing(self.connect()) as db:
            return tuple(row[0] for row in db.execute('SELECT serial FROM settled WHERE disabled=1'))

    def disabled(self, serial):
        with closing(self.connect()) as db:
            row = db.execute('SELECT disabled FROM settled WHERE serial=?', (serial,)).fetchone()
            return bool(row and row['disabled'])

    def project(self, data):
        """Private received .h only: hide known bans from the learning scanner.

        Keep the logical pre-ban frequency. Neither 127 nor a restored value is
        emitted as a learned increase. Unknown bans still fail in the scanner.
        """
        with closing(self.connect()) as db:
            if db.execute('SELECT 1 FROM intent').fetchone():
                raise ValueError('Recover pending fixed control before observation')
            rows = db.execute('SELECT serial,saved FROM settled WHERE disabled=1').fetchall()
        if not rows:
            return data
        count = self.observation._state()['reference']['length']
        offset = array_offset(data, count)
        result = bytearray(data)
        for row in rows:
            serial = row['serial']
            if not 0 <= serial < count or (result[offset + serial] & 127) != 127:
                raise ValueError('Known disabled word was changed outside control application')
            result[offset + serial] = (result[offset + serial] & 128) | row['saved']
        return bytes(result)

    def project_file(self, path):
        # Caller passes only a new, private RPC snapshot; never the live .h.
        data = path.read_bytes()
        projected = self.project(data)
        if projected is not data:
            path.write_bytes(projected)

    def attach(self, transport):
        self.observation.snapshot_filter = self.project_file
        self.observation.disabled_serials = self.disabled_serials
        transport.snapshot_filter = self.project_file

    def _intent(self):
        with closing(self.connect()) as db:
            row = db.execute('SELECT body FROM intent').fetchone()
            return json.loads(row['body']) if row else None

    def _set_intent(self, intent):
        with closing(self.connect()) as db, db:
            db.execute('INSERT INTO intent VALUES(1,?) ON CONFLICT(singleton) DO UPDATE SET body=excluded.body',
                       (canonical(intent),))

    def _snapshot(self, transport):
        # Snapshot is saved by the validated adapter; marks remain in these bytes.
        data = transport.saved_frequency()
        count = self.observation._state()['reference']['length']
        return data, array_offset(data, count), count

    def apply(self, transport, **kwargs):
        with locked(self.observation.root / 'application-worker.lock', create=True):
            return self.run(transport, **kwargs)

    def run(self, transport, *, maximum=8, checkpoint=lambda _: None, recover_only=False):
        """Caller holds application-worker.lock and recovered ordinary writes.

        Persist an intent BEFORE HINDO_SET. An uncertain attempt is only saved and
        read back after its old writer disappears, never blindly retransmitted.
        A confirmed non-application is retried as a new absolute-value attempt in
        a later round. This may lose rare concurrent learning, never invent it.
        """
        if type(maximum) is not int or not 1 <= maximum <= 8:
            raise ValueError('Bounded control application count required')
        completed = 0
        with target_locked(self.observation, gate=True):
            for _ in range(maximum):
                intent = self._intent()
                if intent is None:
                    if recover_only:
                        return dict(status='done', completed=completed)
                    with closing(self.connect()) as db:
                        row = db.execute('SELECT body FROM inbox ORDER BY serial LIMIT 1').fetchone()
                        if row is None:
                            return dict(status='done', completed=completed)
                        item = json.loads(row['body'])
                        settled = db.execute('SELECT * FROM settled WHERE serial=?', (item['word']['serial'],)).fetchone()
                    data, offset, count = self._snapshot(transport)
                    serial = item['word']['serial']
                    if serial >= count:
                        raise ValueError('Control serial outside live dictionary')
                    before = data[offset + serial] & 127
                    if settled and settled['disabled']:
                        if before != 127:
                            raise ValueError('Previously disabled word differs')
                        saved = settled['saved']
                    else:
                        if before == 127:
                            raise ValueError('Unknown ban; do not guess restore frequency')
                        saved = before
                    expected = 127 if item['disabled'] else saved
                    transaction = str(uuid.uuid4())
                    intent = dict(state=item, saved=saved, expected=expected, phase='prepared',
                                  writer=dict(host='wnnsync', tag='c' + uuid.UUID(transaction).hex[:28]))
                    self._set_intent(intent)
                    checkpoint('control-prepared')
                if intent['phase'] not in ('prepared','writing','saved'):
                    raise ValueError('Unknown control intent phase; retained')
                if recover_only and intent['phase'] == 'prepared':
                    # No SET can precede the durable writing phase. Drop only
                    # this unstarted intent; the inbox remains for a normal run.
                    if not transport.old_absent(intent['writer']):
                        return dict(status='pending', completed=completed)
                    with closing(self.connect()) as db, db:
                        db.execute('DELETE FROM intent')
                    return dict(status='done', completed=completed)
                if intent['phase'] == 'prepared':
                    stage='open-writer'
                    try:
                        if transport.open_writer(intent['writer']) != intent['writer']:
                            raise ValueError('Acknowledged control writer differs')
                        intent['phase'] = 'writing'
                        self._set_intent(intent)
                        checkpoint('control-writing')
                        stage='write-control'
                        transport.write_control_once(dict(serial=intent['state']['word']['serial'],
                                                          frequency=-1 if intent['expected'] == 127 else expand(intent['expected'])))
                        checkpoint('control-written')
                    except OSError as error:
                        return dict(status='pending', completed=completed,
                                    failure_stage=stage,error_type=type(error).__name__)
                    finally:
                        transport.close_writer()
                if not transport.old_absent(intent['writer']):
                    return dict(status='pending', completed=completed)
                data, offset, count = self._snapshot(transport)
                serial = intent['state']['word']['serial']
                actual = data[offset + serial] & 127
                # Learning after a restore may grow; do not reduce it on readback.
                matched = actual == 127 if intent['expected'] == 127 else intent['expected'] <= actual < 127
                if not matched:
                    # Old writer is drained. No replay of the uncertain attempt.
                    # Retain inbox and prior mask; a later invocation may retry.
                    with closing(self.connect()) as db, db:
                        db.execute('DELETE FROM intent')
                    return dict(status='retry', completed=completed)
                intent['phase']='saved'
                self._set_intent(intent)
                checkpoint('control-saved')
                item = intent['state']
                with closing(self.connect()) as db, db:
                    db.execute('BEGIN IMMEDIATE')
                    db.execute('INSERT INTO settled VALUES(?,?,?,?) ON CONFLICT(serial) DO UPDATE SET revision=excluded.revision,disabled=excluded.disabled,saved=excluded.saved',
                               (serial, item['revision'], int(item['disabled']), intent['saved']))
                    row = db.execute('SELECT body FROM inbox WHERE serial=?', (serial,)).fetchone()
                    if row and json.loads(row['body']) == item:
                        db.execute('DELETE FROM inbox WHERE serial=?', (serial,))
                    db.execute('DELETE FROM intent')
                checkpoint('control-settled')
                completed += 1
        return dict(status='more', completed=completed)
