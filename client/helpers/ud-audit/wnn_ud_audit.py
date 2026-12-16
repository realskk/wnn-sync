# SPDX-License-Identifier: GPL-2.0-or-later
"""Read-only ud classification. No IO, network, registration or enrollment.

The integration must provide validated same-target records and a completed
history observation. A complete local scan alone is never a freshness proof.
"""
from collections import Counter

FIELDS = ('dictionary', 'reading', 'surface', 'part_of_speech')
MAX_ROWS = 10000


def word_key(word):
    if not isinstance(word, dict) or set(word) != set(FIELDS):
        raise ValueError('Exact four-field word required')
    if word['dictionary'] != 'ud':
        raise ValueError('Only ud is audited')
    for value in word.values():
        if not isinstance(value, str) or not value or len(value) > 255 or '\0' in value:
            raise ValueError('Bounded nonempty word fields required')
    return tuple(word[name] for name in FIELDS)


def _sequence(value):
    if type(value) is not int or not 0 <= value <= 9223372036854775807:
        raise ValueError('Invalid history sequence')
    return value


def classify(snapshot, *, identity, history_identity, latest_operations,
             pending_words, enrolled_words, applied_sequence,
             observed_latest_sequence, history_complete, history_observed_at,
             enrollment_known=True):
    """Classify a complete observation without authorizing any mutation.

LATEST_OPERATIONS must be the effective operations from validated progress,
not merely the final received page or operations sorted by receipt sequence.
PENDING_WORDS includes matching outbox, accepted-but-unapplied and pending
receive operations. Integration errors invalidate the whole result.
"""
    if not isinstance(identity, dict) or not identity or identity != history_identity:
        raise ValueError('Matching target identities required')
    if not isinstance(snapshot, dict) or snapshot.get('version') != 1 or snapshot.get('complete') is not True:
        raise ValueError('Complete local snapshot required')
    if snapshot.get('dictionary_path') != identity.get('dictionary_path'):
        raise ValueError('Snapshot dictionary differs')
    rows = snapshot.get('rows')
    if not isinstance(rows, list) or len(rows) > MAX_ROWS:
        raise ValueError('Bounded local rows required')
    if not isinstance(latest_operations, list) or len(latest_operations) > MAX_ROWS:
        raise ValueError('Bounded effective operations required')
    _sequence(applied_sequence)
    if observed_latest_sequence is not None:
        _sequence(observed_latest_sequence)
        if applied_sequence > observed_latest_sequence:
            raise ValueError('History position ahead of server observation')
    if type(history_complete) is not bool:
        raise ValueError('Explicit history completeness required')
    if type(enrollment_known) is not bool:
        raise ValueError('Explicit enrollment completeness required')
    if history_observed_at is not None and (type(history_observed_at) not in (int, float) or
                                            not 0 < history_observed_at < float('inf')):
        raise ValueError('Invalid history observation time')
    verified = (history_complete and observed_latest_sequence == applied_sequence
                and history_observed_at is not None)
    operations = {}
    for change in latest_operations:
        key = word_key(change.get('word'))
        if key in operations or change.get('operation') not in ('add', 'delete'):
            raise ValueError('Unique effective add/delete operations required')
        operations[key] = change['operation']

    def keys(words):
        if not isinstance(words, list) or len(words) > MAX_ROWS:
            raise ValueError('Bounded context words required')
        return {word_key(word) for word in words}

    pending, enrolled = keys(pending_words), keys(enrolled_words)
    local, serials = [], set()
    for row in rows:
        key = word_key(row.get('word'))
        serial = row.get('serial')
        if type(serial) is not int or not 0 <= serial < 100000 or serial in serials:
            raise ValueError('Invalid or duplicate local serial')
        if type(row.get('frequency')) is not int or row['frequency'] < -1 or row['frequency'] > 2147483647:
            raise ValueError('Invalid frequency observation')
        if type(row.get('ima')) is not int or row['ima'] not in (0, 1):
            raise ValueError('Invalid now bit')
        serials.add(serial)
        local.append((key, row))
    counts = Counter(key for key, _ in local)
    result = []
    for key, row in local:
        operation = operations.get(key)
        if counts[key] > 1:
            status = 'duplicate-local'
        elif key in pending:
            status = 'operation-pending'
        elif not verified:
            status = 'shared-state-unverified'
        elif operation == 'delete':
            status = 'deleted-conflict'
        elif operation == 'add':
            status = ('shared-frequency-unverified' if not enrollment_known else
                      ('shared' if key in enrolled else 'shared-frequency-not-enrolled'))
        elif key in enrolled:
            status = 'inconsistent-enrollment'
        elif row['frequency'] == -1:
            status = 'disabled-local'
        else:
            status = 'unshared-candidate'
        result.append(dict(word=dict(zip(FIELDS, key)), serial=row['serial'],
                           frequency=row['frequency'], ima=row['ima'], status=status))
    return dict(version=1, shared_state_verified=verified,
                history_observed_at=history_observed_at,
                applied_sequence=applied_sequence,
                observed_latest_sequence=observed_latest_sequence,
                counts=dict(Counter(row['status'] for row in result)), rows=result)
