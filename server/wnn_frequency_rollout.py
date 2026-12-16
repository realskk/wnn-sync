# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""既存udの段階導入計画と明示登録。読取準備とDB適用を分離する。"""
from copy import deepcopy
from pathlib import PurePosixPath
import uuid

from wnn_change_log import validate_word
from wnn_frequency_admin import validate_plan as validate_bootstrap, _backup
from wnn_frequency_initial import build_plan, validate_collection, word_key, NORMAL
from wnn_frequency_store import (
    FrequencyConflict, FrequencyNotReady, identifier, integer, canonical,
    _open, _write, _config, _lifecycle,
)


def _latest_add(connection, word):
    row = connection.execute(
        """SELECT operation_id, operation FROM changes
        WHERE dictionary=? AND reading=? AND surface=? AND part_of_speech=?
        ORDER BY occurred_at COLLATE BINARY DESC, operation_id COLLATE BINARY DESC LIMIT 1""",
        word_key(word),
    ).fetchone()
    if row is None or row['operation'] != 'add':
        raise FrequencyNotReady('rollout_word_not_added')
    return row['operation_id']


def _local_file(value):
    if (not isinstance(value, str) or not value.startswith('/') or ':' in value
            or '\x00' in value or '..' in PurePosixPath(value).parts):
        raise ValueError('explicit local absolute continuation path required')
    return value


def validate_rollout(plan):
    if (not isinstance(plan, dict) or set(plan) != {
            'rollout_version', 'rollout_id', 'epoch_id', 'principal', 'server_url',
            'expected_sequence', 'hosts', 'words'} or type(plan['rollout_version']) is not int
            or plan['rollout_version'] != 1):
        raise ValueError('invalid rollout plan')
    identifier(plan['rollout_id']); identifier(plan['epoch_id']); integer(plan['expected_sequence'])
    bootstrap = validate_bootstrap(dict(bootstrap_version=1, epoch_id=plan['epoch_id'],
        principal=plan['principal'], participants=[dict(source=h['source'], participant_id=h['participant_id'])
                                                 for h in plan['hosts']]))
    if not isinstance(plan['server_url'], str) or not plan['server_url'].startswith('https://'):
        raise ValueError('HTTPS endpoint required')
    for host in plan['hosts']:
        if set(host) != {'source', 'participant_id', 'target', 'collection_id', 'state_file'}:
            raise ValueError('invalid host plan')
        identifier(host['collection_id']); _local_file(host['state_file'])
        target = host['target']
        if (not isinstance(target, dict) or set(target) != {
                'server_host', 'server_service', 'environment', 'dictionary_path'}
                or any(not isinstance(v, str) or not v for v in target.values())
                or not target['server_service'].isdigit()
                or not 1 <= int(target['server_service']) <= 65535):
            raise ValueError('invalid local target')
        _local_file(target['dictionary_path'])
    words = plan['words']
    if not isinstance(words, list) or not 1 <= len(words) <= 10000:
        raise ValueError('bounded nonempty word plan required')
    sources = {p['source'] for p in bootstrap['participants']}
    seen, generations = set(), set()
    entries = {s: set() for s in sources}
    for item in words:
        if set(item) != {'word', 'word_generation', 'initial_common_frequency', 'add_operation_id',
                         'boundary', 'mode', 'observations'}:
            raise ValueError('invalid enrollment item')
        validate_word(item['word']); key = word_key(item['word'])
        identifier(item['word_generation']); identifier(item['add_operation_id'])
        if item['boundary'] != 'initial': identifier(item['boundary'])
        if item['mode'] not in ('existing', 'new') or key in seen or item['word_generation'] in generations:
            raise ValueError('duplicate or invalid enrollment')
        seen.add(key); generations.add(item['word_generation'])
        if type(item['initial_common_frequency']) is not int or item['initial_common_frequency'] not in NORMAL:
            raise ValueError('invalid common initial frequency')
        observations = item['observations']
        if not isinstance(observations, list) or len(observations) != len(sources):
            raise ValueError('missing or duplicate observation')
        observed = set()
        for row in observations:
            if set(row) != {'source', 'collection_id', 'entry_id', 'initial_frequency', 'now'}:
                raise ValueError('invalid observation')
            source = row['source']
            if source not in sources or source in observed: raise ValueError('duplicate observation source')
            observed.add(source); identifier(row['collection_id']); integer(row['entry_id'])
            if row['collection_id'] != next(h['collection_id'] for h in plan['hosts'] if h['source'] == source):
                raise ValueError('observation collection mismatch')
            if type(row['initial_frequency']) is not int or row['initial_frequency'] not in NORMAL:
                raise ValueError('invalid local initial frequency')
            if type(row['now']) is not int or row['now'] not in (0, 1): raise ValueError('invalid NOW')
            if row['entry_id'] in entries[source]: raise ValueError('duplicate local entry ID')
            entries[source].add(row['entry_id'])
        if max(row['initial_frequency'] for row in observations) != item['initial_common_frequency']:
            raise ValueError('initial common value is not the captured maximum')
    return deepcopy(plan)


def build_rollout(path, comparison, collections, bootstrap, continuations):
    """明示した収集・比較・参加IDと読取専用DBから固定計画を作る。適用しない。"""
    bootstrap = validate_bootstrap(bootstrap)
    collections = [validate_collection(c) for c in collections]
    sources = comparison['expected_sources']
    if build_plan(collections, sources) != comparison or comparison['held'] or comparison['missing_sources']:
        raise ValueError('comparison is incomplete or differs from collected inputs')
    if {p['source'] for p in bootstrap['participants']} != set(sources) or set(continuations) != set(sources):
        raise ValueError('explicit participants and continuation paths must cover all sources')
    endpoints = {(c['identity']['server_url'], c['identity']['auth_user']) for c in collections}
    if len(endpoints) != 1 or next(iter(endpoints))[1] != bootstrap['principal']:
        raise ValueError('endpoint/principal mismatch')
    plan = dict(rollout_version=1, rollout_id=str(uuid.uuid4()), epoch_id=bootstrap['epoch_id'],
                principal=bootstrap['principal'], server_url=next(iter(endpoints))[0], hosts=[], words=[])
    for source in sources:
        collection = next(c for c in collections if c['source'] == source)
        participant = next(p for p in bootstrap['participants'] if p['source'] == source)
        plan['hosts'].append(dict(participant, target=deepcopy(collection['target']),
            collection_id=collection['collection_id'], state_file=continuations[source]))
    connection = _open(path)
    try:
        connection.execute('BEGIN')
        config = _config(connection, plan['principal'])
        if config['epoch_id'] != plan['epoch_id']: raise FrequencyConflict('rollout_epoch_mismatch')
        plan['expected_sequence'] = connection.execute('SELECT COALESCE(MAX(sequence),0) FROM changes').fetchone()[0]
        if plan['expected_sequence'] < max(c['progress']['applied_sequence'] for c in collections):
            raise FrequencyNotReady('rollout_history_behind_collection')
        for item in comparison['words']:
            word = item['word']; boundary, _ = _lifecycle(connection, word)
            if _latest_add(connection, word) != item['vocabulary_add_operation_id']:
                raise FrequencyNotReady('rollout_add_changed')
            old = connection.execute('SELECT * FROM frequency_words WHERE word_key=? AND boundary=?',
                                     (canonical(word), boundary)).fetchone()
            if old is not None and old['base'] != item['initial_common_frequency']:
                raise FrequencyConflict('rollout_existing_base_mismatch')
            plan['words'].append(dict(word=deepcopy(word), boundary=boundary,
                word_generation=old['generation'] if old is not None else str(uuid.uuid4()),
                initial_common_frequency=item['initial_common_frequency'],
                add_operation_id=item['vocabulary_add_operation_id'], mode='existing' if old is not None else 'new',
                observations=deepcopy(item['observations'])))
        plan = validate_rollout(plan)
        _check(connection, plan)
        return plan
    finally:
        connection.close()


def _check(connection, plan):
    config = _config(connection, plan['principal'])
    if config['epoch_id'] != plan['epoch_id']: raise FrequencyConflict('rollout_epoch_mismatch')
    sequence = connection.execute('SELECT COALESCE(MAX(sequence),0) FROM changes').fetchone()[0]
    if sequence != plan['expected_sequence']: raise FrequencyNotReady('rollout_sequence_changed')
    for host in plan['hosts']:
        row = connection.execute('SELECT * FROM frequency_participants WHERE participant_id=?',
                                 (host['participant_id'],)).fetchone()
        if row is None or (row['principal'], row['source']) != (plan['principal'], host['source']):
            raise FrequencyConflict('rollout_participant_mismatch')
    missing = []
    for item in plan['words']:
        word = item['word']; boundary, _ = _lifecycle(connection, word)
        if boundary != item['boundary'] or _latest_add(connection, word) != item['add_operation_id']:
            raise FrequencyNotReady('rollout_add_changed')
        old = connection.execute('SELECT * FROM frequency_words WHERE word_key=? AND boundary=?',
                                 (canonical(word), boundary)).fetchone()
        if old is None:
            if item['mode'] != 'new': raise FrequencyConflict('rollout_existing_generation_missing')
            if connection.execute('SELECT 1 FROM frequency_words WHERE generation=?',
                                  (item['word_generation'],)).fetchone():
                raise FrequencyConflict('rollout_generation_collision')
            missing.append(item)
        elif (old['generation'], old['base']) != (item['word_generation'], item['initial_common_frequency']):
            raise FrequencyConflict('rollout_existing_generation_mismatch')
    return missing


def inspect_rollout(path, plan):
    plan = validate_rollout(plan)
    connection = _open(path)
    try:
        connection.execute('BEGIN')
        missing = _check(connection, plan)
        return dict(rollout_id=plan['rollout_id'], missing=len(missing), total=len(plan['words']))
    finally:
        connection.close()


def apply_rollout(path, plan, backup_path, *, checkpoint=None):
    """明示適用。先に実辞書の照合・退避を行うこと。HTTP/RPCは呼ばない。
    初期登録だけを一つの取引で行い、既存の学習/受付は更新しない。同じ固定
    計画は再実行可能。既存台帳を推測して採用したり、新しい世代で置換しない。
    """
    plan = validate_rollout(plan)
    before = inspect_rollout(path, plan)
    if not before['missing']: return dict(before, added=0, backup_created=False)
    _backup(path, backup_path)
    connection = _write(path)
    try:
        with connection:
            connection.execute('BEGIN IMMEDIATE')
            missing = _check(connection, plan)
            for item in missing:
                connection.execute('INSERT INTO frequency_words VALUES (?,?,?,?,?,0)',
                    (item['word_generation'], canonical(item['word']), item['boundary'],
                     item['initial_common_frequency'], plan['expected_sequence']))
                if checkpoint: checkpoint(item)
        return dict(rollout_id=plan['rollout_id'], added=len(missing), missing=0,
                    total=len(plan['words']), backup_created=True)
    finally:
        connection.close()


def host_plan(plan, source):
    """同じ固定計画から各端末の開始値・番号・既存状態パスを取り出す。"""
    plan = validate_rollout(plan)
    host = next(h for h in plan['hosts'] if h['source'] == source)
    return dict(rollout_version=1, rollout_id=plan['rollout_id'], epoch_id=plan['epoch_id'],
        participant_id=host['participant_id'], source=source, target=host['target'],
        server_url=plan['server_url'], auth_user=plan['principal'],
        minimum_sequence=plan['expected_sequence'], state_file=host['state_file'],
        words=[dict(word=i['word'], word_generation=i['word_generation'],
                    common_initial=i['initial_common_frequency'], add_operation_id=i['add_operation_id'],
                    local_initial=next(r['initial_frequency'] for r in i['observations'] if r['source'] == source),
                    entry_id=next(r['entry_id'] for r in i['observations'] if r['source'] == source),
                    preserve=i['mode'] == 'existing') for i in plan['words']])


def load_rollout(path):
    """本人所有600の固定計画を、重複キーを拒否して読む。"""
    import os
    import stat
    import json
    from wnn_change_log import unique_object
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    with os.fdopen(fd, 'rb') as stream:
        attributes = os.fstat(stream.fileno())
        if (not stat.S_ISREG(attributes.st_mode) or attributes.st_nlink != 1
                or attributes.st_uid != os.geteuid() or stat.S_IMODE(attributes.st_mode) != 0o600
                or attributes.st_size > 8 * 1024 * 1024):
            raise ValueError('rollout plan must be a private regular file <=8 MiB')
        raw = stream.read(8 * 1024 * 1024 + 1)
    if len(raw) > 8 * 1024 * 1024: raise ValueError('rollout plan too large')
    return validate_rollout(json.loads(raw.decode('utf-8'), object_pairs_hook=unique_object))


def main(arguments=None):
    import argparse
    import json
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--db', required=True)
    parser.add_argument('--plan', required=True)
    parser.add_argument('--apply', action='store_true', help='明示適用。既定は読取照合だけ')
    parser.add_argument('--backup', help='--apply時の新規退避ファイル。既存退避を上書きしない')
    args = parser.parse_args(arguments)
    if args.apply and not args.backup: parser.error('--apply requires --backup')
    plan = load_rollout(args.plan)
    result = (apply_rollout(args.db, plan, args.backup) if args.apply else inspect_rollout(args.db, plan))
    print(json.dumps(result, ensure_ascii=False, sort_keys=True))
    return 0


if __name__ == '__main__':
    main()
