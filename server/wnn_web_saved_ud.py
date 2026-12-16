# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""保存済みudの参照。jserver保存や辞書変更は要求せず、取得中の変更を検出する。"""
from pathlib import Path
import re
import subprocess
import threading


class SavedUd:
    def __init__(self,path,dtoa):
        self.path=Path(path);self.dtoa=Path(dtoa)
        if not self.path.is_absolute() or not self.dtoa.is_absolute():
            raise ValueError('Absolute dictionary and dtoa paths required')
        self._lock=threading.Lock();self._stamp=None;self._rows=None

    @staticmethod
    def stamp(st):return st.st_dev,st.st_ino,st.st_size,st.st_mtime_ns,st.st_ctime_ns

    def rows(self):
        with self._lock:
            before=self.path.stat()
            if before.st_size>8*1024*1024:raise ValueError('ud exceeds bounded saved reader size')
            stamp=self.stamp(before)
            if stamp==self._stamp:return self._rows
            result=subprocess.run([str(self.dtoa),'-ns',str(self.path)],capture_output=True,timeout=5,check=True)
            if self.stamp(self.path.stat())!=stamp:
                raise ValueError('保存済みudが取得中に変化しました。ページを再読込してください')
            rows=[];seen=set()
            for raw in result.stdout.splitlines():
                if not re.match(rb'^[0-9]+\t',raw):continue
                fields=re.split(rb'\t+',raw.rstrip(b'\r\n'))
                if len(fields)<5:raise ValueError('Unexpected saved ud entry')
                reading,surface,pos=(f.decode('euc_jp') for f in fields[1:4])
                key=reading,surface,pos
                if key in seen:raise ValueError('Duplicate saved ud identity')
                seen.add(key)
                frequency=None if fields[4]==b'-' else int(fields[4])
                rows.append(dict(reading=reading,surface=surface,pos=pos,frequency=frequency))
                if len(rows)>50000:raise ValueError('ud exceeds bounded saved reader count')
            rows.sort(key=lambda r:(r['reading'],r['surface'],r['pos']))
            self._rows=rows;self._stamp=stamp
            return rows

    def browse(self,query='',match='prefix',after=None,kana=''):
        if match not in ('prefix','exact') or len(query)>100:raise ValueError('Invalid query')
        rows=[]
        for row in self.rows():
            key=tuple(row[k] for k in ('reading','surface','pos'))
            if after and key<=tuple(after):continue
            if kana and row['reading']<kana:continue
            if query and not any((row[k]==query if match=='exact' else row[k].startswith(query)) for k in ('reading','surface')):continue
            rows.append(dict(row))
            if len(rows)==101:break
        cursor=tuple(rows[99][k] for k in ('reading','surface','pos')) if len(rows)>100 else None
        return rows[:100],cursor

    def search(self,query,match):return self.browse(query,match)[0]
    def total(self):return len(self.rows())
