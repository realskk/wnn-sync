# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""通常配置の制御DBを明示準備。辞書RPC/HTTP/頻度値変更は一切行わない。

呼出元は同期を停止済みとする。さらに既存pilot-worker.lockを取得して
独立したworkerとの重複を防ぐ。未完了書込があれば回復せず、変更前に停止する。
"""
import argparse
from contextlib import ExitStack, closing
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import socket
import sys
import uuid
from types import SimpleNamespace


def module(path):
    spec=importlib.util.spec_from_file_location('controls_setup_'+path.stem.replace('-','_'),path)
    value=importlib.util.module_from_spec(spec);spec.loader.exec_module(value);return value


def prepare(home, runtime, guard_module, *, apply=False, stream_id=None):
    if stream_id is None or str(uuid.UUID(stream_id))!=stream_id:
        raise ValueError('Explicit verified control stream required')
    home=Path(home).absolute();runtime=Path(runtime).resolve(strict=True)
    # Installed code only; check exactly the pinned files used by the worker.
    manifest=json.loads((runtime/'manifest.json').read_text())
    for relative,digest in manifest['files'].items():
        path=runtime/relative
        if (Path(relative).is_absolute() or '..' in Path(relative).parts or path.is_symlink()
                or hashlib.sha256(path.read_bytes()).hexdigest()!=digest):
            raise ValueError('Installed runtime differs: '+relative)
    sys.path.insert(0,str(runtime))
    pilot=module(runtime/'tools/fixed-frequency-special-pilot.py')
    from wnn_fixed_frequency_controls import Controls
    if not hasattr(Controls,'receipts'):raise ValueError('Update control receipt client first')
    guard=guard_module.Installer(home,runtime,'emacs')
    guard.pilot=pilot
    fixed=home/'.emacs.d/wnn-sync/fixed-frequency'
    marker=fixed/'controls-enabled.json'
    journal=fixed/'controls-preparing.json'
    with ExitStack() as stack:
        stack.enter_context(pilot.state_module.initial.obs.locked(fixed/'pilot-worker.lock'))
        configuration=guard.check_state()
        identity=pilot.state_module.identity(configuration)
        expected=dict(control_version=1,profile=identity)
        if marker.exists() and pilot.private_json(marker)!=expected:
            raise ValueError('Control activation belongs to another enrollment')
        preparation=dict(expected,stream_id=stream_id)
        if journal.exists() and pilot.private_json(journal)!=preparation:
            raise ValueError('Control preparation belongs to another enrollment')
        observers=[]
        for row in configuration['dictionaries']:
            folder=fixed/'dictionaries'/row['dictionary']
            stack.enter_context(pilot.state_module.initial.obs.locked(folder/'application-worker.lock'))
            observer=SimpleNamespace(root=folder,pin=dict(dictionary_version=row['dictionary_version']))
            if (folder/'controls.sqlite3').exists():
                if not marker.exists() and not journal.exists():
                    raise ValueError('Unaccounted control database retained')
                controls=Controls(observer,row['dictionary'])
                with closing(controls.connect()) as db:
                    meta=db.execute('SELECT stream,cursor FROM meta').fetchone()
                    if meta['stream'] not in (None,stream_id) or meta['cursor']!=0:
                        raise ValueError('Control feed already used or differs; retain state')
                    if db.execute('SELECT 1 FROM intent').fetchone():
                        raise ValueError('Pending control write retained')
                    if not marker.exists() and any(db.execute('SELECT 1 FROM '+table).fetchone()
                        for table in ('inbox','settled','reported')):
                        raise ValueError('Unexpected data in unpublished control preparation')
            observers.append((row,observer))
        # Nothing above this point modifies normal state or creates DBs.
        if apply:
            guard_module.write_json(journal,preparation)
            for row,observer in observers:
                if not (observer.root/'controls.sqlite3').exists():
                    Controls.initialize(observer,row['dictionary'])
                Controls(observer,row['dictionary']).receive(dict(control_version=1,stream_id=stream_id,
                    after=0,next_sequence=0,has_more=False,records=[]))
            guard_module.write_json(marker,expected)
            journal.unlink();guard_module.sync_directory(fixed)
        return dict(status='ready' if apply or marker.exists() else 'checked-only',control_version=1,
            host=socket.gethostname(),stream_id=stream_id,epoch_id=configuration['epoch_id'],
            participant_id=configuration['participant_id'],source=configuration['source'],
            dictionaries=configuration['dictionaries'],runtime_manifest_sha256=hashlib.sha256((runtime/'manifest.json').read_bytes()).hexdigest(),
            dictionary_rpc=False,http=False,frequency_changed=False)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply',action='store_true')
    parser.add_argument('--expected-stream',required=True)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    base=Path(__file__).resolve().parent
    # In the unified package this script sits next to daily-state.py.
    guard=module(base/'daily-state.py')
    runtime=Path.home()/'.elisp/wnn-sync/helpers/fixed-frequency'
    if not args.output.is_absolute() or not args.output.resolve().is_relative_to((Path.home()/'tmp/codex').resolve()):
        raise ValueError('Report must be below ~/tmp/codex')
    result=prepare(Path.home(),runtime,guard,apply=args.apply,stream_id=args.expected_stream)
    guard.write_json(args.output,result)
    print(json.dumps(result,ensure_ascii=False,indent=2))
