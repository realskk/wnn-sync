# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""固定頻度の初期台帳を別途準備する。Web要求からは呼び出さない。"""
import hashlib
import json
import os
from pathlib import Path
import stat
import uuid

from wnn_change_log import unique_object
from wnn_fixed_frequency_store import Ledger, identifier, text, word

MAX_BYTES = 10000000


def file_identity(st):
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def read_file(path, limit):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        before = os.fstat(stream.fileno())
        if (not stat.S_ISREG(before.st_mode) or before.st_nlink != 1
                or before.st_uid != os.geteuid() or before.st_mode & 0o077):
            raise ValueError('Owned private bootstrap file required')
        data = stream.read(limit + 1)
        after = os.fstat(stream.fileno())
    if len(data) > limit or file_identity(before) != file_identity(after) or file_identity(path.lstat()) != file_identity(after):
        raise ValueError('Bootstrap input changed or exceeds bound')
    return data


def digest(data):
    return hashlib.sha256(data).hexdigest()


def write_file(path, data):
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'wb') as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + '\n').encode()


def freeze(review_file, output, principal):
    """確認済み候補と各端末の基準を、相対パスの配布用コピーへ固定する。"""
    review_file = Path(review_file).absolute()
    raw_review = read_file(review_file, 1048576)
    review = json.loads(raw_review, object_pairs_hook=unique_object)
    if (review.get('status') != 'review-ready' or review.get('review_only') is not True
            or review.get('adopted') is not False or review.get('policy') != 'maximum-observed-v1'
            or review.get('dictionaries') != 26 or len(review.get('plans', [])) != 26):
        raise ValueError('Reviewed 26-dictionary candidate required')
    principal = text(principal)
    sources = review['sources']
    if set(sources) != {'mari.bpsinc.jp', 'DESKTOP-D6GDOJD', 'skk-X13'}:
        raise ValueError('Known three capture sources required')
    record = dict(version=1, policy='maximum-observed-v1', principal=principal,
                  epoch_id=str(uuid.uuid4()), review_sha256=digest(raw_review),
                  participants={}, dictionaries=[])
    for source, capture in sources.items():
        record['participants'][source] = dict(participant_id=str(uuid.uuid4()),
                                             capture_id=identifier(capture['capture_id']))
    output = Path(output).absolute()
    # 出力は新規のみ。失敗時のコピーを残し、既存の台帳は変更しない。
    output.mkdir(mode=0o700)
    (output/'base').mkdir(mode=0o700)
    (output/'origins').mkdir(mode=0o700)
    for source in sources:
        (output/'origins'/source).mkdir(mode=0o700)
    names = set()
    for plan in review['plans']:
        name = plan['dictionary']
        version = plan['dictionary_version']
        word(dict(dictionary=name, dictionary_version=version, serial=0))
        if name in names or set(plan['captures']) != set(sources):
            raise ValueError('Duplicate dictionary or missing source')
        names.add(name)
        count = plan['count']
        if type(count) is not int or not 1 <= count <= MAX_BYTES:
            raise ValueError('Bounded dictionary count required')
        data = read_file(Path(plan['path']), MAX_BYTES)
        if len(data) != count or digest(data) != plan['sha256'] or data.translate(None, bytes(range(127))):
            raise ValueError('Candidate array differs')
        maximum = bytearray(count)
        row = dict(dictionary=name, dictionary_version=version, count=count,
                   base_file='base/'+name+'.bin', sha256=digest(data), captures={})
        for source, capture in plan['captures'].items():
            values = read_file(Path(capture['path']), MAX_BYTES)
            if (capture['dictionary_version'] != version or capture['count'] != count
                    or len(values) != count or digest(values) != capture['sha256']
                    or values.translate(None, bytes(range(127)))):
                raise ValueError('Captured reference differs')
            # 導入準備時だけの全語検証。定期巡回では実行しない。
            for index, value in enumerate(values):
                if maximum[index] < value:
                    maximum[index] = value
            relative = 'origins/'+source+'/'+name+'.bin'
            write_file(output/relative, values)
            row['captures'][source] = dict(file=relative, sha256=digest(values))
        if maximum != data:
            raise ValueError('Candidate is not the three-source maximum')
        write_file(output/row['base_file'], data)
        record['dictionaries'].append(row)
    write_file(output/'bootstrap.json', json_bytes(record))
    for directory in (output/'base', *sorted((output/'origins').iterdir()), output/'origins', output):
        sync_directory(directory)
    return record


def load(bundle):
    bundle = Path(bundle).absolute()
    if bundle.is_symlink() or not bundle.is_dir() or bundle.stat().st_mode & 0o077:
        raise ValueError('Private bootstrap directory required')
    record = json.loads(read_file(bundle/'bootstrap.json', 1048576), object_pairs_hook=unique_object)
    if (record.get('version') != 1 or type(record['version']) is not int
            or record.get('policy') != 'maximum-observed-v1' or len(record.get('dictionaries', [])) != 26):
        raise ValueError('Fixed bootstrap schema differs')
    identifier(record['epoch_id'])
    text(record['principal'])
    sources = record['participants']
    if set(sources) != {'mari.bpsinc.jp', 'DESKTOP-D6GDOJD', 'skk-X13'}:
        raise ValueError('Known participants required')
    ids = set()
    for source, participant in sources.items():
        identifier(participant['capture_id'])
        identifier(participant['participant_id'])
        if participant['participant_id'] in ids:
            raise ValueError('Distinct participants required')
        ids.add(participant['participant_id'])
    names = set()
    for row in record['dictionaries']:
        name = row['dictionary']
        word(dict(dictionary=name, dictionary_version=row['dictionary_version'], serial=0))
        if name in names or row['base_file'] != 'base/'+name+'.bin' or type(row['count']) is not int:
            raise ValueError('Fixed catalog differs')
        names.add(name)
        if not 1 <= row['count'] <= MAX_BYTES:
            raise ValueError('Bounded count required')
        base = bundle/row['base_file']
        if base.parent.is_symlink():
            raise ValueError('Local base directory required')
        data = read_file(base, MAX_BYTES)
        if len(data) != row['count'] or digest(data) != row['sha256'] or data.translate(None, bytes(range(127))):
            raise ValueError('Frozen candidate differs')
    return record


def initialize(bundle, destination, checkpoint=lambda _: None):
    """新しい台帳を完成してから公開する。再実行でも要求・累積は初期化しない。"""
    bundle = Path(bundle).absolute()
    record = load(bundle)
    destination = Path(destination).absolute()
    parent = destination.parent
    if parent.is_symlink() or not parent.is_dir() or destination.is_symlink():
        raise ValueError('Local destination parent required')
    bootstrap_raw = read_file(bundle/'bootstrap.json', 1048576)
    if json.loads(bootstrap_raw, object_pairs_hook=unique_object) != record:
        raise ValueError('Bootstrap changed during initialization')
    bootstrap_sha = digest(bootstrap_raw)
    identity = dict(version=1, bootstrap_sha256=bootstrap_sha, epoch_id=record['epoch_id'])
    if destination.exists():
        ledger = Ledger(destination)
        current = json.loads(read_file(destination/'bootstrap-identity.json', 4096))
        if current != identity:
            raise ValueError('Existing fixed ledger has a different bootstrap')
        verify(ledger, record)
        return dict(status='retained', epoch_id=record['epoch_id'], dictionaries=26)
    stage = parent/('.'+destination.name+'.stage-'+uuid.uuid4().hex)
    stage.mkdir(mode=0o700)
    ledger = Ledger(stage)
    ledger.initialize(record['principal'], record['epoch_id'])
    for source, participant in record['participants'].items():
        ledger.register(record['principal'], participant['participant_id'], source)
    for row in record['dictionaries']:
        provenance = dict(reviewed=True, policy=record['policy'], bootstrap_sha256=bootstrap_sha,
                          captures=row['captures'], participants=record['participants'])
        candidate = read_file(bundle/row['base_file'], MAX_BYTES)
        if digest(candidate) != row['sha256'] or len(candidate) != row['count']:
            raise ValueError('Candidate changed during initialization')
        ledger.enroll(record['principal'], row['dictionary'], row['dictionary_version'], candidate, provenance)
    verify(ledger, record)
    write_file(stage/'bootstrap-identity.json', json_bytes(identity))
    sync_directory(stage)
    checkpoint('before-publication')
    # 同時の管理実行を避ける。空のディレクトリでも上書きしない。
    lock = parent/('.'+destination.name+'.install.lock')
    fd = os.open(lock, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    try:
        if destination.exists() or destination.is_symlink():
            raise ValueError('Destination appeared before publication')
        os.rename(stage, destination)
        sync_directory(parent)
        checkpoint('after-publication')
    finally:
        os.close(fd)
        lock.unlink()
        sync_directory(parent)
    return dict(status='prepared-inactive', epoch_id=record['epoch_id'], dictionaries=26)


def verify(ledger, record):
    with ledger.connection() as connection:
        if ledger._config(connection, record['principal'])['epoch'] != record['epoch_id']:
            raise ValueError('Fixed epoch differs')
        participants = dict(connection.execute('SELECT source,id FROM participants'))
        expected = {}
        for source, participant in record['participants'].items():
            expected[source] = participant['participant_id']
        if participants != expected:
            raise ValueError('Fixed participants differ')
        rows = list(connection.execute('SELECT name,version,count,base_sha256 FROM dictionaries WHERE active=1'))
        expected = []
        for row in record['dictionaries']:
            expected.append((row['dictionary'], row['dictionary_version'], row['count'], row['sha256']))
            ledger._snapshot(connection, record['principal'], dict(dictionary=row['dictionary'],
                              dictionary_version=row['dictionary_version'], serial=row['count']-1))
        actual = []
        for row in rows:
            actual.append(tuple(row))
        if sorted(actual) != sorted(expected):
            raise ValueError('Fixed dictionary inventory differs')
