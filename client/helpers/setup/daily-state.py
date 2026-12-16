# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""通常配置のコード/起動接続だけを導入。辞書RPCや同期進捗の更新は行わない。"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import sqlite3
import stat
import subprocess
import tempfile
import uuid

BUNDLE=Path(__file__).resolve().parent


def digest(path):return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def atomic(path,data,mode=0o600):
    path=Path(path);path.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
    fd,temporary=tempfile.mkstemp(prefix='.fixed-install-',dir=path.parent)
    try:
        with os.fdopen(fd,'wb') as stream:
            stream.write(data);stream.flush();os.fsync(stream.fileno())
        os.chmod(temporary,mode);os.replace(temporary,path)
        folder=os.open(path.parent,os.O_RDONLY|os.O_DIRECTORY)
        try:os.fsync(folder)
        finally:os.close(folder)
    finally:
        if os.path.exists(temporary):os.unlink(temporary)


def sync_directory(path):
    fd=os.open(path,os.O_RDONLY|os.O_DIRECTORY)
    try:os.fsync(fd)
    finally:os.close(fd)


def write_json(path,value):atomic(path,(json.dumps(value,ensure_ascii=False,indent=2)+'\n').encode())


def module(path):
    spec=importlib.util.spec_from_file_location('daily_install_'+uuid.uuid4().hex,path)
    result=importlib.util.module_from_spec(spec);spec.loader.exec_module(result);return result


class Installer:
    def __init__(self,home,bundle,emacs):
        self.home=Path(home).absolute();self.bundle=Path(bundle).absolute();self.emacs=emacs
        self.data=self.home/'.emacs.d/wnn-sync';self.fixed=self.data/'fixed-frequency'
        self.pending=self.fixed/'installation/pending.json'
        elisp=(self.home/'.elisp').resolve(strict=True)
        if elisp not in (self.home/'.elisp',Path('/mnt/c/Users/skk/svn/.elisp')):
            raise ValueError('Unrecognized Emacs library directory')
        if elisp.stat().st_uid!=os.geteuid():raise ValueError('Owned Emacs library directory required')
        self.code=elisp/'wnn-sync'
        if self.code.is_symlink() or not self.code.is_dir():raise ValueError('Existing grouped Wnn library required')
        self.extension=self.code/'fixed-frequency'
        if self.code.stat().st_uid!=os.geteuid():raise ValueError('Owned grouped library required')
        if self.extension.is_symlink() or (self.extension/'runtime').is_symlink():
            raise ValueError('Regular runtime directory required')
        for path in (self.fixed/'client',self.fixed/'client'/socket.gethostname(),self.fixed/'installation'):
            if path.is_symlink() or (path.exists() and (not path.is_dir() or path.stat().st_uid!=os.geteuid())):
                raise ValueError('Owned private metadata directory required')
        self.profile=self.fixed/'client'/socket.gethostname()/'profile.json'
        self.pilot=None

    def verify_bundle(self):
        manifest=json.loads((self.bundle/'manifest.json').read_text())
        if manifest['kind']!='fixed-frequency-daily' or manifest['version']!=1:raise ValueError('Daily bundle required')
        actual=set()
        for relative,expected in manifest['files'].items():
            path=self.bundle/relative
            if (Path(relative).is_absolute() or '..' in Path(relative).parts or path.is_symlink()
                    or not path.is_file() or digest(path)!=expected):raise ValueError('Bundle differs: '+relative)
            actual.add(relative)
        files=set()
        for path in self.bundle.rglob('*'):
            if path.is_symlink():raise ValueError('Bundle symlink is not supported')
            if path.is_file() and path!=self.bundle/'manifest.json':files.add(str(path.relative_to(self.bundle)))
        if files!=actual:raise ValueError('Unexpected bundle files')
        self.pilot=module(self.bundle/'runtime/tools/fixed-frequency-special-pilot.py')

    def check_state(self):
        host=socket.gethostname()
        if host not in ('mari.bpsinc.jp','DESKTOP-D6GDOJD','skk-X13'):raise ValueError('Enrolled host required')
        state=self.pilot.private_json(self.fixed/'store.json')
        configuration=dict(state['identity']);configuration['timeout']=20
        if configuration['source']!=host:raise ValueError('Different participant host')
        store=self.pilot.state_module.Store(self.data,configuration);store.verify_inputs()
        if len(store.rows)!=26:raise ValueError('Exactly 26 existing dictionaries required')
        names=[]
        for name,row in store.rows.items():
            names.append(name);folder=self.pilot.state_module.directory(store.root/'dictionaries'/name)
            journal=self.pilot.application_record(folder/'initial-join.json')
            identity=journal['identity']
            if (journal['phase']!='ready' or identity['capture_id']!=configuration['capture_id']
                    or identity['sharing']['dictionary']!=name
                    or identity['sharing']['participant_id']!=configuration['participant_id']
                    or identity['pin']['dictionary_version']!=row['dictionary_version']):
                raise ValueError('Complete matching enrollment required: '+name)
            key=hashlib.sha256(self.pilot.state_module.initial.obs.encoded(identity)).hexdigest()
            if journal['key']!=key:raise ValueError('Enrollment identity differs')
            db=folder/'transfer.sqlite3';self.pilot.state_module.initial.proof(db)
            with sqlite3.connect(db.as_uri()+'?mode=ro',uri=True,timeout=0) as connection:
                record=connection.execute('SELECT identity,cursor FROM initial_join WHERE singleton=1').fetchone()
            if record!=(key,journal['targets']['count']):raise ValueError('Initial receive is incomplete: '+name)
        root=Path('/usr/local/lib/wnn/ja_JP/dic' if os.sys.platform.startswith('freebsd') else '/usr/share/wnn/ja_JP/dic')
        lock,group=self.pilot.target(root,host)
        gate=self.pilot.target_gate(lock,group)
        if gate[0]!='clear' or self.pilot.recovery_order(store,tuple(names),gate):
            raise ValueError('Recover pending fixed write before installation')
        if self.profile.exists() and self.pilot.state_module.identity(self.pilot.private_json(self.profile))!=self.pilot.state_module.identity(configuration):
            raise ValueError('Installed participant profile differs')
        return configuration

    def state_hashes(self):
        result={}
        for path in self.data.rglob('*'):
            relative=path.relative_to(self.data)
            if relative.parts[:2] in (('fixed-frequency','client'),('fixed-frequency','installation')):continue
            if path.is_symlink():raise ValueError('Unexpected state symlink')
            if path.is_file():result[str(relative)]=digest(path)
        return result

    def stage(self,job):
        self.extension.mkdir(exist_ok=True,mode=0o700)
        stage=self.extension/('.stage-'+uuid.uuid4().hex)
        shutil.copytree(self.bundle/'runtime',stage)
        compile_work=job/'compile';compile_work.mkdir(mode=0o700)
        compiler=module(stage/'tools/fixed-frequency-special-pilot.py')
        compiler.compile_helpers(compile_work)
        (stage/'bin').mkdir(mode=0o700)
        for name in ('saved-snapshot','scanner','metadata'):
            shutil.copyfile(compile_work/name,stage/'bin'/name);(stage/'bin'/name).chmod(0o700)
        for name in ('wnn-sync-fixed-frequency.el','wnn-sync-frequency-daily.el'):
            shutil.copyfile(self.bundle/name,job/name)
        # 主側の軽いpoll/入力通知も各端末のEmacsでコンパイルする。
        paths=[stage/'tools/fixed-frequency-special-pilot.el',stage/'tools/fixed-frequency-auto-trial.el',
               job/'wnn-sync-fixed-frequency.el',job/'wnn-sync-frequency-daily.el']
        script=job/'compile.el'
        text='(setq native-comp-jit-compilation nil)\n'
        for path in (self.code,stage/'tools',job):text+='(add-to-list \'load-path '+json.dumps(str(path))+')\n'
        for path in paths:text+='(unless (byte-compile-file '+json.dumps(str(path))+') (error "Compilation failed"))\n'
        script.write_text(text)
        result=subprocess.run([self.emacs,'-Q','--batch','-l',str(script)],capture_output=True,timeout=120)
        (job/'emacs-compile.log').write_bytes(result.stdout+result.stderr)
        if result.returncode:raise ValueError('Elisp compilation failed; see '+str(job/'emacs-compile.log'))
        files={}
        for path in stage.rglob('*'):
            if path.is_file():files[str(path.relative_to(stage))]=digest(path)
        write_json(stage/'manifest.json',dict(version=1,files=files))
        return stage

    def targets(self):
        return [self.code/'wnn-sync-fixed-frequency.el',self.code/'wnn-sync-fixed-frequency.elc',
                self.code/'wnn-sync-frequency-daily.el',self.code/'wnn-sync-frequency-daily.elc',
                self.code/'installed.json',self.profile]

    def rollback(self,record):
        job=Path(record['job']);allowed=self.targets()
        for item in record['files']:
            path=Path(item['path'])
            if path not in allowed:raise ValueError('Invalid recovery destination')
            if path.is_symlink():raise ValueError('Recovery target is a symlink')
            current=digest(path) if path.exists() else None
            if current not in (item['before'],item['after']):raise ValueError('Recovery conflict: '+str(path))
            if item['before'] is None:
                if path.exists():path.unlink()
            else:
                backup=job/(path.name+'.before')
                if digest(backup)!=item['before']:raise ValueError('Backup differs')
                atomic(path,backup.read_bytes(),item['mode'])
        runtime=self.extension/'runtime';previous=Path(record['previous']);stage=Path(record['stage'])
        if previous.parent!=self.extension or not previous.name.startswith('.previous-'):
            raise ValueError('Invalid runtime backup')
        if previous.exists():
            if runtime.exists():runtime.rename(self.extension/('.aborted-'+uuid.uuid4().hex))
            previous.rename(runtime)
        elif not record['had_runtime'] and runtime.exists() and not stage.exists():
            runtime.rename(self.extension/('.aborted-'+uuid.uuid4().hex))
        record['phase']='rolled-back';write_json(job/'journal.json',record)
        sync_directory(self.extension)
        if self.pending.exists():
            self.pending.unlink();sync_directory(self.pending.parent)

    def apply(self,configuration,checkpoint=lambda _:None):
        if self.pending.exists():
            pending=self.pilot.private_json(self.pending);job=Path(pending['job'])
            if not job.resolve().is_relative_to((self.home/'tmp/codex').resolve()):raise ValueError('Private recovery job required')
            record=self.pilot.private_json(job/'journal.json')
            if record['phase']=='done':
                for item in record['files']:
                    if Path(item['path']) not in self.targets() or digest(item['path'])!=item['after']:
                        raise ValueError('Completed installation changed; retain recovery record')
                self.pending.unlink();sync_directory(self.pending.parent)
            else:self.rollback(record)
        before=self.state_hashes()
        job=Path(tempfile.mkdtemp(prefix='wnn-fixed-daily-install-',dir=self.home/'tmp/codex'))
        stage=self.stage(job)
        profile_bytes=(json.dumps(configuration,indent=2)+'\n').encode()
        sources={}
        for path in self.targets()[:4]:sources[path]=(job/path.name).read_bytes()
        inventory_path=self.code/'installed.json'
        inventory=json.loads(inventory_path.read_text());files=[]
        for row in inventory['files']:
            if row['name'] not in ('wnn-sync-fixed-frequency.el','wnn-sync-fixed-frequency.elc','wnn-sync-frequency-daily.el','wnn-sync-frequency-daily.elc'):files.append(row)
            else:
                path=self.code/row['name']
                if digest(path)!=row['sha256']:raise ValueError('Installed source changed: '+row['name'])
        for path,data in sources.items():files.append(dict(name=path.name,sha256=hashlib.sha256(data).hexdigest()))
        inventory['files']=files;inventory['fixed_frequency_extension']='fixed-frequency/runtime/manifest.json'
        sources[inventory_path]=(json.dumps(inventory,indent=2)+'\n').encode();sources[self.profile]=profile_bytes
        record=dict(version=1,job=str(job),phase='prepared',stage=str(stage),
                    previous=str(self.extension/('.previous-'+uuid.uuid4().hex)),had_runtime=(self.extension/'runtime').exists(),files=[])
        for path,data in sources.items():
            if path.is_symlink() or (path.exists() and not path.is_file()):raise ValueError('Regular publication target required')
            prior=digest(path) if path.exists() else None
            mode=stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600
            if prior is not None:shutil.copyfile(path,job/(path.name+'.before'))
            record['files'].append(dict(path=str(path),before=prior,after=hashlib.sha256(data).hexdigest(),mode=mode))
        write_json(job/'journal.json',record);write_json(self.pending,dict(job=str(job)))
        try:
            checkpoint('prepared')
            if before!=self.state_hashes():raise ValueError('Sync state changed during preparation')
            runtime=self.extension/'runtime'
            if runtime.exists():runtime.rename(record['previous'])
            sync_directory(self.extension);checkpoint('runtime-retired')
            stage.rename(runtime);sync_directory(self.extension);checkpoint('runtime-published')
            for path,data in sources.items():
                atomic(path,data,0o600 if path==self.profile else 0o644)
                checkpoint(path.name)
            if before!=self.state_hashes():raise ValueError('Sync state changed during publication')
            record['phase']='done';write_json(job/'journal.json',record);checkpoint('committed')
            self.pending.unlink();sync_directory(self.pending.parent)
        except Exception:
            self.rollback(record);raise
        write_json(job/'report.json',dict(status='installed',participant_id=configuration['participant_id'],
                   capture_id=configuration['capture_id'],runtime=str(runtime),profile=str(self.profile),
                   state_unchanged=True,rpc=False,startup_files_changed=False,job=str(job)))
        return job


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--apply',action='store_true');parser.add_argument('--emacs',required=True)
    args=parser.parse_args();installer=Installer(Path.home(),BUNDLE,args.emacs);installer.verify_bundle()
    (Path.home()/'tmp/codex').mkdir(parents=True,exist_ok=True)
    # 既存workerと同じlock実体を保持し、導入中の別CLI巡回を防ぐ。
    with installer.pilot.locked(installer.fixed/'pilot-worker.lock',create=True):
        configuration=installer.check_state()
        if args.apply:print(installer.apply(configuration))
        else:print('checked: enrolled 26 dictionaries; no RPC or writes')


if __name__=='__main__':main()
