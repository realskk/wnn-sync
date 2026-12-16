# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private standard-API rebase records, explicitly NOT write acknowledgements."""
from pathlib import Path
import re
import uuid
from wnn_frequency_store import identifier, integer


def writer(transaction_id):
    identifier(transaction_id)
    return dict(host='wnnsync', tag='w' + uuid.UUID(transaction_id).hex[:28])


def validate(proof, sharing, count):
    if not isinstance(proof, dict) or set(proof) != {
        'standard_rebase_version', 'transaction_id', 'sharing', 'serial',
        'before_encoded', 'expected_encoded', 'settled_encoded', 'revision',
        'saved_reference', 'writer', 'outcome'
    }:
        raise ValueError('Explicit standard rebase record required')
    if (type(proof['standard_rebase_version']) is not int or proof['standard_rebase_version'] != 1
            or proof['sharing'] != sharing or proof['outcome'] != 'observation-rebased'
            or proof['writer'] != writer(proof['transaction_id'])):
        raise ValueError('Standard rebase identity or outcome differs')
    for name in ('serial', 'before_encoded', 'expected_encoded', 'settled_encoded', 'revision'):
        integer(proof[name])
    if (type(count) is not int or not 0 < count <= 10000000
            or not 0 <= proof['serial'] < count
            or not 0 <= proof['before_encoded'] <= proof['expected_encoded'] <= 126
            or not proof['before_encoded'] <= proof['settled_encoded'] <= 126):
        raise ValueError('Standard rebase frequency or word bounds differ')
    saved=proof['saved_reference']
    if (not isinstance(saved, dict) or set(saved) != {'file', 'length', 'sha256'}
            or type(saved['length']) is not int or saved['length'] != count
            or not isinstance(saved['file'], str) or Path(saved['file']).name != saved['file']
            or not re.fullmatch(r'[0-9a-f]{32}\.saved\.bin', saved['file'])
            or not isinstance(saved['sha256'], str) or not re.fullmatch('[0-9a-f]{64}', saved['sha256'])):
        raise ValueError('Saved standard rebase reference differs')
    return proof
