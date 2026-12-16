#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Build local C helpers only. No sudo, RPC, HTTP or participant creation."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT=Path(__file__).resolve().parent


def inventory(root):
    return {p.relative_to(root).as_posix():hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(root.rglob('*')) if p.is_file() and p!=root/'manifest.json'
            and '__pycache__' not in p.parts and p.suffix!='.pyc'}


def atomic_json(path, value):
    fd,name=tempfile.mkstemp(prefix='.build-',dir=path.parent)
    try:
        with os.fdopen(fd,'w') as stream:
            json.dump(value,stream,indent=2);stream.write('\n');stream.flush();os.fsync(stream.fileno())
        os.replace(name,path)
    finally:
        if os.path.exists(name):os.unlink(name)


def build():
    record=json.loads((ROOT/'manifest.json').read_text())
    if record.get('kind')!='wnn-sync-unified-client' or record.get('contains_host_state') is not False:
        raise ValueError('Source-only WnnSync client manifest required')
    for name,expected in record['files'].items():
        path=ROOT/name
        if path.is_symlink() or hashlib.sha256(path.read_bytes()).hexdigest()!=expected:
            raise ValueError('Package source changed: '+name)
    known=set(record['files'])|{'manifest.json'}
    for path in ROOT.rglob('*'):
        if path.is_symlink():raise ValueError('Symlink in package')
        if not path.is_file():continue
        name=path.relative_to(ROOT).as_posix()
        if name not in known and not (path.suffix=='.elc' or name=='wnn-sync-autoloads.el'):
            raise ValueError('Unexpected file in package: '+name)
    base=Path.home()/'tmp/codex';base.mkdir(parents=True,exist_ok=True)
    runtime=ROOT/'helpers/fixed-frequency'
    program=runtime/'tools/fixed-frequency-special-pilot.py'
    spec=importlib.util.spec_from_file_location('wnn_local_build',program)
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix='wnn-package-build-',dir=base) as temporary:
        work=Path(temporary)
        module.compile_helpers(work)
        compiler=shutil.which('cc')
        if not compiler:raise ValueError('C compiler required')
        result=subprocess.run([compiler,'-O2','-std=c11','-Wall','-Wextra','-Werror',
                               str(ROOT/'helpers/sources/wnn-dic-lock.c'),'-o',str(work/'wnn-dic-lock')],
                              capture_output=True,text=True,timeout=60)
        if result.returncode:raise ValueError('Lock helper compilation failed: '+result.stderr)
        for name in ('saved-snapshot','scanner','metadata','wnn-dic-lock'):
            target=(ROOT/'helpers/bin' if name=='wnn-dic-lock' else runtime/'bin')/name
            target.parent.mkdir(parents=True,exist_ok=True)
            fd,temp=tempfile.mkstemp(prefix='.helper-',dir=target.parent)
            try:
                with os.fdopen(fd,'wb') as stream:
                    stream.write((work/name).read_bytes());stream.flush();os.fsync(stream.fileno())
                os.chmod(temp,0o700);os.replace(temp,target)
            finally:
                if os.path.exists(temp):os.unlink(temp)
    audit=ROOT/'helpers/ud-audit'
    if audit.is_dir():
        spec=importlib.util.spec_from_file_location('wnn_audit_build',audit/'build.py')
        builder=importlib.util.module_from_spec(spec);spec.loader.exec_module(builder)
        builder.build(audit)
    atomic_json(runtime/'manifest.json',dict(version=1,files=inventory(runtime)))
    record.update(files=inventory(ROOT),compiled_locally=True)
    atomic_json(ROOT/'manifest.json',record)
    print('C helpers built for this host. No dictionary or network operations performed.')
    print('wnn-sync-target-lock-program: '+str(ROOT/'helpers/bin/wnn-dic-lock'))


if __name__=='__main__':build()
