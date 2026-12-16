# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private initial enrollment from an immutable pre-sharing capture.
No default endpoint, installed paths, timers, participant creation, or public IO.
Observation/exchange keep their existing versioned binary/SQLite formats.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import struct
import uuid

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('initial_join_round', HERE/'fixed-frequency-standard-round.py')
core = importlib.util.module_from_spec(spec)
spec.loader.exec_module(core)
obs = core.worker.module.obs
Exchange = core.exchange_module.Exchange


def descriptor(record, version):
    if (not isinstance(record, dict) or set(record) != {'path', 'count', 'sha256', 'dictionary_version'}
            or record['dictionary_version'] != version or type(record['count']) is not int
            or not 0 < record['count'] <= 10000000):
        raise obs.ReviewRequired('Matching initial capture descriptor required')
    path = Path(record['path'])
    allowed = (Path.home()/'tmp/codex').resolve()
    if (not path.is_absolute() or path.is_symlink() or not path.resolve().is_relative_to(allowed)
            or not isinstance(record['sha256'], str) or len(record['sha256']) != 64):
        raise obs.ReviewRequired('Private immutable input required')
    return dict(record)


def proof(path):
    fd = obs.regular(path)
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(stream.fileno())
        if info.st_uid != os.geteuid() or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600:
            raise obs.ReviewRequired('Owned private enrollment input required')
        return obs.signature(info)


class Join:
    def __init__(self, transfer, capture_id, capture, candidate, *, descriptor_validator=descriptor):
        if str(uuid.UUID(capture_id)) != capture_id:
            raise obs.ReviewRequired('Capture ID required')
        self.transfer = transfer
        self.observation = transfer.observation
        self.exchange = Exchange(transfer)
        version = self.observation.pin['dictionary_version']
        self.capture = descriptor_validator(capture, version)
        self.candidate = descriptor_validator(candidate, version)
        if self.capture['count'] != self.candidate['count']:
            raise obs.ReviewRequired('Enrollment array counts differ')
        self.identity = dict(version=1, capture_id=capture_id, capture=self.capture, candidate=self.candidate,
                             pin=self.observation.pin, sharing=transfer.sharing)
        self.key = hashlib.sha256(obs.encoded(self.identity)).hexdigest()
        self.root = self.observation.root
        self.path = self.root/'initial-join.json'

    def _write(self, value):
        ref = self.observation._stage(uuid.uuid4().hex+'.initial-join-stage.json', obs.encoded(value))
        self.observation._sync()
        os.replace(self.root/ref['file'], self.path)
        self.observation._sync()

    def _read(self):
        try:fd = obs.regular(self.path)
        except FileNotFoundError:return None
        with os.fdopen(fd, 'rb') as stream:data = stream.read(65537)
        if len(data) > 65536:
            raise obs.ReviewRequired('Bounded enrollment journal required')
        value = json.loads(data)
        if value['identity'] != self.identity or value['key'] != self.key or value['phase'] not in ('prepared', 'ready'):
            raise obs.ReviewRequired('Enrollment identity changed; retain existing records')
        return value

    def _inputs(self, journal):
        for label, record in (('capture', self.capture), ('candidate', self.candidate)):
            if proof(record['path']) != journal['proofs'][label]:
                raise obs.ReviewRequired('Enrollment input changed')
        target = journal['targets']
        if proof(self.root/target['file']) != target['proof']:
            raise obs.ReviewRequired('Initial target index changed')

    def _database(self):
        with self.transfer._connection() as connection:
            self.exchange._meta(connection)
            row = connection.execute('SELECT * FROM initial_join WHERE singleton=1').fetchone()
            if row is None or row['identity'] != self.key:
                raise obs.ReviewRequired('Transfer belongs to another initial capture')
            return dict(row)

    def initialize(self, checkpoint=lambda _:None):
        """Publish capture reference and complete DB once; never reset live growth.

        The DB is fully built at a fresh private staging name before rename.
        A crash after rename is recovered by checking its persisted origin key.
        """
        with obs.locked(self.root/'initial-join.lock', create=True):
            with obs.locked(self.root/'application-worker.lock', create=True):
                # 完了済みの導入は書込gateへ入らない。既存の不確定書込を通常workerが先に回復する。
                ready = self._read()
                if ready is not None and ready['phase'] == 'ready':
                    self.observation._version()
                    self._inputs(ready)
                    self._database()
                    return dict(status='ready', resumed=True, targets=ready['targets']['count'])
                with obs.target_locked(self.observation, gate=True):
                    self.observation._version()
                    journal = self._read()
                    if journal is None:
                        if (self.root/'current.json').exists() or self.transfer.path.exists():
                            raise obs.ReviewRequired('Existing observation/transfer is not an empty enrollment')
                        proofs = {}
                        values = {}
                        for label, record in (('capture', self.capture), ('candidate', self.candidate)):
                            before = proof(record['path'])
                            data = Path(record['path']).read_bytes()
                            if (len(data) != record['count'] or hashlib.sha256(data).hexdigest() != record['sha256']
                                    or data.translate(None, bytes(range(127))) or proof(record['path']) != before):
                                raise obs.ReviewRequired('Initial array bytes changed or disabled')
                            values[label] = data
                            proofs[label] = before
                        with open(self.observation.pin['body'], 'rb') as stream:header = stream.read(144)
                        if len(header) != 144 or struct.unpack('>I', header[140:144])[0] != self.capture['count']:
                            raise obs.ReviewRequired('Captured slot count differs from fixed body')
                        target_name = uuid.uuid4().hex+'.initial-targets.bin'
                        result = self.observation._call('initial-targets', self.root/target_name,
                                                        self.capture['path'], self.candidate['path'])
                        if result['count'] != self.capture['count'] or (self.root/target_name).stat().st_size != result['targets']*4:
                            raise obs.ReviewRequired('Initial target index differs')
                        for label, record in (('capture', self.capture), ('candidate', self.candidate)):
                            if proof(record['path']) != proofs[label]:
                                raise obs.ReviewRequired('Input changed during target preparation')
                        generation = uuid.uuid4().hex
                        reference = self.observation._stage(generation+'.bin', values['capture'])
                        state = dict(version=2, pin=self.observation.pin, generation=generation,
                                     reference=reference, head=None, pending_count=0)
                        journal = dict(identity=self.identity, key=self.key, phase='prepared', proofs=proofs, state=state,
                                       targets=dict(file=target_name, count=result['targets'], proof=proof(self.root/target_name)))
                        self._write(journal)
                        checkpoint('origin-journal')
                    self._inputs(journal)
                    if journal['phase'] == 'ready':
                        self._database()
                        return dict(status='ready', resumed=True, targets=journal['targets']['count'])
                    with obs.locked(self.root/'observation.lock', create=True):
                        if (self.root/'current.json').exists():
                            if self.observation._state() != journal['state']:
                                raise obs.ReviewRequired('Observation advanced before enrollment was ready')
                        else:
                            self.observation._publish(journal['state'], lambda _:None)
                        checkpoint('reference-published')
                    if not self.transfer.path.exists():
                        final = self.transfer.path
                        self.transfer.path = self.root/(uuid.uuid4().hex+'.initial-transfer.sqlite3')
                        try:
                            self.transfer.initialize()
                            self.exchange.initialize()
                            with self.transfer._connection() as connection:
                                with connection:
                                    connection.execute('CREATE TABLE initial_join (singleton INTEGER PRIMARY KEY CHECK(singleton=1), identity TEXT NOT NULL, cursor INTEGER NOT NULL)')
                                    connection.execute('INSERT INTO initial_join VALUES (1,?,0)', (self.key,))
                            checkpoint('transfer-staged')
                            os.rename(self.transfer.path, final)
                            self.observation._sync()
                        finally:
                            self.transfer.path = final
                        checkpoint('transfer-published')
                    self._database()
                    journal['phase'] = 'ready'
                    self._write(journal)
                    checkpoint('join-ready')
                    return dict(status='ready', resumed=False, targets=journal['targets']['count'])

    def receive(self, fetch_state, checkpoint=lambda _:None):
        """Read at most eight sparse initial states; cursor+inbox commit together.

        This does not observe or write Wnn. A subsequent ordinary round observes
        capture-to-current growth before preparing any initial shared write.
        """
        with obs.locked(self.root/'initial-join.lock', create=True):
            with obs.locked(self.root/'application-worker.lock', create=True):
                journal = self._read()
                if journal is None or journal['phase'] != 'ready':
                    raise obs.ReviewRequired('Initialize from capture before first receive')
                self._inputs(journal)
                cursor = self._database()['cursor']
                count = journal['targets']['count']
                if not 0 <= cursor <= count:
                    raise obs.ReviewRequired('Initial cursor outside target index')
                if cursor == count:return dict(received=0, complete=True, cursor=cursor)
                fd = obs.regular(self.root/journal['targets']['file'])
                try:data = os.pread(fd, min(8, count-cursor)*4, cursor*4)
                finally:os.close(fd)
                if len(data) != min(8, count-cursor)*4:
                    raise obs.ReviewRequired('Initial target page truncated')
                states = []
                previous = -1
                for offset in range(0, len(data), 4):
                    serial = struct.unpack('>I', data[offset:offset+4])[0]
                    if not previous < serial < self.capture['count']:
                        raise obs.ReviewRequired('Ordered initial targets required')
                    previous = serial
                    key = dict(dictionary=self.transfer.sharing['dictionary'], dictionary_version=self.capture['dictionary_version'], serial=serial)
                    response = fetch_state(key)
                    if (response.get('fixed_frequency_version') != 1 or response.get('status') != 'state'
                            or response.get('persisted') is not False or response.get('applied') is not False
                            or response['state']['word'] != key):
                        raise obs.ReviewRequired('Matching initial state response required')
                    states.append(response['state'])
                self._inputs(journal)
                with self.transfer._connection() as connection:
                    with connection:
                        connection.execute('BEGIN IMMEDIATE')
                        self.exchange._meta(connection)
                        row = connection.execute('SELECT * FROM initial_join WHERE singleton=1').fetchone()
                        if row['identity'] != self.key or row['cursor'] != cursor:
                            raise obs.ReviewRequired('Initial receive cursor changed')
                        for state in states:self.exchange._inbox(connection, state)
                        connection.execute('UPDATE initial_join SET cursor=? WHERE singleton=1', (cursor+len(states),))
                        checkpoint('initial-page-staged')
                checkpoint('initial-page-committed')
                return dict(received=len(states), complete=cursor+len(states)==count, cursor=cursor+len(states))
