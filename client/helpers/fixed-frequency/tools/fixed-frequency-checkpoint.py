# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private caught-up observation checkpoint and bounded immutable-blob cleanup.
No RPC/HTTP or request deletion. Incomplete publication blocks normal writers.
Terminal application archives are diagnostic metadata, not restore snapshots.
"""
import importlib.util
import sys
import json
import hashlib
import os
from pathlib import Path
import re
import stat
import uuid

HERE=Path(__file__).resolve().parent
# -Iでもsys.pathを広げず、同じ私有ソースのloaderだけを共有する。
_loader_path = HERE / 'fixed-frequency-modules.py'
_loader_key = '_wnn_fixed_frequency_loader:' + str(_loader_path)
if _loader_key not in sys.modules:
    _loader_spec = importlib.util.spec_from_file_location(_loader_key, _loader_path)
    _loader = importlib.util.module_from_spec(_loader_spec)
    _loader_spec.loader.exec_module(_loader)
    sys.modules[_loader_key] = _loader
load = sys.modules[_loader_key].load

module=load('checkpoint_transfer','fixed-frequency-transfer.py')
obs=module.observer_module
ReviewRequired=obs.ReviewRequired
MAX_FILES=4096
MAX_CLEANUP_FILES=512
MAX_BYTES=128*1024*1024
CANDIDATE=re.compile(r'[0-9a-f]{32}(?:\.bin|\.saved\.bin|\.batch\.json|\.application\.json)')


class CheckpointReview(ReviewRequired):
    """A fixed-only maintenance fault. Never implies it is safe to resume."""


class Checkpoint:
    def __init__(self,transfer):
        self.transfer=transfer;self.observation=transfer.observation
        self.root=self.observation.root;self.path=self.root/'checkpoint-current.json'
        self._poll=lambda:None

    def _json(self,path,limit=1048576):
        fd=obs.regular(path)
        with os.fdopen(fd,'rb') as stream:data=stream.read(limit+1)
        if len(data)>limit:raise ReviewRequired('Bounded checkpoint input required')
        return json.loads(data)

    def _write(self,record):
        data=obs.encoded(record)
        if len(data)>1048576:raise ReviewRequired('Checkpoint plan exceeds bound')
        ref=self.observation._stage(uuid.uuid4().hex+'.checkpoint.json',data)
        self.observation._sync()
        os.replace(self.root/ref['file'],self.path);self.observation._sync()

    def _signature(self,name):
        fd=obs.regular(self.root/name)
        try:
            st=os.fstat(fd)
            if st.st_uid!=os.geteuid() or st.st_nlink!=1 or stat.S_IMODE(st.st_mode)&0o022:
                raise ReviewRequired('Owned immutable checkpoint file required')
            return obs.signature(st)
        finally:os.close(fd)

    def _application(self):
        try:record=self._json(self.root/'application-current.json',131072)
        except FileNotFoundError:return None
        if record.get('pin')!=self.observation.pin or record.get('sharing')!=self.transfer.sharing:
            raise ReviewRequired('Application identity differs')
        if record.get('version') == 3:
            standard=load('checkpoint_standard', 'fixed-frequency-standard-application.py')
            record=standard.Application(self.transfer, lambda:None)._read()
            if record['phase'] != 'complete':
                raise ReviewRequired('Finish standard application before checkpoint')
            publication=record['publication']
            if not isinstance(publication,dict) or not isinstance(record['saved_reference'],dict):
                raise ReviewRequired('Completed standard publication required')
            batch=self.transfer._batch(publication['head'],publication['generation'],
                                       publication['reference']['length'])
            proof=batch.get('_application_receipt',{})
            ticket=record['ticket']
            if (batch.get('kind') != 'received-standard-rebase'
                    or proof.get('transaction_id') != record['transaction_id']
                    or proof.get('saved_reference') != record['saved_reference']
                    or proof.get('serial') != ticket['word']['serial']):
                raise ReviewRequired('Standard publication proof differs')
            for key in ('before_encoded','expected_encoded','revision'):
                if proof.get(key) != ticket[key]:
                    raise ReviewRequired('Standard publication ticket differs')
            return record
        if (record.get('version')!=2 or record.get('phase') not in ('complete','conflict','aborted')
                or (record['phase']!='aborted' and record.get('cleanup',{}).get('phase')!='complete')):
            raise ReviewRequired('Finish application and receipt cleanup before checkpoint')
        return record

    def _protected(self,state,application):
        # 最新の回復記録から到達できる参照を全て保護。途中のpreviousも辿る。
        pending=[state['reference'],application];keep=set();references={};total=0;steps=0
        while pending:
            self._poll()
            value=pending.pop();steps+=1
            if steps>32768:raise ReviewRequired('Protection graph exceeds bound')
            if isinstance(value,list):pending.extend(value)
            elif isinstance(value,dict):
                if set(value)=={'file','length','sha256'}:
                    name=value['file']
                    if not isinstance(name,str) or Path(name).name!=name:
                        raise ReviewRequired('Invalid protected path')
                    if name in keep:
                        if references[name]!=value:raise ReviewRequired('Conflicting immutable references')
                        continue
                    if type(value['length']) is not int or value['length']<0:
                        raise ReviewRequired('Invalid protected length')
                    total+=value['length']
                    if total>MAX_BYTES or len(keep)>=MAX_FILES:
                        raise ReviewRequired('Protection graph exceeds byte/file bound')
                    self._signature(name)
                    data=self.observation._read(value);keep.add(name);references[name]=value
                    if name.endswith('.json'):pending.append(json.loads(data))
                else:pending.extend(value.values())
        return keep

    def _prepare(self):
        state=self.observation._state();application=self._application()
        with self.transfer._connection() as connection:
            meta=self.transfer._meta(connection)
            if meta['generation']!=state['generation'] or json.loads(meta['head'])!=state['head']:
                raise ReviewRequired('Consume pending observations before checkpoint')
        keep=self._protected(state,application);files=[]
        # Diagnostic archives are retained and can outnumber the cleanup budget.
        # Bound the deletion plan, not the lifetime size of this directory.
        # scandir avoids stat calls on unrelated history; polling permits input,
        # deadline and cancellation checks even while traversing a large history.
        with os.scandir(self.root) as entries:
            for entry in entries:
                self._poll()
                if CANDIDATE.fullmatch(entry.name) and entry.name not in keep:
                    files.append(dict(name=entry.name,signature=self._signature(entry.name)))
                    if len(files)>=MAX_CLEANUP_FILES:break
        new=dict(state,generation=uuid.uuid4().hex,head=None,pending_count=0)
        return dict(version=1,pin=self.observation.pin,sharing=self.transfer.sharing,
            phase='prepared',old=state,new=new,files=files,
            application_sha256=hashlib.sha256(obs.encoded(application)).hexdigest())

    def run(self,checkpoint=lambda _:None,check=lambda:None):
        try:
            return self._run(checkpoint,check)
        except ReviewRequired as error:
            raise CheckpointReview(str(error)) from error

    def _run(self,checkpoint,check):
        self._poll=check
        def boundary(point):
            check();checkpoint(point);check()
        check()
        # 同じ順序のworker leaseで、RPC中にロックを放しているworkerとも競合しない。
        with obs.locked(self.root/'application-worker.lock',create=True):
            with obs.target_locked(self.observation,gate=True) as target:
                with obs.locked(self.root/'observation.lock') as store:
                    self.observation._version();target();store()
                    try:record=self._json(self.path)
                    except FileNotFoundError:record=None
                    if record and (record.get('version')!=1 or record.get('pin')!=self.observation.pin
                                   or record.get('sharing')!=self.transfer.sharing):
                        raise ReviewRequired('Checkpoint identity differs')
                    if record is None or record['phase']=='complete':
                        record=self._prepare();self._write(record);boundary('prepared')
                    if record['phase'] not in ('prepared','committed'):
                        raise ReviewRequired('Unknown checkpoint phase')
                    application=self._application()
                    if hashlib.sha256(obs.encoded(application)).hexdigest()!=record['application_sha256']:
                        raise ReviewRequired('Application changed during checkpoint')
                    old=record['old'];new=record['new']
                    if (new!=dict(old,generation=new['generation'],head=None,pending_count=0)
                            or not re.fullmatch('[0-9a-f]{32}',new['generation'])
                            or new['generation']==old['generation'] or len(record['files'])>MAX_FILES):
                        raise ReviewRequired('Checkpoint plan differs')
                    current=self._json(self.root/'current.json',65536)
                    if current not in (old,new):raise ReviewRequired('Observation changed during checkpoint')
                    # 基準は同じものを使い、学習値/丸め/累積を変更しない。
                    self.observation._read(new['reference'])
                    target();store()
                    with self.transfer._connection() as connection:
                        with connection:
                            connection.execute('BEGIN IMMEDIATE');meta=self.transfer._meta(connection)
                            position=(meta['generation'],json.loads(meta['head']))
                            if position not in ((old['generation'],old['head']),(new['generation'],None)):
                                raise ReviewRequired('Transfer changed during checkpoint')
                            if current==new and position!=(new['generation'],None):
                                raise ReviewRequired('Checkpoint cursor went backwards')
                            if position==(old['generation'],old['head']):
                                connection.execute('UPDATE transfer_meta SET generation=?,head=? WHERE singleton=1',
                                                   (new['generation'],module.canonical(None)))
                                connection.execute('DELETE FROM transfer_batches')
                        boundary('cursor-committed')
                    if current==old:self.observation._publish(new,boundary)
                    if record['phase']=='prepared':
                        record['phase']='committed';self._write(record)
                    boundary('checkpoint-committed')
                    target();store()
                    removed=0;bytes_removed=0
                    for item in record['files']:
                        check()
                        name=item['name']
                        if not CANDIDATE.fullmatch(name):raise ReviewRequired('Invalid cleanup candidate')
                        try:current_signature=self._signature(name)
                        except FileNotFoundError:continue
                        if current_signature!=item['signature']:raise ReviewRequired('Cleanup candidate changed')
                        os.unlink(self.root/name);removed+=1;bytes_removed+=current_signature[2]
                        boundary('file-removed')
                    self.observation._sync();boundary('files-synced')
                    target();store()
                    # 通常処理は停止印を毎回読むため、完了後は大きい削除計画を残さない。
                    complete=dict(version=1,pin=self.observation.pin,sharing=self.transfer.sharing,
                        phase='complete',generation=new['generation'],planned_files=len(record['files']))
                    self._write(complete);boundary('complete')
                    return dict(status='complete',removed=removed,bytes_removed=bytes_removed,
                                pending_count=0,generation=new['generation'])
