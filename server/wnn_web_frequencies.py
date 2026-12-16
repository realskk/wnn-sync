# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""mariの保存済み頻度の私有スナップショット。RPC・学習・保存は行わない。"""
from contextlib import closing
from pathlib import Path
import sqlite3


def expanded(value):
    value &= 127
    if value == 127:
        return None
    c = value >> 2
    return value if value <= 4 else (value-(c << 1))*(c+1)+(c >> 1)


class Frequencies:
    def __init__(self, path, catalog_id):
        self.path = Path(path).resolve(strict=True)
        with closing(self.connect()) as db:
            info = dict(db.execute('SELECT key,value FROM metadata'))
        if info.get('catalog_id') != catalog_id or info.get('schema_version') != '1':
            raise ValueError('頻度スナップショットと検索索引が異なります')

    def connect(self):
        db = sqlite3.connect(self.path.as_uri()+'?mode=ro', uri=True)
        db.row_factory = sqlite3.Row
        db.execute('PRAGMA query_only=ON')
        return db

    def dictionaries(self):
        with closing(self.connect()) as db:
            return [dict(row) for row in db.execute(
                'SELECT dictionary,family,words AS count,captured_at FROM dictionaries ORDER BY position')]

    def annotate(self, rows):
        result = []
        with closing(self.connect()) as db:
            for original in rows:
                row = dict(original)
                row.update(frequency=None, frequency_at=None)
                found = db.execute(
                    'SELECT substr(internal,?+1,1) AS i,substr(external,?+1,1) AS e,captured_at '
                    'FROM dictionaries WHERE dictionary=? AND dictionary_version=? AND ?>=0 AND ?<words',
                    (row['serial'], row['serial'], row['dictionary'], row['dictionary_version'], row['serial'], row['serial'])).fetchone()
                if found and len(found['i']) == len(found['e']) == 1:
                    a,b = expanded(found['i'][0]),expanded(found['e'][0])
                    row.update(frequency=a+b if a is not None and b is not None else '使用禁止',
                               frequency_at=found['captured_at'])
                result.append(row)
        return result
