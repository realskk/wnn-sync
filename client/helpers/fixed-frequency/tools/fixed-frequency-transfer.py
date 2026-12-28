# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private sparse observation -> cumulative request handoff; no HTTP or Wnn RPC.
The request format is experimental and is NOT accepted by the ud-only API.
Only explicitly initialized stores below ~/tmp/codex are supported.
"""
from contextlib import contextmanager
import importlib.util
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import uuid

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from wnn_frequency_store import canonical, identifier, integer
from wnn_frequency_model import expand

# -Iでもsys.pathを広げず、同じ私有ソースのloaderだけを共有する。
_loader_path = HERE / 'fixed-frequency-modules.py'
_loader_key = '_wnn_fixed_frequency_loader:' + str(_loader_path)
if _loader_key not in sys.modules:
    _loader_spec = importlib.util.spec_from_file_location(_loader_key, _loader_path)
    _loader = importlib.util.module_from_spec(_loader_spec)
    _loader_spec.loader.exec_module(_loader)
    sys.modules[_loader_key] = _loader
load = sys.modules[_loader_key].load

observer_module = load('fixed_observer','fixed-frequency-observer.py')
ReviewRequired = observer_module.ReviewRequired


def identity(value):
    if not isinstance(value, dict) or set(value) != {
        'dictionary', 'dictionary_version', 'epoch_id', 'participant_id', 'source'
    }:
        raise ReviewRequired('Explicit fixed dictionary identity required')
    name = value['dictionary']
    if not isinstance(name, str) or not re.fullmatch('[a-z0-9][a-z0-9-]{0,127}', name) or name == 'ud':
        raise ReviewRequired('Fixed dictionary name required')
    if not isinstance(value['dictionary_version'], str) or not re.fullmatch('[0-9a-f]{64}', value['dictionary_version']):
        raise ReviewRequired('Dictionary payload hash required')
    for key in ('epoch_id', 'participant_id'):
        identifier(value[key])
    source = value['source']
    if not isinstance(source, str) or not source or len(source) > 255 or any(ord(c) < 32 for c in source):
        raise ReviewRequired('Source required')
    return dict(value)


class Transfer:
    def __init__(self, observation, sharing):
        self.observation = observation
        self.sharing = identity(sharing)
        if sharing['dictionary_version'] != observation.pin['dictionary_version']:
            raise ReviewRequired('Observation version differs')
        self.path = observation.root/'transfer.sqlite3'
        self.batches_read = 0

    @contextmanager
    def _connection(self):
        # 初期化後は存在する私有DBだけを開く。紛失時に空DBを再作成しない。
        fd = observer_module.regular(self.path)
        try:
            st = os.fstat(fd)
            if st.st_uid != os.geteuid() or st.st_nlink != 1 or st.st_mode & 0o077:
                raise ReviewRequired('Private transfer database required')
        finally:
            os.close(fd)
        connection = sqlite3.connect(self.path.as_uri()+'?mode=rw', uri=True, timeout=0)
        connection.row_factory = sqlite3.Row
        try:
            connection.execute('PRAGMA synchronous=FULL')
            connection.execute('PRAGMA foreign_keys=ON')
            yield connection
        finally:
            connection.close()

    def _current(self):
        self.observation._maintenance()
        fd = observer_module.regular(self.observation.root/'current.json')
        with os.fdopen(fd, 'rb') as stream:
            data = stream.read(65537)
        if len(data) > 65536:
            raise ReviewRequired('Oversized observation index')
        state = json.loads(data)
        if (state['version'] != 2 or state['pin'] != self.observation.pin
                or not re.fullmatch('[0-9a-f]{32}', state['generation'])
                or type(state['reference']['length']) is not int
                or not 0 < state['reference']['length'] <= 10000000):
            raise ReviewRequired('Observation identity or shape changed')
        return state

    def initialize(self):
        """Explicit enrollment before observations; never skip existing increments."""
        with observer_module.locked(self.observation.root/'observation.lock'):
            state = self._current()
            if state['head'] is not None or state['pending_count'] != 0:
                raise ReviewRequired('Enroll before the first increment; retain existing queue')
            fd = os.open(self.path, os.O_CREAT|os.O_EXCL|os.O_WRONLY|os.O_NOFOLLOW, 0o600)
            os.close(fd)
            with self._connection() as connection:
                with connection:
                    connection.execute('BEGIN IMMEDIATE')
                    connection.execute('CREATE TABLE transfer_meta (singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL, identity TEXT NOT NULL, pin TEXT NOT NULL, generation TEXT NOT NULL, head TEXT NOT NULL)')
                    connection.execute('CREATE TABLE transfer_batches (batch_id TEXT PRIMARY KEY, generation TEXT NOT NULL UNIQUE)')
                    connection.execute('CREATE TABLE transfer_applied (serial INTEGER PRIMARY KEY, revision INTEGER NOT NULL)')
                    connection.execute('CREATE TABLE transfer_totals (serial INTEGER PRIMARY KEY, total INTEGER NOT NULL)')
                    connection.execute('CREATE TABLE transfer_requests (request_id TEXT PRIMARY KEY, batch_id TEXT NOT NULL, serial INTEGER NOT NULL, body TEXT NOT NULL, UNIQUE(batch_id,serial))')
                    connection.execute('INSERT INTO transfer_meta VALUES (1,1,?,?,?,?)',
                                       (canonical(self.sharing), canonical(self.observation.pin),
                                        state['generation'], canonical(None)))
            self.observation._sync()

    def _meta(self, connection):
        meta = connection.execute('SELECT * FROM transfer_meta WHERE singleton=1').fetchone()
        if (meta is None or meta['version'] != 1 or meta['identity'] != canonical(self.sharing)
                or meta['pin'] != canonical(self.observation.pin)):
            raise ReviewRequired('Transfer participant, dictionary or connection changed')
        return meta

    def _batch(self, ref, expected_generation, count):
        if (not isinstance(ref, dict) or set(ref) != {'file', 'length', 'sha256'}
                or type(ref['length']) is not int or not 0 < ref['length'] <= 1048576):
            raise ReviewRequired('Invalid batch reference')
        batch = json.loads(self.observation._read(ref))
        self.batches_read += 1
        members = {'id', 'dictionary_version', 'from_generation', 'to_generation', 'previous', 'rows'}
        control = isinstance(batch, dict) and batch.get('kind') in ('received-apply', 'received-standard-rebase')
        if control:
            members.update(('kind', 'receipt'))
        if (not isinstance(batch, dict) or set(batch) != members
                or batch['dictionary_version'] != self.sharing['dictionary_version']
                or batch['to_generation'] != expected_generation
                or not re.fullmatch('[0-9a-f]{32}', batch['from_generation'])
                or not isinstance(batch['rows'], list)
                or (len(batch['rows']) != 0 if control else not 0 < len(batch['rows']) <= 4096)):
            raise ReviewRequired('Batch identity, link or shape differs')
        if control:
            ref = batch['receipt']
            if not isinstance(ref, dict) or set(ref) != {'file', 'length', 'sha256'} or type(ref['length']) is not int or not 0 < ref['length'] <= 131072:
                raise ReviewRequired('Bounded application receipt required')
            proof = json.loads(self.observation._read(ref))
            if batch['kind'] == 'received-standard-rebase':
                standard = load('standard_receipt', 'fixed-frequency-standard-receipt.py')
                try:
                    standard.validate(proof, self.sharing, count)
                except (ValueError, TypeError, KeyError) as error:
                    raise ReviewRequired('Invalid standard rebase record') from error
                # 実行成功とは解釈しない。観測基準/revisionだけを進め、学習要求を作らない。
                batch['_application_receipt'] = proof
                identifier(batch['id'])
                return batch
            if not isinstance(proof, dict) or set(proof) != {
                'transaction_id', 'sharing', 'dictionary', 'dictionary_version', 'serial', 'before_encoded',
                'expected_encoded', 'revision', 'acknowledgement', 'saved_reference'
            }:
                raise ReviewRequired('Received-value receipt required')
            identifier(proof['transaction_id']); integer(proof['revision'])
            for field in ('serial', 'before_encoded', 'expected_encoded'):
                integer(proof[field])
            ack = proof['acknowledgement']
            saved = proof['saved_reference']
            if (not isinstance(saved, dict) or set(saved) != {'file', 'length', 'sha256'}
                    or saved['length'] != count or not isinstance(saved['file'], str)
                    or Path(saved['file']).name != saved['file']
                    or not isinstance(saved['sha256'], str) or not re.fullmatch('[0-9a-f]{64}', saved['sha256'])):
                raise ReviewRequired('Saved receipt reference differs')
            if (proof['sharing'] != self.sharing or proof['dictionary'] != self.sharing['dictionary']
                    or proof['dictionary_version'] != self.sharing['dictionary_version']
                    or not 0 <= proof['serial'] < count
                    or not 0 <= proof['before_encoded'] <= proof['expected_encoded'] <= 126
                    or not isinstance(ack, dict) or set(ack) != {'status', 'encoded', 'ima'}
                    or ack['status'] != 'applied' or type(ack['encoded']) is not int
                    or ack['encoded'] != proof['expected_encoded']
                    or type(ack['ima']) is not int or ack['ima'] not in (0, 1)):
                raise ReviewRequired('Received-value acknowledgement differs')
            batch['_application_receipt'] = proof
        identifier(batch['id'])
        seen = set()
        for row in batch['rows']:
            if not isinstance(row, list) or len(row) != 4 or any(type(v) is not int for v in row):
                raise ReviewRequired('Invalid sparse frequency row')
            serial, before, after, delta = row
            if (not 0 <= serial < count or serial in seen or not 0 <= before < after <= 126
                    or expand(after)-expand(before) != delta or delta <= 0):
                raise ReviewRequired('Invalid serial, observable value or delta')
            seen.add(serial)
        return batch

    def consume(self, checkpoint=lambda _: None):
        """Atomically retain cumulative totals, stable request IDs and queue position.

        Old files remain immutable. No receipt is interpreted as a dictionary write.
        The immutable linked queue is bounded by the observation prototype (1024).
        """
        with observer_module.locked(self.observation.root/'observation.lock'):
            state = self._current()
            with self._connection() as connection:
                with connection:
                    connection.execute('BEGIN IMMEDIATE')
                    meta = self._meta(connection)
                    cursor = json.loads(meta['head'])
                    ref = state['head']
                    generation = state['generation']
                    batches = []
                    seen = set()
                    row_count = 0
                    while ref != cursor:
                        if ref is None or len(batches) >= 1024:
                            raise ReviewRequired('Queue cursor is missing or history exceeds bound')
                        batch = self._batch(ref, generation, state['reference']['length'])
                        if batch['id'] in seen:
                            raise ReviewRequired('Repeated batch ID')
                        seen.add(batch['id'])
                        row_count += len(batch['rows'])
                        if row_count > 4096:
                            raise ReviewRequired('Sparse handoff row bound exceeded; retain queue for paged consumption')
                        batches.append(batch)
                        generation = batch['from_generation']
                        ref = batch['previous']
                    if generation != meta['generation']:
                        raise ReviewRequired('Observation queue rolled back or forked')
                    requests = 0
                    for batch in reversed(batches):
                        if '_application_receipt' in batch:
                            proof = batch['_application_receipt']
                            old = connection.execute('SELECT revision FROM transfer_applied WHERE serial=?', (proof['serial'],)).fetchone()
                            if old and proof['revision'] < old['revision']:
                                raise ReviewRequired('Received application revision went backwards')
                            satisfied = ('standard_rebase_version' not in proof
                                         or proof['settled_encoded'] >= proof['expected_encoded'])
                            if satisfied:
                                connection.execute('INSERT INTO transfer_applied VALUES (?,?) ON CONFLICT(serial) DO UPDATE SET revision=excluded.revision',
                                                   (proof['serial'], proof['revision']))
                            # 標準APIで未実行だった可能性を残す。不足時はinboxを完了扱いにしない。
                        connection.execute('INSERT INTO transfer_batches VALUES (?,?)', (batch['id'], batch['to_generation']))
                        for serial, _, _, delta in batch['rows']:
                            previous = connection.execute('SELECT total FROM transfer_totals WHERE serial=?', (serial,)).fetchone()
                            total = integer((previous['total'] if previous else 0)+delta)
                            body = dict(fixed_frequency_version=1, kind='contribution',
                                        request_id=str(uuid.uuid4()), epoch_id=self.sharing['epoch_id'],
                                        participant_id=self.sharing['participant_id'], source=self.sharing['source'],
                                        word=dict(dictionary=self.sharing['dictionary'],
                                                  dictionary_version=self.sharing['dictionary_version'], serial=serial),
                                        contribution_total=total)
                            connection.execute('INSERT INTO transfer_totals VALUES (?,?) ON CONFLICT(serial) DO UPDATE SET total=excluded.total', (serial, total))
                            connection.execute('INSERT INTO transfer_requests VALUES (?,?,?,?)',
                                               (body['request_id'], batch['id'], serial, canonical(body)))
                            requests += 1
                            checkpoint('request-staged')
                    checkpoint('totals-staged')
                    if batches:
                        connection.execute('UPDATE transfer_meta SET generation=?,head=? WHERE singleton=1',
                                           (state['generation'], canonical(state['head'])))
                    checkpoint('cursor-staged')
                checkpoint('committed')
                return {'batches': len(batches), 'requests': requests}

    def request_count(self):
        """Lifetime report only. Never materialize or truncate the request log."""
        with observer_module.locked(self.observation.root/'observation.lock'):
            with self._connection() as connection:
                self._meta(connection)
                try:
                    return connection.execute('SELECT COUNT(*) FROM transfer_requests').fetchone()[0]
                except sqlite3.OperationalError as exc:
                    # Only the optional aggregate may be skipped, never identity checks.
                    if getattr(exc, 'sqlite_errorcode', 0) & 255 in (5, 6):  # BUSY, LOCKED
                        return None
                    raise

    def requests(self):
        """Bounded test/export view; network delivery and acknowledgements are later."""
        with observer_module.locked(self.observation.root/'observation.lock'):
            with self._connection() as connection:
                self._meta(connection)
                rows = connection.execute('SELECT body FROM transfer_requests ORDER BY rowid LIMIT 4097').fetchall()
                if len(rows) > 4096:
                    raise ReviewRequired('Use a paged request reader before larger rollout')
                result = []
                for row in rows:
                    result.append(json.loads(row['body']))
                return result
