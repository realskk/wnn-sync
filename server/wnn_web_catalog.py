# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""保存済み辞書の検索専用索引。jserverや同期台帳には接続しない。"""
from contextlib import closing
from pathlib import Path
import sqlite3

PAGE_SIZE = 30


def connect(path):
    db = sqlite3.connect(Path(path).resolve().as_uri() + '?mode=ro', uri=True)
    db.row_factory = sqlite3.Row
    db.execute('PRAGMA query_only=ON')
    return db


def metadata(path):
    with closing(connect(path)) as db:
        info = dict(db.execute('SELECT key,value FROM metadata'))
    if info.get('schema_version') != '1' or not info.get('catalog_id'):
        raise ValueError('完成済みの検索索引が必要です')
    return info


def search(path, query, match='prefix', after=None):
    if match not in ('exact', 'prefix') or not query or len(query) > 100:
        raise ValueError('検索条件が不正です')
    params = []
    branches = []
    for field in ('reading', 'surface'):
        if match == 'exact':
            condition = field + '=?'
            params.append(query)
        else:
            # LIKEのワイルドカードを解釈せず、通常の索引で前方一致する。
            condition = field + '>=? AND ' + field + '<?'
            params.extend((query, query + chr(0x10ffff)))
        branches.append('SELECT reading,surface FROM entries WHERE ' + condition)
    sql = 'SELECT reading,surface FROM (' + ' UNION '.join(branches) + ')'
    if after is not None:
        sql += ' WHERE (reading,surface)>(?,?)'
        params.extend(after)
    sql += ' ORDER BY reading,surface LIMIT ?'
    params.append(PAGE_SIZE + 1)
    with closing(connect(path)) as db:
        keys = db.execute(sql, params).fetchall()
        more = len(keys) > PAGE_SIZE
        groups = []
        for key in keys[:PAGE_SIZE]:
            rows = db.execute('SELECT * FROM entries WHERE reading=? AND surface=? '
                              'ORDER BY family,dictionary,pos,serial', tuple(key)).fetchall()
            groups.append(dict(reading=key['reading'], surface=key['surface'], entries=rows))
    cursor = None
    if more:
        cursor = tuple(keys[PAGE_SIZE - 1])
    return groups, cursor


def selected(path, identifiers):
    if not identifiers or len(identifiers) > 100:
        raise ValueError('対象を1〜100件選んでください')
    ids = []
    for value in identifiers:
        if not value.isascii() or not value.isdecimal() or len(value) > 12:
            raise ValueError('対象が不正です')
        ids.append(int(value))
    if len(set(ids)) != len(ids):
        raise ValueError('対象が重複しています')
    marks = ','.join('?' for _ in ids)
    with closing(connect(path)) as db:
        rows = db.execute('SELECT * FROM entries WHERE id IN (' + marks + ') '
                          'ORDER BY reading,surface,family,dictionary,pos,serial', ids).fetchall()
    if len(rows) != len(ids):
        raise ValueError('対象が見つかりません。再検索してください')
    return rows


BROWSE_SIZE = 100


def history_entries(path, words):
    """Resolve retained control identities, without confusing dictionary versions."""
    keys = {(word['dictionary'], word['dictionary_version'], word['serial']) for word in words}
    if not keys:
        return {}
    if len(keys) > 3000:
        raise ValueError('履歴の対象件数が上限を超えています')
    serials = sorted({key[2] for key in keys})
    result = {}
    with closing(connect(path)) as db:
        for start in range(0, len(serials), 900):
            batch = serials[start:start + 900]
            marks = ','.join('?' for _ in batch)
            rows = db.execute('SELECT * FROM entries WHERE serial IN (' + marks + ')', batch)
            for row in rows:
                key = row['dictionary'], row['dictionary_version'], row['serial']
                if key in keys:
                    result[key] = dict(row)
    return result


def dictionaries(path):
    with closing(connect(path)) as db:
        return [dict(row) for row in db.execute(
            'SELECT dictionary,family,count(*) AS count FROM entries '
            'GROUP BY dictionary,family ORDER BY min(id)')]


def browse(path, dictionary, query='', match='prefix', after=None, kana=''):
    """Bounded keyset pages; never uses OFFSET or loads a whole dictionary."""
    if match not in ('prefix', 'exact') or len(query) > 100:
        raise ValueError('検索条件が不正です')
    where = ['dictionary=?']
    params = [dictionary]
    if kana:
        where.append('reading>=?')
        params.append(kana)
    if after:
        where.append('(reading,surface,pos,serial)>(?,?,?,?)')
        params.extend(after)
    if query:
        if match == 'exact':
            where.append('(reading=? OR surface=?)')
            params.extend((query, query))
        else:
            where.append('((reading>=? AND reading<?) OR (surface>=? AND surface<?))')
            params.extend((query, query+chr(0x10ffff), query, query+chr(0x10ffff)))
    with closing(connect(path)) as db:
        rows = db.execute('SELECT * FROM entries WHERE '+' AND '.join(where)+
                          ' ORDER BY reading,surface,pos,serial LIMIT ?', params+[BROWSE_SIZE+1]).fetchall()
    cursor = None
    if len(rows) > BROWSE_SIZE:
        row = rows[BROWSE_SIZE-1]
        cursor = tuple(row[k] for k in ('reading','surface','pos','serial'))
    return [dict(row) for row in rows[:BROWSE_SIZE]], cursor


def versions(path):
    """Content versions, independent of the displayed family grouping."""
    result={}
    with closing(connect(path)) as db:
        for name,version in db.execute('SELECT DISTINCT dictionary,dictionary_version FROM entries'):
            if name in result: raise ValueError('Multiple versions in one catalog dictionary')
            result[name]=version
    return result
