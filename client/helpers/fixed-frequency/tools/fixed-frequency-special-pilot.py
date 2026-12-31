# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""現用specialの初回参加・標準反映。認証はstdinのみ、周期起動やインストールはしない。"""
import grp
import hashlib
import importlib.util
import json
import os
import resource
from pathlib import Path
import select
import signal
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import uuid

HERE=Path(__file__).resolve().parent
ROOT=HERE.parent
PROFILE_ROOT=ROOT
DAILY=False
sys.path.insert(0,str(ROOT))
import wnn_fixed_frequency_binding as bindings
import wnn_dictionary_compatibility as body_compatibility
from wnn_fixed_frequency_client import Client, TransportError, private_json
from wnn_fixed_frequency_transport import Transport
from wnn_fixed_frequency_observation import locked


def load(name,file):
    spec=importlib.util.spec_from_file_location(name,HERE/file)
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module);return module


state_module=load('special_pilot_state','fixed-frequency-client-state.py')
checker=load('special_pilot_checker','check-fixed-frequency-live-binding.py')


def emit(phase,**fields):
    print(json.dumps(dict(phase=phase,**fields)),flush=True)


def cancel():
    if select.select([sys.stdin],[],[],0)[0]:
        raise InterruptedError('Parent closed control pipe')


def atomic(path,value):
    fd,name=tempfile.mkstemp(prefix='pilot-',dir=path.parent)
    try:
        with os.fdopen(fd,'w') as stream:
            json.dump(value,stream,indent=2);stream.write('\n');stream.flush();os.fsync(stream.fileno())
        os.replace(name,path)
        state_module.sync_directory(path.parent)
    finally:
        if os.path.exists(name):os.unlink(name)


def target(root,host):
    path=Path.home()/'.emacs.d/wnn-sync/frequency/state.json'
    state=private_json(path,maximum=1048576)
    identity=state.get('identity',{})
    if (state.get('frequency_state_version')!=4 or identity.get('source')!=host
            or identity.get('server_url')!='https://www.sakaki.works/wnn/sync/app.wsgi/'
            or identity.get('auth_user')!='skk' or state.get('pending') is not None
            or Path(identity['target']['dictionary_path']).resolve()!=Path(root/'usr/skk/ud').resolve()):
        raise ValueError('Installed ud identity or pending operation differs')
    lock=Path(state['target_lock'])
    group=None
    expected=Path.home()/'.emacs.d/wnn-sync/locks/ud-target.lock'
    if host=='mari.bpsinc.jp':
        expected=Path('/exp/home/www/www.sakaki.works/wnn/private/data/ud-target.lock')
        group=grp.getgrnam('www').gr_gid
    if lock.resolve(strict=True)!=expected.resolve(strict=True):
        raise ValueError('Known shared target lock required')
    return lock,group


def compile_helpers(work):
    if DAILY:
        # 通常配置では端末内で一度コンパイルした補助だけを使う。
        manifest=json.loads((ROOT/'manifest.json').read_text())['files']
        for name in ('saved-snapshot','scanner','metadata'):
            relative='bin/'+name;source=ROOT/relative
            if source.is_symlink():raise ValueError('Regular installed helper required')
            data=source.read_bytes()
            if hashlib.sha256(data).hexdigest()!=manifest[relative]:raise ValueError('Installed helper differs')
            destination=work/name;destination.write_bytes(data);destination.chmod(0o700)
        return
    compiler=shutil.which('cc')
    if compiler is None:raise ValueError('C compiler required')
    for name,source in (('saved-snapshot','fixed-frequency-local-snapshot.c'),('scanner','fixed-frequency-snapshot.c'),('metadata','fixed-frequency-metadata.c')):
        command=[compiler,'-O2','-std=c11','-Wall','-Wextra','-Werror']
        if source=='fixed-frequency-metadata.c':command+=['-DWNN_METADATA_LOCAL_READ_ONLY','-DWNN_METADATA_NO_DELAY','-DWNN_METADATA_TRACE']
        if sys.platform.startswith('freebsd'):command+=['-Wno-deprecated-non-prototype','-I/usr/local/include','-L/usr/local/lib']
        command += [str(HERE/source),'-o',str(work/name),'-lwnn']
        if sys.platform.startswith('freebsd'):command+=['-liconv','-lcrypt']
        result=subprocess.run(command,capture_output=True,timeout=60)
        (work/(name+'-compile.log')).write_bytes(result.stdout+result.stderr)
        if result.returncode:raise ValueError('Compile failed: '+name)


def target_gate(lock, group):
    with locked(lock,shared_group=group) as verify:
        fd=os.open(lock,os.O_RDONLY|os.O_NOFOLLOW)
        with os.fdopen(fd,'rb') as stream:data=stream.read(39)
        verify()
    if not data:return 'clear',None
    if len(data)!=38 or data[:1] not in (b'C',b'B') or data[-1:]!=b'\n':
        raise ValueError('Invalid shared target gate; retained')
    token=data[1:-1].decode('ascii')
    value=uuid.UUID(token)
    if value.version!=4 or str(value)!=token:raise ValueError('Invalid shared target token; retained')
    return ('blocked' if data[:1]==b'B' else 'clear'),token


def application_record(path):
    # 既存journalは私有0700ディレクトリ内の0644もある。モードは変更しない。
    fd=state_module.initial.obs.regular(path)
    with os.fdopen(fd,'rb') as stream:
        info=os.fstat(stream.fileno())
        if info.st_uid!=os.geteuid() or info.st_nlink!=1 or info.st_mode & 0o022:
            raise ValueError('Owned non-writable application journal required')
        raw=stream.read(131073)
    if len(raw)>131072:raise ValueError('Oversized application journal')
    return json.loads(raw)


def recovery_order(store, names, gate):
    pending=[];owners=[]
    parent=store.root/'dictionaries'
    if parent.exists():state_module.directory(parent)
    for name in names:
        root=store.root/'dictionaries'/name
        if not root.exists():continue
        state_module.directory(root)
        path=root/'application-current.json'
        if not path.exists():continue
        record=application_record(path)
        if (record.get('kind')!='standard-api' or record.get('version')!=3
                or record.get('phase') not in ('prepared','writing','saved','publishing','complete')):
            raise ValueError('Unsupported application journal; retained')
        if record['phase']!='complete':pending.append(name)
        if gate[0]=='blocked' and record['transaction_id']==gate[1]:owners.append(name)
    if gate[0]=='blocked':
        if len(owners)!=1:raise ValueError('Blocked target gate has no unique enrolled owner; retained')
        ordered=[owners[0]]
        for name in pending:
            if name!=owners[0]:ordered.append(name)
        return ordered
    return pending


class PendingControlApplication(OSError):
    """A durable control intent needs local recovery before mode restoration."""


def recover_catalog(store, config, work, names, binding, lock, group, validate):
    """Recover ordinary writes and control intents without starting a new SET."""
    order=recovery_order(store,names,target_gate(lock,group))
    results=[];opened_all={}
    def open_dictionary(name):
        if name not in opened_all:
            transport=Transport(bindings.selection(binding,name),work/'saved-snapshot',work/'scanner',validate,cancel=cancel)
            opened=store.open_attested(name,work/'scanner',lock,binding,transport,target_group=group)
            controls=configured_controls(store,config,name,opened,transport)
            opened_all[name]=(opened,transport,controls)
        return opened_all[name]
    for name in order:
        cancel();emit('recovering-owner',dictionary=name)
        atomic(work/'runtime-progress.json',dict(dictionary=name,phase='owner-recovery',round=0,initial_cursor=None))
        opened,transport,controls=open_dictionary(name)
        application=state_module.initial.core.worker.module.Application(opened['transfer'],transport.validate)
        record=application._read()
        if record is None:raise ValueError('Owner journal disappeared; gate retained')
        gate=application._gate()
        if gate[0]=='blocked':application._owned(record)
        before=record['phase']
        # No ticket means no new HINDO_SET; existing bans are projected above.
        result=state_module.initial.core.worker.run(application,transport)
        atomic(work/'application-result.json',dict(dictionary=name,recovery_only=True,result=result))
        if result['status']!='done':raise OSError('Owner recovery incomplete; journals retained')
        if application._gate()[0]!='clear':raise ValueError('Owner recovery left target gate blocked')
        results.append(dict(dictionary=name,previous_phase=before,status='done',new_write=result['new_write']))
        atomic(work/'recovery.json',dict(status='running',recovered=results))
    if target_gate(lock,group)[0]!='clear':raise ValueError('Blocked target retained before control recovery')
    for name in names:
        # An initial run may not have enrolled all selected dictionaries yet.
        if not (store.root/'dictionaries'/name).exists():continue
        cancel()
        opened,transport,controls=open_dictionary(name)
        if controls is None:continue
        intent=controls._intent()
        if intent is None:continue
        emit('recovering-control',dictionary=name)
        atomic(work/'runtime-progress.json',dict(dictionary=name,phase='control-recovery',round=0,initial_cursor=None))
        try:
            result=controls.apply(transport,recover_only=True)
        except OSError as error:
            atomic(work/'control-result.json',dict(dictionary=name,recovery_only=True,
                result=dict(status='pending',failure_stage='control-recovery',error_type=type(error).__name__)))
            raise
        atomic(work/'control-result.json',dict(dictionary=name,recovery_only=True,result=result))
        # retry means the old writer drained without applying. Its inbox stays
        # queued, while no uncertain write remains and no new write was made.
        if controls._intent() is not None or result['status'] not in ('done','retry'):
            raise PendingControlApplication('Control recovery incomplete; intent retained')
        results.append(dict(dictionary=name,kind='control',previous_phase=intent['phase'],
                            status='done',recovery_status=result['status'],new_write=False))
        atomic(work/'recovery.json',dict(status='running',recovered=results))
    if target_gate(lock,group)[0]!='clear':raise ValueError('Blocked target retained before normal rotation')
    return results


def inventory_with_retry(work, rows, process):
    """読取り専用のmetadata helperだけを再試行。辞書構成の不一致は再試行しない。"""
    command=[str(work/'metadata'),'127.0.0.1:0','skk','skkR']
    for attempt in range(1,4):
        cancel()
        timed_out=False
        trace=b''
        try:
            result=subprocess.run(command,capture_output=True,timeout=12)
            trace=result.stderr
            timed_out=result.returncode==-signal.SIGALRM
            if not timed_out:
                if result.returncode or len(result.stdout)>131072:raise OSError('Inventory failed')
                return bindings.attest(json.loads(result.stdout),rows,process)
        except subprocess.TimeoutExpired as error:
            # subprocess.runは期限超過した子を回収してから例外を返す。
            timed_out=True
            trace=error.stderr or b''
        last=None
        allowed={'open','socket-option','exist','attach','list','detach','close'}
        for line in trace.decode('ascii',errors='replace').splitlines():
            parts=line.split()
            if len(parts)==3 and parts[0] in allowed:last=parts[0]
        diagnostic=dict(operation='metadata',attempt=attempt,max_attempts=3,
                        cause='timeout',last_completed_phase=last)
        path=work/'local-rpc-diagnostic.json'
        retries=private_json(path).get('total_retries',0) if path.exists() else 0
        diagnostic['total_retries']=retries+int(attempt<3)
        atomic(path,diagnostic)
        if attempt==3:raise TimeoutError('Local Wnn metadata timed out after three read-only attempts')
        emit('local-rpc-retry',attempt=attempt,last_completed_phase=last)
        # target lock内から呼ばれる場合もあるため、ここでは入力idle待ちに入らない。
        until=time.monotonic()+1
        while time.monotonic()<until:
            cancel();time.sleep(min(.1,max(0,until-time.monotonic())))
    raise AssertionError('Unreachable metadata retry state')


def request_with_retry(client, operation, body, work, *, wait_idle=lambda:None):
    """Retry transient HTTP/transport failures at most 3 times with the same body/ID."""
    for attempt in range(1,4):
        cancel()
        try:
            return client.request(operation,body)
        except TransportError as error:
            details=dict(error.details,code=error.code,attempt=attempt,max_attempts=3)
            if error.http_status is not None:details['http_status']=error.http_status
            transient=retryable_failure(error)
            total=0
            diagnostic=work/'http-diagnostic.json'
            if diagnostic.exists():total=private_json(diagnostic).get('total_retries',0)
            # Rate limiting is a reason to yield the entire cycle. Local
            # safety checks still gate restoration of the other sync modes.
            defer=error.code=='http_status' and error.http_status==429
            if defer:details['max_attempts']=1
            if transient and not defer and attempt<3:total+=1
            details['total_retries']=total
            atomic(diagnostic,details)
            if not transient or defer or attempt==3:raise
            emit('http-retry',operation=operation,attempt=attempt,
                 stage=error.details.get('phase'),cause=error.details.get('cause'))
            # 待機中も親のEOF/期限を確認する。入力復帰時は次のHTTPを延期する。
            until=time.monotonic()+(2 if attempt==1 else 5)
            while time.monotonic()<until:
                cancel();time.sleep(min(0.1,max(0,until-time.monotonic())))
            wait_idle()


def failure_report(error, work):
    result=dict(status='failed',error_type=type(error).__name__,error=str(error),
                safe_to_restore=False,folder=str(work))
    if isinstance(error,PendingControlApplication):result['recovery_required']=True
    if isinstance(error,TransportError):
        result['http_failure']=dict(error.details,code=error.code)
        if error.http_status is not None:result['http_failure']['http_status']=error.http_status
    for filename,key in (('server-change.json','server_change'),('application-result.json','application_result'),('control-result.json','control_result'),('runtime-round.json','last_round'),('runtime-progress.json','current'),('http-diagnostic.json','last_http_failure'),('local-rpc-diagnostic.json','last_local_rpc_failure'),('recovery.json','recovery')):
        path=work/filename
        if path.exists():result[key]=private_json(path)
    path=work/'progress.json'
    if path.exists():
        progress=private_json(path,maximum=2097152)
        result['completed_dictionaries']=[]
        for row in progress['completed']:result['completed_dictionaries'].append(row['dictionary'])
    return result


def measured(function):
    """親と補助のCPUを区別する。wallは通信・入力延期も含む。"""
    wall=time.monotonic();cpu=time.process_time()
    child=resource.getrusage(resource.RUSAGE_CHILDREN)
    value=function()
    after=resource.getrusage(resource.RUSAGE_CHILDREN)
    return value,dict(wall_seconds=time.monotonic()-wall,worker_cpu_seconds=time.process_time()-cpu,
                      helper_cpu_seconds=max(0.0,(after.ru_utime+after.ru_stime)-(child.ru_utime+child.ru_stime)))


def existing_join(opened):
    """初回完了を検査するだけで、参加基準やDBを作成しない。"""
    join=opened['join']
    journal=join._read()
    if journal is None or journal['phase']!='ready':
        raise ValueError('Finish initial enrollment before maintenance')
    join._inputs(journal)
    database=join._database()
    if database['cursor']!=journal['targets']['count']:
        raise ValueError('Finish initial receive before maintenance')
    private_json(opened['observer'].root/'pilot-backup.json')
    return dict(received=0,complete=True,cursor=database['cursor'])


def configured_controls(store, config, name, opened, transport):
    """Opt-in only. An ordinary update never initializes state or starts HTTP."""
    marker=store.root/'controls-enabled.json'
    database=opened['observer'].root/'controls.sqlite3'
    if not marker.exists():
        if database.exists():
            raise ValueError('Control state exists without explicit activation; retained')
        return None
    record=private_json(marker,maximum=65536)
    if record != dict(control_version=1,profile=state_module.identity(config)):
        raise ValueError('Control activation belongs to another enrollment')
    from wnn_fixed_frequency_controls import Controls
    controls=Controls(opened['observer'],name)
    controls.attach(transport)
    return controls


class CatchUp:
    """Share a soft time budget across dictionaries. Never interrupt a write."""
    per_dictionary = 3

    def __init__(self, idle_now):
        self.idle_now = idle_now
        self.remaining = 6
        self.seconds = 20.0

    def allow(self, result, elapsed):
        # Only expand a fully committed page with actual outbound progress.
        # An incomplete application, held word or failed request is not a cue to retry.
        return (self.remaining > 0 and elapsed <= min(8.0, self.seconds)
                and self.seconds > 0 and result.get('phase') == 'complete'
                and result.get('status') == 'incomplete'
                and result.get('sent') == 8 and result.get('send_remaining', 0) > 0
                and self.idle_now())


def run_dictionary(store, config, password, work, name, binding, lock, group, validate,
                   *, round_limit=8, wait_idle=lambda:None, maintenance=False, catch_up=None):
    transport=Transport(bindings.selection(binding,name),work/'saved-snapshot',work/'scanner',validate,cancel=cancel)
    opened=store.open_attested(name,work/'scanner',lock,binding,transport,target_group=group)
    observer=opened['observer'];transfer=opened['transfer'];join=opened['join']
    controls=configured_controls(store,config,name,opened,transport)
    backup=observer.root/'pilot-backup.json'
    if maintenance:
        initial=existing_join(opened)
    elif not backup.exists():
        with locked(lock,gate=True,shared_group=group):
            transport.snapshot_to(work/(name+'.before.h'))
            shutil.copyfile(transport.selection['body'],work/(name+'.before.dic'))
            atomic(backup,dict(version=1,folder=str(work),body_sha256=hashlib.sha256((work/(name+'.before.dic')).read_bytes()).hexdigest(),
                               frequency_sha256=hashlib.sha256((work/(name+'.before.h')).read_bytes()).hexdigest()))
    if not maintenance:join.initialize()
    client=Client(config,password)
    def state(word):
        cancel()
        return request_with_retry(client,'state',dict(fixed_frequency_version=1,kind='state',word=word),work,wait_idle=wait_idle)
    def accept(body):
        cancel();return request_with_retry(client,'contributions',body,work,wait_idle=wait_idle)
    def fetch(after):
        cancel()
        return request_with_retry(client,'changes',dict(fixed_frequency_version=1,kind='changes',dictionary=name,
            dictionary_version=observer.pin['dictionary_version'],after=after,limit=8),work,wait_idle=wait_idle)
    application=state_module.initial.core.worker.module.Application(transfer,transport.validate)
    def fetch_controls(after):
        return request_with_retry(client,'controls',dict(control_version=1,dictionary=name,
            dictionary_version=observer.pin['dictionary_version'],after=after,limit=1),work,wait_idle=wait_idle)
    control_options={} if controls is None else dict(controls=controls,fetch_controls=fetch_controls)
    def require_control_recovery(result):
        if controls is not None and controls._intent() is not None:
            detail=result.get('controls') or result.get('control_recovery') or dict(
                status='pending',failure_stage=result.get('phase'),error_type=result.get('error'))
            atomic(work/'control-result.json',dict(dictionary=name,result=detail,round=result))
            raise PendingControlApplication('Pending control intent needs local recovery')
    rounds=[]
    # 有限回だけ実行。残件・通信失敗時は同じ通常記録から次回再開する。
    expand = maintenance and catch_up is not None
    for index in range(1 + catch_up.per_dictionary if expand else round_limit):
        if expand and index:
            if not catch_up.allow(result,timing['wall_seconds']):break
            catch_up.remaining -= 1
            extra_start=time.monotonic()
        else:
            wait_idle()
        emit('round',dictionary=name,number=index+1)
        atomic(work/'runtime-progress.json',dict(dictionary=name,round=index+1,phase='initial-receive',
               initial_complete=False,initial_cursor=join._database()['cursor']))
        cleaner=state_module.initial.core.checkpoint_module.Checkpoint(transfer)
        if cleaner.path.exists() and cleaner._json(cleaner.path).get('phase')!='complete':
            cleaner.run(check=cancel)
        recovered=state_module.initial.core.worker.run(application,transport)
        atomic(work/'application-result.json',dict(dictionary=name,result=recovered))
        if recovered['status']!='done':raise OSError('Pending application needs resume')
        if not maintenance:initial=join.receive(state)
        atomic(work/'runtime-progress.json',dict(dictionary=name,round=index+1,phase='exchange',
               initial_complete=initial['complete'],initial_cursor=initial.get('cursor')))
        result,timing=measured(lambda:state_module.initial.core.run(application,transport,accept,fetch,checkpoint_batches=1,check=cancel,**control_options))
        atomic(work/'runtime-round.json',dict(dictionary=name,round=result,timing=timing))
        rounds.append(dict(initial=initial,round=result,timing=timing))
        require_control_recovery(result)
        if expand and index:
            catch_up.seconds -= time.monotonic()-extra_start
        if maintenance:
            if not expand or index == catch_up.per_dictionary:break
        elif result['status']=='complete' and initial['complete']:break
    else:raise OSError('Bounded pilot needs another run')
    repeated=[]
    for index in range(0 if maintenance else 2):
        wait_idle();cancel()
        repeated.append(state_module.initial.core.run(application,transport,accept,fetch,checkpoint_batches=1,check=cancel,**control_options))
        require_control_recovery(repeated[-1])
        if repeated[-1]['status']!='complete':raise OSError('Repeated pilot needs resume')
    if controls is not None:
        stream,receipts=controls.receipts()
        if receipts:
            request_with_retry(client,'control-receipts',dict(control_version=1,
                epoch_id=config['epoch_id'],participant_id=config['participant_id'],source=config['source'],
                stream_id=stream,records=receipts),work,wait_idle=wait_idle)
            controls.reported(stream,receipts)
    validate()
    record=application._read()
    clean=(application._gate()[0]=='clear' and (record is None or record['phase']=='complete')
           and (controls is None or controls._intent() is None))
    if not clean:raise ValueError('Pending application retained')
    count=None
    for row in config['dictionaries']:
        if row['dictionary']==name:count=row['count']
    return dict(status='done',dictionary=name,words=count,rounds=rounds,repeated=repeated,
                daily_state=str(observer.root),safe_to_restore=True,backup=private_json(backup),
                participant_id=config['participant_id'],capture_id=config['capture_id'],
                request_count=transfer.request_count(),cycle_complete=result['status']=='complete')


def safe_after_read_failure(opened, names, lock, group, proofs):
    """通常workerを保持したまま、局所の書込未完了がないことだけを確認する。

    RPC・保存・gate解除・基準更新はしない。恒久エラーや不明なjournalは承認しない。
    各transportは通常処理のfinallyで終了済みであることが呼出側の前提。
    """
    try:
        if set(opened)!=set(names) or target_gate(lock,group)[0]!='clear':return False
        bindings.verify_files(proofs)
        for name in names:
            application=state_module.initial.core.worker.module.Application(opened[name]['transfer'],lambda:None)
            record=application._read()
            if record is not None and record['phase']!='complete':return False
            observer=opened[name]['observer']
            if (observer.root/'controls.sqlite3').exists():
                from wnn_fixed_frequency_controls import Controls
                if Controls(observer,name)._intent() is not None:return False
        bindings.verify_files(proofs)
        return target_gate(lock,group)[0]=='clear'
    except Exception:
        return False


def retryable_failure(error):
    if isinstance(error,TransportError):
        return ((error.code=='transport_error' and error.details.get('cause')!='SSLCertVerificationError')
                or (error.code=='http_status' and error.http_status in (408,429,502,503,504)))
    return isinstance(error,(PendingControlApplication,TimeoutError,ConnectionError,InterruptedError,subprocess.TimeoutExpired))


def verified_isolation(error, validate, process, opened, names, lock, group, proofs, identity=None):
    """Permit other modes to resume only after an independent local audit."""
    identity = identity or checker.identity
    rejected=isinstance(error,TransportError) and error.code=='http_status' and error.http_status in (401,403)
    if not rejected and not isinstance(error,state_module.initial.core.checkpoint_module.CheckpointReview):
        return None
    try:
        validate()
        if identity()!=process:return None
        if not safe_after_read_failure(opened,names,lock,group,proofs):return None
        if identity()!=process:return None
    except Exception:
        return None
    return 'authentication' if rejected else 'checkpoint'


class CatalogRotation:
    """Only scheduling position, independent of dictionary/learning baselines.

    The caller holds pilot-worker.lock. Advance after a completed dictionary,
    so frequent short sessions do not always restart at the first dictionary.
    """
    def __init__(self, root, profile_key, names):
        self.path=Path(root)/'catalog-rotation.json'
        self.key=profile_key;self.names=tuple(names);self.next=self.names[0]
        if self.path.exists():
            record=private_json(self.path,maximum=8192)
            if (set(record)!={'version','profile','next'} or record['version']!=1
                    or record['profile']!=self.key or record['next'] not in self.names):
                raise ValueError('Catalog rotation identity differs; retained')
            self.next=record['next']
    def order(self):
        start=self.names.index(self.next)
        return self.names[start:]+self.names[:start]
    def completed(self,name):
        if name!=self.next:raise ValueError('Catalog scheduling position changed')
        self.next=self.names[(self.names.index(name)+1)%len(self.names)]
        atomic(self.path,dict(version=1,profile=self.key,next=self.next))


def run(password,work,*,names=('special',),round_limit=8,wait_idle=lambda:None,maintenance=False,recovery_only=False,idle_now=None):
    if recovery_only and not maintenance:raise ValueError('Recovery-only requires existing enrollment')
    host=socket.gethostname()
    config=private_json(PROFILE_ROOT/host/'profile.json')
    if config['source']!=host or config['server_url']!='https://www.sakaki.works/wnn/sync/app.wsgi/' or config['auth_user']!='skk':
        raise ValueError('Known enrollment required')
    root=Path('/usr/local/lib/wnn/ja_JP/dic' if sys.platform.startswith('freebsd') else '/usr/share/wnn/ja_JP/dic')
    enrolled=set()
    for row in config['dictionaries']:enrolled.add(row['dictionary'])
    if not names or len(set(names))!=len(names) or not set(names)<=enrolled:
        raise ValueError('Distinct enrolled dictionary selection required')
    rows=bindings.catalog((ROOT/'wnn-dictionaries.tsv').read_text(),root,config['dictionaries'])
    compatibility=body_compatibility.reviewed(ROOT,root)
    proofs=bindings.files(rows,compatibility=compatibility)
    compatible_bodies=body_compatibility.bound_catalog(compatibility,rows,proofs)
    lock,group=target(root,host)
    emit('compiling')
    compile_helpers(work)
    def server_identity():
        if sys.platform.startswith('freebsd'):
            return checker.identity(work/'metadata')
        return checker.identity()
    process=server_identity()
    def verify_server():
        observed=server_identity()
        if observed!=process:
            if sys.platform.startswith('freebsd'):
                atomic(work/'server-change.json',dict(before=process,after=observed))
            raise ValueError('jserver generation changed')
    def inventory():
        return inventory_with_retry(work,rows,process)
    binding=inventory()
    def validate():
        if inventory()!=binding:raise ValueError('Live binding changed')
        # WSLのnative待受は開始/終了時に照合。途中は別のLinux process識別を検査する。
        if sys.platform.startswith('linux') and 'linux_process_observation' in process:
            observed=process['linux_process_observation']
            identity=checker.load('wnn-server-identity')
            proc=Path('/proc')
            if (identity.parse_stat((proc/str(observed['pid'])/'stat').read_text(),observed['pid'])!=observed['start_ticks']
                    or (proc/'sys/kernel/random/boot_id').read_text().strip()!=observed['boot_id']):
                raise ValueError('Linux jserver generation changed')
        else:
            verify_server()
    data=Path.home()/'.emacs.d/wnn-sync'
    if not maintenance:state_module.prepare(ROOT/host,data)
    store=state_module.Store(data,config,body_compatibilities=compatible_bodies)
    results=[]
    with locked(store.root/'pilot-worker.lock',create=True):
        opened_all={}
        if maintenance:
            # 全辞書を先に検査し、途中の欠落を初期化や書込で埋めない。
            for name in names:
                state_module.directory(store.root/'dictionaries'/name)
                transport=Transport(bindings.selection(binding,name),work/'saved-snapshot',work/'scanner',validate,cancel=cancel)
                opened_all[name]=store.open_attested(name,work/'scanner',lock,binding,transport,target_group=group)
                existing_join(opened_all[name])
        try:
            recovery=recover_catalog(store,config,work,names,binding,lock,group,validate)
            if recovery_only:
                validate()
                verify_server()
                if not safe_after_read_failure(opened_all,names,lock,group,proofs):
                    raise ValueError('Recovery is not terminal; journals retained')
                return dict(status='done',host=host,recovery_only=True,safe_to_restore=True,
                            recovered=recovery,new_writes=0,http_requests=0,same_server=True)
            rotation=None
            if maintenance and len(names)==26:
                key=hashlib.sha256(state_module.initial.obs.encoded(state_module.identity(config))).hexdigest()
                rotation=CatalogRotation(store.root,key,names)
            ordered=rotation.order() if rotation else names
            catch_up=CatchUp(idle_now) if DAILY and maintenance and idle_now is not None else None
            for name in ordered:
                wait_idle()
                emit('dictionary',dictionary=name,completed=len(results),total=len(names))
                result=run_dictionary(store,config,password,work,name,binding,lock,group,validate,
                                      round_limit=round_limit,wait_idle=wait_idle,maintenance=maintenance,catch_up=catch_up)
                results.append(result)
                if rotation:rotation.completed(name)
                atomic(work/'progress.json',dict(status='running',host=host,completed=results))
            validate()
            verify_server()
            bindings.verify_files(proofs)
        except BaseException as error:
            if maintenance and not recovery_only:
                isolated=verified_isolation(error,validate,process,opened_all,names,lock,group,proofs,server_identity)
                if isolated:
                    result=failure_report(error,work)
                    result.update(safe_to_restore=True,isolated=isolated,same_server=True,
                                  retryable=False,safety_scope='clear-target-and-terminal-local-write-journals')
                    return result
            if (maintenance and retryable_failure(error)
                    and safe_after_read_failure(opened_all,names,lock,group,proofs)):
                result=failure_report(error,work)
                result.update(safe_to_restore=True,retryable=True,
                              safety_scope='clear-target-and-terminal-local-write-journals')
                return result
            raise
    diagnostic=work/'http-diagnostic.json'
    retries=private_json(diagnostic).get('total_retries',0) if diagnostic.exists() else 0
    local_path=work/'local-rpc-diagnostic.json'
    local_retries=private_json(local_path).get('total_retries',0) if local_path.exists() else 0
    if names==('special',):
        return dict(results[0],host=host,same_server=True,automatic_sync_installed=False,http_retries=retries,
                    local_rpc_retries=local_retries,preflight_recovery=recovery)
    total=0
    for item in results:total+=item['words']
    return dict(status='done',host=host,dictionaries=results,words=total,
                safe_to_restore=True,same_server=True,automatic_sync_installed=False,
                participant_id=config['participant_id'],capture_id=config['capture_id'],http_retries=retries,local_rpc_retries=local_retries,preflight_recovery=recovery,
                maintenance=maintenance,cycle_complete=all(item['cycle_complete'] for item in results))


def main():
    work=Path(tempfile.mkdtemp(prefix='wnn-fixed-special-pilot-',dir=Path.home()/'tmp/codex'))
    try:
        secret=sys.stdin.buffer.readline(8193)
        if not secret.endswith(b'\n') or len(secret)>8192:raise ValueError('Bounded secret pipe required')
        password=json.loads(secret)['password']
        emit('started',folder=str(work))
        result=run(password,work)
    except BaseException as error:
        result=failure_report(error,work)
    atomic(work/'report.json',result)
    emit('finished',report=str(work/'report.json'),status=result['status'],safe_to_restore=result['safe_to_restore'])
    return 0 if result['status']=='done' else 1


if __name__=='__main__':
    if len(sys.argv)!=1:raise ValueError('No endpoint or write options accepted')
    raise SystemExit(main())
