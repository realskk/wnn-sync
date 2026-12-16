# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""既存udの収集JSONを比較するだけの計画ツール。DB/RPC/HTTPは呼ばない。"""
import argparse
from copy import deepcopy
from collections import defaultdict
import datetime
import json
from pathlib import Path
import uuid
from wnn_change_log import validate_word, validate_change
from wnn_frequency_model import expand

NORMAL = {expand(n) for n in range(127)}

def word_key(word):
    validate_word(word)
    return tuple(word[k] for k in ('dictionary', 'reading', 'surface', 'part_of_speech'))

def load_collection(path):
    path = Path(path)
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 16 * 1024 * 1024:
        raise ValueError('collection must be a local regular file <=16 MiB')
    def unique(pairs):
        result = {}
        for k, v in pairs:
            if k in result:
                raise ValueError('duplicate JSON key')
            result[k] = v
        return result
    return validate_collection(json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=unique))

def validate_collection(value):
    if (not isinstance(value, dict) or type(value.get('collection_version')) is not int
            or value.get('collection_version') != 1):
        raise ValueError('unknown collection version')
    if value.get('reading_source') not in ('dictionary-search-verified', 'progress-unique-orientation'):
        raise ValueError('word-info reading orientation must be explicitly verified')
    if value.get('purpose') != 'review-only-not-an-enrollment' or value.get('no_sync_state_changes') is not True:
        raise ValueError('not a completed read-only collection')
    source = value.get('source')
    if not isinstance(source, str) or not source or source != value.get('host'):
        raise ValueError('source/host mismatch')
    uuid.UUID(value['collection_id'])
    if value.get('storage') not in ('internal', 'external'):
        raise ValueError('unknown frequency storage')
    for name in ('started_at', 'finished_at'):
        if datetime.datetime.fromisoformat(value[name]).tzinfo is None:
            raise ValueError('timestamp must include timezone')
    identity = value['identity']
    if identity.get('source') != source or identity.get('local_target') != value['target']:
        raise ValueError('collection identity mismatch')
    if not identity.get('server_url') or not identity.get('auth_user'):
        raise ValueError('missing endpoint or account')
    progress = value['progress']
    if progress.get('identity') != identity or progress.get('progress_version') != 1:
        raise ValueError('vocabulary identity mismatch')
    if type(progress.get('applied_sequence')) is not int or progress['applied_sequence'] < 0:
        raise ValueError('invalid vocabulary position')
    if progress.get('pending') is not None:
        raise ValueError('pending vocabulary operation')
    if type(value.get('outbox_clear')) is not bool:
        raise ValueError('unknown outbox status')
    if not isinstance(value.get('rows'), list) or len(value['rows']) > 10000:
        raise ValueError('invalid observation list')
    seen = set()
    for row in value['rows']:
        word_key(row['word'])
        if type(row['entry_id']) is not int or row['entry_id'] < 0 or row['entry_id'] in seen:
            raise ValueError('invalid or duplicate local serial')
        seen.add(row['entry_id'])
        if type(row['frequency']) is not int or row['frequency'] not in NORMAL | {-1}:
            raise ValueError('noncanonical frequency')
        if type(row['now']) is not int or row['now'] not in (0, 1):
            raise ValueError('invalid NOW bit')
    keys = set()
    for change in progress['words']:
        validate_change(change)
        key = word_key(change['word'])
        if key in keys:
            raise ValueError('duplicate vocabulary word')
        keys.add(key)
    return value

def recover_word_info_collection(value):
    """Explicitly recover the first collector's missing orientation check.
    Original input is never modified. Each raw or reversed reading must match
    exactly one existing add in its own captured vocabulary progress. Ambiguous
    or unknown words stop the entire recovery. No dictionary is contacted.
    """
    if value.get('collection_version') != 1 or 'reading_source' in value:
        raise ValueError('only the original unverified collector format can be recovered')
    result = deepcopy(value)
    operations = {word_key(c['word']): c for c in value['progress']['words']}
    if len(operations) != len(value['progress']['words']):
        raise ValueError('ambiguous captured vocabulary')
    corrected = 0
    for row in result['rows']:
        raw = row['word']['reading']
        matches = []
        for reading in sorted({raw, raw[::-1]}):
            word = dict(row['word'], reading=reading)
            change = operations.get(word_key(word))
            if change is not None and change['operation'] == 'add':
                matches.append(reading)
        if len(matches) != 1:
            raise ValueError('cannot uniquely prove the original reading against captured vocabulary')
        row['word']['reading'] = matches[0]
        corrected += matches[0] != raw
    result['collection_id'] = str(uuid.uuid4())
    result['reading_source'] = 'progress-unique-orientation'
    result['recovery'] = dict(source_collection_id=value['collection_id'],
                              method='unique-forward-or-reverse-key-matches-captured-add',
                              corrected_readings=corrected)
    return validate_collection(result)

def build_plan(collections, expected_sources):
    """部分収集でも保留理由を示す。最大値は全条件一致の語だけ候補とする。"""
    if not expected_sources or len(set(expected_sources)) != len(expected_sources):
        raise ValueError('expected sources must be unique and nonempty')
    values = [validate_collection(c) for c in collections]
    by_source = {c['source']: c for c in values}
    if len(by_source) != len(values):
        raise ValueError('choose exactly one collection per source; never pick newest implicitly')
    if set(by_source) - set(expected_sources):
        raise ValueError('unexpected source')
    global_reasons = []
    if set(expected_sources) - set(by_source):
        global_reasons.append('missing_sources')
    if len({(c['identity']['server_url'], c['identity']['auth_user']) for c in values}) > 1:
        global_reasons.append('endpoint_or_account_mismatch')
    if len({c['progress']['applied_sequence'] for c in values}) > 1:
        global_reasons.append('vocabulary_position_mismatch')
    if any(not c['outbox_clear'] for c in values):
        global_reasons.append('unresolved_outbox')
    maps, operations, keys = {}, {}, set()
    for c in values:
        rows = defaultdict(list)
        for row in c['rows']:
            key = word_key(row['word']); rows[key].append(row); keys.add(key)
        maps[c['source']] = rows
        operations[c['source']] = {word_key(ch['word']): ch for ch in c['progress']['words']}
    records = []
    for key in sorted(keys):
        reasons = list(global_reasons)
        observations, op_ids = [], set()
        for source in expected_sources:
            c = by_source.get(source)
            if c is None:
                continue
            rows = maps[source].get(key, [])
            if not rows:
                reasons.append('missing_word:' + source)
            elif len(rows) != 1:
                reasons.append('duplicate_word:' + source)
            if c['storage'] != 'internal':
                reasons.append('external_frequency:' + source)
            for row in rows:
                observations.append(dict(source=source, collection_id=c['collection_id'],
                                         entry_id=row['entry_id'], initial_frequency=row['frequency'], now=row['now']))
                if row['frequency'] == -1:
                    reasons.append('disabled:' + source)
            change = operations[source].get(key)
            if not change or change['operation'] != 'add':
                reasons.append('vocabulary_not_added:' + source)
            else:
                op_ids.add(change['operation_id'])
        if len(op_ids) > 1:
            reasons.append('vocabulary_operation_mismatch')
        reasons = sorted(set(reasons))
        records.append(dict(word=dict(zip(('dictionary', 'reading', 'surface', 'part_of_speech'), key)),
                            status='hold' if reasons else 'candidate', reasons=reasons,
                            initial_common_frequency=None if reasons else max(r['initial_frequency'] for r in observations),
                            vocabulary_add_operation_id=next(iter(op_ids)) if len(op_ids) == 1 else None,
                            observations=observations))
    return dict(plan_version=1, review_only=True, expected_sources=list(expected_sources),
                missing_sources=sorted(set(expected_sources)-set(by_source)), reasons=global_reasons,
                inputs=[dict(source=c['source'], collection_id=c['collection_id'],
                             position=c['progress']['applied_sequence'], finished_at=c['finished_at']) for c in values],
                candidates=sum(r['status']=='candidate' for r in records),
                held=sum(r['status']=='hold' for r in records), words=records)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--expect-source', action='append', required=True)
    parser.add_argument('collections', nargs='+')
    args = parser.parse_args()
    # stdout only: no DB mutation or file overwrite path exists.
    print(json.dumps(build_plan([load_collection(p) for p in args.collections], args.expect_source),
                     ensure_ascii=False, indent=2))

if __name__ == '__main__':
    main()
