# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""通常配置の参加基準と既存観測/反映形式を接続。RPC・HTTP・タイマーは開始しない。"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from wnn_fixed_frequency_client import private_json, profile
from wnn_fixed_frequency_observation import Observer, ReviewRequired, signature

spec = importlib.util.spec_from_file_location('normal_state_initial_join', HERE/'fixed-frequency-initial-join.py')
initial = importlib.util.module_from_spec(spec)
spec.loader.exec_module(initial)


def directory(path, *, private=True):
    path = Path(path)
    if not path.is_absolute() or path.is_symlink():
        raise ReviewRequired('Explicit local directory required')
    st = path.stat()
    mode=stat.S_IMODE(st.st_mode)
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid() or (mode != 0o700 if private else bool(mode & 0o022)):
        raise ReviewRequired('Owned private directory required')
    return path.resolve()


def identity(configuration):
    result = dict(profile(configuration))
    del result['timeout']
    return result


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write(path, data):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'wb') as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())


def array(path, count, digest):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        st = os.fstat(stream.fileno())
        if (not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid()
                or st.st_nlink != 1 or stat.S_IMODE(st.st_mode) != 0o600 or st.st_size != count):
            raise ReviewRequired('Owned captured array required')
        data = stream.read(count+1)
        if signature(os.fstat(stream.fileno())) != signature(st):
            raise ReviewRequired('Captured array changed')
    if (signature(path.lstat()) != signature(st) or len(data) != count
            or hashlib.sha256(data).hexdigest() != digest or data.translate(None, bytes(range(127)))):
        raise ReviewRequired('Captured array differs')
    return data


def record(configuration, origins):
    if (not isinstance(origins, dict) or set(origins) != {'version','source','capture_id','epoch_id','participant_id','dictionaries'}
            or type(origins['version']) is not int or origins['version'] != 1):
        raise ReviewRequired('Explicit origin record required')
    for key in ('source','capture_id','epoch_id','participant_id'):
        if origins[key] != configuration[key]:
            raise ReviewRequired('Origin participant identity differs')
    catalog = {}
    for row in configuration['dictionaries']:
        catalog[row['dictionary']] = row
    rows = origins['dictionaries']
    if not isinstance(rows,list) or len(rows) != len(catalog):
        raise ReviewRequired('Origin catalog differs')
    names = set()
    for row in rows:
        if not isinstance(row,dict) or set(row) != {'dictionary','dictionary_version','count','capture_file','capture_sha256','base_file','base_sha256'}:
            raise ReviewRequired('Origin row differs')
        name = row['dictionary']
        expected = catalog.get(name)
        if (name in names or expected is None or row['dictionary_version'] != expected['dictionary_version']
                or type(row['count']) is not int or row['count'] != expected['count']
                or row['capture_file'] != 'origins/'+name+'.bin' or row['base_file'] != 'base/'+name+'.bin'):
            raise ReviewRequired('Origin dictionary binding differs')
        names.add(name)
        for key in ('capture_sha256','base_sha256'):
            if not isinstance(row[key],str) or not re.fullmatch('[0-9a-f]{64}',row[key]):
                raise ReviewRequired('Origin hash required')
    return dict(version=1, identity=identity(configuration), inputs=rows)


def prepare(bundle, data_root, checkpoint=lambda _:None):
    """元の捕捉基準を通常配置へコピーするだけ。観測基準の初期化は別途行う。"""
    bundle = directory(Path(bundle).absolute())
    parent = directory(Path(data_root).absolute(),private=False)
    configuration = profile(private_json(bundle/'profile.json'))
    expected = record(configuration, private_json(bundle/'origins.json'))
    destination = parent/'fixed-frequency'
    if destination.exists() or destination.is_symlink():
        store = Store(parent, configuration)
        if store.record != expected:
            raise ReviewRequired('Keep existing state; enrollment inputs differ')
        store.verify_inputs()
        return dict(status='retained', root=str(destination))
    stage = Path(tempfile.mkdtemp(prefix='wnn-fixed-state-stage-', dir=Path.home()/'tmp/codex'))
    if stage.stat().st_dev != parent.stat().st_dev:
        raise ReviewRequired('Same filesystem required for atomic initial state placement')
    for prefix in ('origins','base','dictionaries'):
        (stage/prefix).mkdir(mode=0o700)
    for row in expected['inputs']:
        for file_key, hash_key in (('capture_file','capture_sha256'),('base_file','base_sha256')):
            path = bundle/row[file_key]
            directory(path.parent)
            write(stage/row[file_key], array(path,row['count'],row[hash_key]))
    write(stage/'store.json', (json.dumps(expected,sort_keys=True,indent=2)+'\n').encode())
    for path in (stage/'origins',stage/'base',stage/'dictionaries',stage):
        sync_directory(path)
    checkpoint('before-state-publication')
    lock = parent/'fixed-frequency.install.lock'
    # 常設flockを使う。プロセス終了時はOSが解放し、古い停止印を削除する必要がない。
    with initial.obs.locked(lock, create=True):
        if destination.exists() or destination.is_symlink():
            raise ReviewRequired('Initial state appeared before publication')
        checkpoint('state-publication-locked')
        os.rename(stage,destination)
        sync_directory(parent)
        checkpoint('after-state-publication')
    return dict(status='prepared',root=str(destination))


class Store:
    def __init__(self, data_root, configuration, *, body_compatibilities=None):
        self.parent = directory(Path(data_root).absolute(),private=False)
        self.root = directory(self.parent/'fixed-frequency')
        self.record = private_json(self.root/'store.json')
        if (set(self.record) != {'version','identity','inputs'} or self.record['version'] != 1
                or type(self.record['version']) is not int or self.record['identity'] != identity(configuration)):
            raise ReviewRequired('Normal state belongs to another enrollment')
        self.configuration = dict(configuration)
        self.body_compatibilities = dict(body_compatibilities or {})
        self.rows = {}
        # 同じ検証器で、通常配置から読んだ相対パスも確認する。
        origins = dict(version=1,source=configuration['source'],capture_id=configuration['capture_id'],
                       epoch_id=configuration['epoch_id'],participant_id=configuration['participant_id'],
                       dictionaries=self.record['inputs'])
        record(configuration,origins)
        for row in self.record['inputs']:
            self.rows[row['dictionary']] = row

    def verify_inputs(self):
        for row in self.rows.values():
            for file_key,hash_key in (('capture_file','capture_sha256'),('base_file','base_sha256')):
                path = self.root/row[file_key]
                directory(path.parent)
                array(path,row['count'],row[hash_key])

    def descriptor(self, value, version):
        if not isinstance(value,dict) or set(value) != {'path','count','sha256','dictionary_version'}:
            raise ReviewRequired('Normal input descriptor required')
        path = Path(value['path'])
        for row in self.rows.values():
            if version == row['dictionary_version']:
                for file_key,hash_key in (('capture_file','capture_sha256'),('base_file','base_sha256')):
                    if value == dict(path=str(self.root/row[file_key]),count=row['count'],sha256=row[hash_key],dictionary_version=version):
                        directory(path.parent)
                        initial.proof(path)
                        return dict(value)
        raise ReviewRequired('Input is outside the enrolled normal state')

    def open_dictionary(self, name, helper, target_lock, pin):
        row = self.rows.get(name)
        if row is None or pin.get('dictionary_version') != row['dictionary_version']:
            raise ReviewRequired('Enrolled fixed dictionary required')
        required = {'body','dictionary_version','endpoint','environment','server_pid'}
        if (set(pin) not in (required, required | {'server_body_name'})
                or not isinstance(pin['body'],str) or not Path(pin['body']).is_absolute()
                or type(pin['server_pid']) is not int or pin['server_pid'] <= 0
                or not isinstance(pin['environment'],str) or not 0 < len(pin['environment']) < 32
                or any(ord(c)<32 for c in pin['environment'])
                or not isinstance(pin['endpoint'],str) or not re.fullmatch(r'127\.0\.0\.1:[0-9]{1,5}',pin['endpoint'])
                or int(pin['endpoint'].split(':')[1]) > 43262 or not Path(target_lock).is_absolute()):
            raise ReviewRequired('Explicit bounded local connection pin required')
        return self._open(name,helper,target_lock,pin)

    def open_attested(self,name,helper,target_lock,binding,transport,*,target_group=None):
        """未導入の通常形式。永続pinは辞書構成だけ、process/数値IDは毎回再照合する。"""
        import wnn_fixed_frequency_binding as bindings
        selected=bindings.selection(binding,name,environment=transport.selection['environment'],private_test=transport.private_test is True)
        if selected != transport.selection or str(helper)!=transport.scanner:
            raise ReviewRequired('Snapshot transport differs from attested selection')
        enrolled={}
        for row in binding['stable']['dictionaries']:
            if row['fixed']:enrolled[row['dictionary']]=row
        if set(enrolled)!=set(self.rows):
            raise ReviewRequired('Complete enrolled binding required')
        for key,row in self.rows.items():
            if (enrolled[key]['dictionary_version']!=row['dictionary_version']
                    or enrolled[key]['count']!=row['count']):
                raise ReviewRequired('Enrolled binding content differs')
        pin=dict(identity_kind='stable-binding-v1',body=selected['body'],frequency=selected['frequency'],
                 dictionary_version=self.rows[name]['dictionary_version'],endpoint=selected['endpoint'],
                 environment=selected['environment'],configuration_sha256=bindings.digest(binding['stable']))
        return self._open(name,helper,target_lock,pin,snapshot_receiver=transport.snapshot_to,target_group=target_group)

    def _open(self,name,helper,target_lock,pin,*,snapshot_receiver=None,target_group=None):
        row=self.rows[name]
        helper = Path(helper)
        st = helper.lstat()
        if (not helper.is_absolute() or not stat.S_ISREG(st.st_mode) or st.st_uid not in (0,os.geteuid())
                or st.st_mode & 0o022 or not os.access(helper,os.X_OK)):
            raise ReviewRequired('Explicit trusted snapshot helper required')
        if target_group is None:
            initial.proof(Path(target_lock))
        else:
            with initial.obs.locked(Path(target_lock),shared_group=target_group):pass
        parent = directory(self.root/'dictionaries')
        root = parent/name
        if root.is_symlink():
            raise ReviewRequired('Dictionary state must not be a symlink')
        root.mkdir(mode=0o700,exist_ok=True)
        directory(root)
        observer = Observer(root,helper,target_lock,pin,temporary_root=Path.home()/'tmp/codex',snapshot_receiver=snapshot_receiver,target_group=target_group,body_compatibility=self.body_compatibilities.get(name))
        sharing = dict(dictionary=name,dictionary_version=row['dictionary_version'],
                       epoch_id=self.configuration['epoch_id'],participant_id=self.configuration['participant_id'],
                       source=self.configuration['source'])
        transfer = initial.core.worker.module.legacy.transfer_module.Transfer(observer,sharing)
        capture = dict(path=str(self.root/row['capture_file']),count=row['count'],sha256=row['capture_sha256'],dictionary_version=row['dictionary_version'])
        candidate = dict(path=str(self.root/row['base_file']),count=row['count'],sha256=row['base_sha256'],dictionary_version=row['dictionary_version'])
        join = initial.Join(transfer,self.configuration['capture_id'],capture,candidate,descriptor_validator=self.descriptor)
        return dict(observer=observer,transfer=transfer,join=join)
