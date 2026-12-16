# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""固定頻度の永続観測。明示した保存先・helper・接続証拠を使う共通処理。"""
from contextlib import contextmanager
from pathlib import Path
import fcntl
import hashlib
import json
import os
import stat
import subprocess
import tempfile
import uuid


class ReviewRequired(ValueError):
    pass


class Busy(ReviewRequired):
    pass


def encoded(value):
    return (json.dumps(value, sort_keys=True, separators=(',', ':'))+'\n').encode()


def signature(st):
    return [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns]


def regular(path):
    fd = os.open(path, os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        os.close(fd)
        raise ReviewRequired('Regular file required')
    return fd


@contextmanager
def locked(path, create=False, gate=False, *, shared_group=None):
    fd = os.open(path, os.O_RDWR|os.O_NOFOLLOW|os.O_NONBLOCK|(os.O_CREAT if create else 0), 0o600)
    try:
        st = os.fstat(fd)
        mode=stat.S_IMODE(st.st_mode)
        private=mode==0o600
        shared=(type(shared_group) is int and shared_group>=0 and mode==0o660 and st.st_gid==shared_group)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_uid != os.geteuid() or not (private or shared):
            raise ReviewRequired('Trusted private or explicitly shared lock required')
        try:
            fcntl.flock(fd, fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise Busy('Another cooperating process holds the lock') from error
        def verify():
            current=os.lstat(path)
            if current.st_dev != st.st_dev or current.st_ino != st.st_ino or current.st_nlink != 1 or current.st_uid != st.st_uid or stat.S_IMODE(current.st_mode)!=mode or current.st_gid!=st.st_gid:
                raise ReviewRequired('Lock identity changed')
            if gate:
                data=os.pread(fd,39,0)
                if data:
                    if len(data)!=38 or data[:1]!=b'C' or data[-1:]!=b'\n':
                        raise ReviewRequired('Target gate is blocked or corrupt')
                    try:
                        token=uuid.UUID(data[1:-1].decode())
                    except (ValueError,UnicodeError) as error:
                        raise ReviewRequired('Invalid gate token') from error
                    if token.version!=4 or str(token).encode()!=data[1:-1]:
                        raise ReviewRequired('Invalid gate token')
        verify()
        yield verify
    finally:
        os.close(fd)


def target_locked(observation, *, gate=False):
    return locked(observation.target_lock, gate=gate, shared_group=getattr(observation,'target_group',None))


class Observer:
    def __init__(self, root, helper, target_lock, pin, *, temporary_root=None, snapshot_receiver=None, target_group=None, body_compatibility=None):
        # 通常用は明示準備した保存先だけを開く。ここではディレクトリを作らない。
        raw = Path(root)
        if not raw.is_absolute() or raw.is_symlink():
            raise ReviewRequired('Explicit local observation directory required')
        self.root = raw.resolve(strict=True)
        st = self.root.stat()
        if st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) != 0o700:
            raise ReviewRequired('Owned private observation directory required')
        self.helper = str(helper)
        self.target_lock = Path(target_lock)
        self.pin = dict(pin)
        self.target_group = target_group
        self.snapshot_receiver = snapshot_receiver
        self.body_compatibility = body_compatibility
        self.snapshot_filter = None
        self.disabled_serials = lambda: ()
        self.temporary_root = self.root if temporary_root is None else Path(temporary_root)
        self._body_signature = None
        self.body_hash_checks = 0
        self.body_cache_hits = 0
        self.blobs_read = 0

    def _stage(self, name, data):
        with (self.root/name).open('xb') as stream:
            stream.write(data);stream.flush();os.fsync(stream.fileno())
        return {'file':name,'length':len(data),'sha256':hashlib.sha256(data).hexdigest()}

    def _read(self, ref):
        name=ref['file']
        if Path(name).name!=name:
            raise ReviewRequired('Invalid immutable reference')
        fd=regular(self.root/name)
        with os.fdopen(fd,'rb') as stream:
            data=stream.read(ref['length']+1)
        self.blobs_read+=1
        if len(data)!=ref['length'] or hashlib.sha256(data).hexdigest()!=ref['sha256']:
            raise ReviewRequired('Immutable blob changed')
        return data

    def _sync(self):
        fd=os.open(self.root,os.O_RDONLY|os.O_DIRECTORY)
        try:os.fsync(fd)
        finally:os.close(fd)

    def _publish(self,state,checkpoint):
        ref=self._stage(uuid.uuid4().hex+'.json',encoded(state))
        self._sync();checkpoint('before-publish')
        os.replace(self.root/ref['file'],self.root/'current.json')
        checkpoint('after-publish');self._sync();checkpoint('after-directory-sync')

    def _cached_version(self, current):
        # キャッシュは基準とは別。壊れていても基準を初期化せず、本体を再検証する。
        path = self.root/'body-version.json'
        try:
            fd = regular(path)
        except FileNotFoundError:
            return False
        with os.fdopen(fd, 'rb') as stream:
            st = os.fstat(stream.fileno())
            if st.st_uid != os.geteuid() or st.st_nlink != 1 or stat.S_IMODE(st.st_mode) != 0o600:
                raise ReviewRequired('Private version cache required')
            data = stream.read(8193)
            if len(data) > 8192:
                return False
            try:
                record = json.loads(data)
            except (ValueError, UnicodeError):
                return False
        expected = {'version': 1, 'body': self.pin['body'],
                    'dictionary_version': self.pin['dictionary_version'],
                    'signature': current}
        if self.body_compatibility is not None:
            expected['compatibility'] = self.body_compatibility.cache_identity()
        return record == expected

    def _cache_version(self, current):
        record = {'version': 1, 'body': self.pin['body'],
                  'dictionary_version': self.pin['dictionary_version'],
                  'signature': current}
        if self.body_compatibility is not None:
            record['compatibility'] = self.body_compatibility.cache_identity()
        fd, name = tempfile.mkstemp(prefix='version-', dir=self.root)
        try:
            with os.fdopen(fd, 'wb') as stream:
                stream.write(encoded(record)); stream.flush(); os.fsync(stream.fileno())
            os.replace(name, self.root/'body-version.json')
            self._sync()
        finally:
            if os.path.exists(name):
                os.unlink(name)

    def _version(self):
        if self.body_compatibility is not None:
            if (self.body_compatibility.body != self.pin['body']
                    or self.body_compatibility.sharing_version != self.pin['dictionary_version']):
                raise ReviewRequired('Compatibility proof belongs to another observation')
            try:
                self.body_compatibility.verify_current()
            except ValueError as error:
                raise ReviewRequired('Compatibility POS/grammar/body changed') from error
        fd = regular(self.pin['body'])
        verified = False
        with os.fdopen(fd, 'rb') as stream:
            before = signature(os.fstat(stream.fileno()))
            if before != self._body_signature:
                if self._cached_version(before):
                    self.body_cache_hits += 1
                else:
                    stream.seek(128)
                    value = hashlib.file_digest(stream, 'sha256').hexdigest()
                    self.body_hash_checks += 1
                    if value != self.pin['dictionary_version'] and self.body_compatibility is not None:
                        try:
                            value = self.body_compatibility.resolve(value)
                        except ValueError as error:
                            raise ReviewRequired('Unapproved compatible dictionary') from error
                    if value != self.pin['dictionary_version']:
                        raise ReviewRequired('Pinned dictionary content changed')
                    verified = True
                if before != signature(os.fstat(stream.fileno())):
                    raise ReviewRequired('Dictionary changed during verification')
            if signature(os.stat(self.pin['body'], follow_symlinks=False)) != before:
                raise ReviewRequired('Dictionary path changed')
            if verified:
                self._cache_version(before)
            self._body_signature = before

    def _maintenance(self):
        # SQLiteとmanifestを別々に確定する間は、通常処理から進めない。
        path = self.root/'checkpoint-current.json'
        try:
            fd = regular(path)
        except FileNotFoundError:
            return
        with os.fdopen(fd, 'rb') as stream:
            data = stream.read(1048577)
        if len(data) > 1048576:
            raise ReviewRequired('Oversized checkpoint journal')
        record = json.loads(data)
        if (record.get('version') != 1 or record.get('pin') != self.pin
                or record.get('phase') != 'complete'):
            raise ReviewRequired('Recover the observation checkpoint first')

    def _state(self):
        self._maintenance()
        fd=regular(self.root/'current.json')
        with os.fdopen(fd,'rb') as stream:
            data=stream.read(65537)
        if len(data)>65536:
            raise ReviewRequired('Oversized manifest')
        state=json.loads(data)
        if state['version']!=2 or state['pin']!=self.pin:
            raise ReviewRequired('Dictionary or connection pin changed')
        self._read(state['reference'])  # bulk C-backed SHA, no Python per-byte loop
        if state['head']:
            head=json.loads(self._read(state['head']))
            if head['dictionary_version']!=self.pin['dictionary_version'] or head['to_generation']!=state['generation']:
                raise ReviewRequired('Queue head mismatch')
        return state

    def _call(self,*args):
        if args and args[0]=='receive' and self.snapshot_receiver is not None:
            return self.snapshot_receiver(Path(args[4]))
        r=subprocess.run([self.helper,*map(str,args)],capture_output=True,timeout=35)
        if r.returncode:
            raise ReviewRequired(r.stderr.decode(errors='replace'))
        return json.loads(r.stdout)

    @contextmanager
    def prepare(self, initialize=False, checkpoint=lambda _: None):
        """Hold locks and a private snapshot until the caller approves publication.

        Leaving this context without commit does not advance the baseline.
        The caller must check its main connection while this context is held.
        """
        with target_locked(self, gate=True) as verify_target:
            with locked(self.root/'observation.lock', create=True) as verify_store:
                self._maintenance()
                self._version()
                path = self.root/'current.json'
                if path.exists() or path.is_symlink():
                    if initialize:
                        raise ReviewRequired('Already initialized')
                    state = self._state()
                    if state['pending_count'] >= 1024:
                        raise ReviewRequired('Consume the pending queue first')
                    baseline = self.root/state['reference']['file']
                elif initialize:
                    state = None
                    baseline = '-'
                else:
                    raise ReviewRequired('Explicit initialization is required')
                with tempfile.TemporaryDirectory(prefix='fetch-', dir=self.temporary_root) as work:
                    raw = Path(work)/'frequency.h'
                    normal = Path(work)/'normalized.bin'
                    arguments = []
                    if 'server_body_name' in self.pin:
                        arguments.append(self.pin['server_body_name'])
                    self._call('receive', self.pin['endpoint'], self.pin['environment'],
                               self.pin['body'], raw, *arguments)
                    if self.snapshot_filter is not None:
                        self.snapshot_filter(raw)
                    result = self._call('scan-changed', self.pin['body'], raw, baseline, normal)
                    data = None
                    if state is None or result['rows']:
                        data = normal.read_bytes()
                        if len(data) != result['count'] or not result['output_created']:
                            raise ReviewRequired('Incomplete normalized output')
                    elif normal.exists():
                        raise ReviewRequired('Unexpected unchanged output')
                    prepared = Prepared(self, state, result, data, verify_target,
                                        verify_store, checkpoint)
                    try:
                        prepared.validate()
                        yield prepared
                    finally:
                        prepared.active = False

    def observe(self, initialize=False, checkpoint=lambda _: None):
        # Existing standalone experiments retain their original interface.
        with self.prepare(initialize, checkpoint) as prepared:
            return prepared.commit()


class Prepared:
    """A single-use snapshot whose lifetime is limited to held locks."""
    def __init__(self, observer, state, result, data, target, store, checkpoint):
        self.observer = observer
        self.state = state
        self.result = result
        self.data = data
        self.verify_target = target
        self.verify_store = store
        self.checkpoint = checkpoint
        self.active = True
        self.committed = False

    def validate(self):
        if not self.active or self.committed:
            raise ReviewRequired('Prepared snapshot is no longer available')
        self.verify_target()
        self.verify_store()
        self.observer._version()
        path = self.observer.root/'current.json'
        if self.state is None:
            if path.exists() or path.is_symlink():
                raise ReviewRequired('Observation initialized during acquisition')
        else:
            fd = regular(path)
            with os.fdopen(fd, 'rb') as stream:
                latest = stream.read(65537)
            if latest != encoded(self.state):
                raise ReviewRequired('Observation generation changed')

    def commit(self):
        self.validate()
        worker = self.observer
        state = self.state
        result = self.result
        # A failed commit attempt cannot be blindly retried, even after publication.
        self.committed = True
        if state is not None and not result['rows']:
            return {'status': 'unchanged', 'count': result['count'],
                    'generation': state['generation']}
        generation = uuid.uuid4().hex
        reference = worker._stage(generation+'.bin', self.data)
        self.checkpoint('reference-written')
        if state is None:
            new = {'version': 2, 'pin': worker.pin, 'generation': generation,
                   'reference': reference, 'head': None, 'pending_count': 0}
        else:
            batch = {'id': str(uuid.uuid4()),
                     'dictionary_version': worker.pin['dictionary_version'],
                     'from_generation': state['generation'], 'to_generation': generation,
                     'previous': state['head'], 'rows': result['rows']}
            head = worker._stage(generation+'.batch.json', encoded(batch))
            self.checkpoint('batch-written')
            new = dict(state, generation=generation, reference=reference, head=head,
                       pending_count=state['pending_count']+1)
        self.verify_target()
        self.verify_store()
        worker._version()
        # Recheck the index after staging too, without resetting committed state.
        path = worker.root/'current.json'
        if state is None:
            if path.exists() or path.is_symlink():
                raise ReviewRequired('Observation initialized during staging')
        else:
            fd = regular(path)
            with os.fdopen(fd, 'rb') as stream:
                latest = stream.read(65537)
            if latest != encoded(state):
                raise ReviewRequired('Observation generation changed during staging')
        worker._publish(new, self.checkpoint)
        return {'status': 'initialized' if state is None else 'recorded',
                'count': result['count'], 'changes': len(result['rows']),
                'generation': generation}
