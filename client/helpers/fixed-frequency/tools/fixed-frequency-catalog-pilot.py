# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""現用固定26辞書の一括共有。基準/IDを保持し、入力復帰時は処理境界で待つ。"""
import json
import os
from pathlib import Path
import select
import sys
import tempfile
import time

sys.path.insert(0,str(Path(__file__).resolve().parent))
import importlib.util
spec=importlib.util.spec_from_file_location('catalog_pilot_common',Path(__file__).with_name('fixed-frequency-special-pilot.py'))
pilot=importlib.util.module_from_spec(spec)
spec.loader.exec_module(pilot)


class Control:
    def __init__(self, fd, *, maximum_seconds=7200):
        self.fd=fd
        self.pending=b''
        self.paused=False
        self.deadline=time.monotonic()+maximum_seconds

    def line(self):
        while b'\n' not in self.pending:
            data=os.read(self.fd,8193)
            if not data:raise InterruptedError('Parent closed control pipe')
            self.pending+=data
            if len(self.pending)>8192:raise ValueError('Bounded control line required')
        line,self.pending=self.pending.split(b'\n',1)
        return line

    def check(self):
        if time.monotonic()>self.deadline:raise TimeoutError('Bounded catalog run expired')
        while b'\n' in self.pending or select.select([self.fd],[],[],0)[0]:
            line=self.line()
            if line==b'pause':self.paused=True
            elif line==b'resume':self.paused=False
            else:raise ValueError('Unknown parent control command')

    def idle_now(self):
        self.check()
        return not self.paused

    def wait_idle(self):
        self.check()
        notified=False
        while self.paused:
            if not notified:pilot.emit('waiting-idle');notified=True
            select.select([self.fd],[],[],1)
            self.check()


def main(*, maintenance=False):
    work=Path(tempfile.mkdtemp(prefix='wnn-fixed-catalog-pilot-',dir=Path.home()/'tmp/codex'))
    try:
        control=Control(sys.stdin.fileno())
        password=json.loads(control.line())['password']
        pilot.emit('started',folder=str(work))
        pilot.cancel=control.check
        config=pilot.private_json(pilot.PROFILE_ROOT/pilot.socket.gethostname()/'profile.json')
        names=[]
        # specialの既存記録を先に照合し、その後ほかの25辞書へ進む。
        names.append('special')
        for row in config['dictionaries']:
            if row['dictionary']!='special':names.append(row['dictionary'])
        if len(names)!=26:raise ValueError('Exactly 26 enrolled dictionaries required')
        result,timing=pilot.measured(lambda:pilot.run(password,work,names=tuple(names),round_limit=1 if maintenance else 1024,wait_idle=control.wait_idle,maintenance=maintenance,idle_now=control.idle_now))
        result['timing']=timing
    except BaseException as error:
        result=pilot.failure_report(error,work)
    pilot.atomic(work/'report.json',result)
    pilot.emit('finished',report=str(work/'report.json'),status=result['status'],safe_to_restore=result['safe_to_restore'])
    return 0 if result['status']=='done' else 1


if __name__=='__main__':
    options=sys.argv[1:]
    if options not in ([],['--maintenance'],['--maintenance','--daily']):
        raise ValueError('No endpoint or write options accepted')
    if '--daily' in options:
        pilot.PROFILE_ROOT=Path.home()/'.emacs.d/wnn-sync/fixed-frequency/client'
        pilot.DAILY=True
    raise SystemExit(main(maintenance='--maintenance' in options))
