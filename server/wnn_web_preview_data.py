# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""試用専用のudコピー。jserver・現用辞書へ接続する機能は持たない。"""
from contextlib import closing
import os
from pathlib import Path
import sqlite3


class PreviewDictionary:
    def __init__(self, path):
        self.path = Path(path).resolve(strict=True)

    def connect(self):
        db = sqlite3.connect(self.path.as_uri() + '?mode=rw', uri=True)
        db.row_factory = sqlite3.Row
        return db

    @staticmethod
    def initialize(path, rows):
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        os.close(fd)
        with closing(sqlite3.connect(path)) as db:
            db.executescript('CREATE TABLE working(reading TEXT,surface TEXT,pos TEXT,frequency INTEGER,PRIMARY KEY(reading,surface,pos));'
                             'CREATE TABLE saved(reading TEXT,surface TEXT,pos TEXT,frequency INTEGER,PRIMARY KEY(reading,surface,pos));')
            for row in rows:
                reading, surface, pos = row[:3]
                frequency = row[3] if len(row) > 3 else None
                db.execute('INSERT OR IGNORE INTO working VALUES(?,?,?,?)', (reading, surface, pos, frequency))
            db.execute('INSERT INTO saved SELECT * FROM working')
            db.commit()

    @staticmethod
    def key(word):
        return word['reading'], word['surface'], word['part_of_speech']

    def count(self, word):
        with closing(self.connect()) as db:
            return db.execute('SELECT count(*) FROM working WHERE reading=? AND surface=? AND pos=?', self.key(word)).fetchone()[0]

    def add(self, word):
        with closing(self.connect()) as db:
            with db:
                db.execute('INSERT OR IGNORE INTO working(reading,surface,pos) VALUES(?,?,?)', self.key(word))

    def delete_one(self, word):
        with closing(self.connect()) as db:
            with db:
                db.execute('DELETE FROM working WHERE reading=? AND surface=? AND pos=?', self.key(word))

    def save(self):
        with closing(self.connect()) as db:
            with db:
                db.execute('DELETE FROM saved')
                db.execute('INSERT INTO saved SELECT * FROM working')

    def search(self, query, match):
        params = []
        clauses = []
        if query:
            for field in ('reading', 'surface'):
                if match == 'exact':
                    clauses.append(field + '=?')
                    params.append(query)
                else:
                    clauses.append('(' + field + '>=? AND ' + field + '<?)')
                    params.extend((query, query + chr(0x10ffff)))
        sql = 'SELECT reading,surface,pos,frequency FROM saved'
        if clauses:
            sql += ' WHERE ' + ' OR '.join(clauses)
        sql += ' ORDER BY reading,surface,pos LIMIT 101'
        with closing(self.connect()) as db:
            return [dict(row) for row in db.execute(sql, params)]


    def total(self):
        with closing(self.connect()) as db:
            return db.execute('SELECT count(*) FROM saved').fetchone()[0]

    def browse(self, query='', match='prefix', after=None, kana=''):
        if match not in ('prefix','exact') or len(query)>100:
            raise ValueError('検索条件が不正です')
        where=[]
        params=[]
        if query:
            if match=='exact':
                where.append('(reading=? OR surface=?)');params.extend((query,query))
            else:
                where.append('((reading>=? AND reading<?) OR (surface>=? AND surface<?))')
                params.extend((query,query+chr(0x10ffff),query,query+chr(0x10ffff)))
        if kana:where.append('reading>=?');params.append(kana)
        if after:where.append('(reading,surface,pos)>(?,?,?)');params.extend(after)
        sql='SELECT reading,surface,pos,frequency FROM saved'
        if where:sql+=' WHERE '+' AND '.join(where)
        sql+=' ORDER BY reading,surface,pos LIMIT 101'
        with closing(self.connect()) as db:
            rows=[dict(row) for row in db.execute(sql,params)]
        cursor=tuple(rows[99][k] for k in ('reading','surface','pos')) if len(rows)>100 else None
        return rows[:100],cursor
