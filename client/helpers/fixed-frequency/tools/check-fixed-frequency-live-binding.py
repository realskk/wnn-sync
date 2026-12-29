# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""現用構成の読取照合。辞書保存・頻度取得/更新・日常state操作は行わない。"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import wnn_fixed_frequency_binding as binding


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), HERE/(name+'.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def verify():
    manifest = json.loads((HERE/'manifest.json').read_text())
    actual = set()
    for path in HERE.rglob('*'):
        if path.is_file() and path.name not in ('manifest.json', 'README.org'):
            actual.add(str(path.relative_to(HERE)))
    if actual != set(manifest):
        raise ValueError('Bundle file list differs')
    for name, expected in manifest.items():
        path = HERE/name
        if path.is_symlink() or not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError('Bundle content differs')


def identity(metadata=None):
    helper = load('wnn-server-identity')
    if sys.platform.startswith('freebsd'):
        context = os.environ.copy()
        context.update(LC_ALL='C', TZ='UTC')
        result = subprocess.run(['sockstat','-4l','-p','22273'],capture_output=True,text=True,check=True,timeout=5)
        rows = []
        for line in result.stdout.splitlines()[1:]:
            row = line.split()
            if row:
                rows.append(row)
        if (len(rows) != 1 or rows[0][1] != 'jserver'
                or rows[0][5] not in ('127.0.0.1:22273','*:22273')):
            raise ValueError('Known jserver listener required')
        pid = int(rows[0][2])
        # Daily workers have a verified native helper. Standalone checks
        # can run before compilation and must never accept ps placeholders.
        command = ([str(metadata), '--server-start', str(pid)] if metadata is not None
                   else ['ps','-p',str(pid),'-o','lstart='])
        result = subprocess.run(command,env=context,capture_output=True,text=True,timeout=5)
        if metadata is not None and result.returncode == 3:
            raise OSError('Temporary jserver start time lookup failure')
        result.check_returncode()
        started = result.stdout.strip()
        if started in ('', '-'):
            raise OSError('jserver start time unavailable')
        if len(started) != 24 or not started.isascii() or not started.isprintable():
            raise ValueError('Invalid jserver start time')
        # Parse the numeric part independently of the Python process locale.
        month = 'Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec'.split().index(started[4:7])+1
        time.strptime(str(month)+started[7:], '%m %d %H:%M:%S %Y')
        return dict(platform='freebsd', pid=pid, started=started, address=rows[0][5])
    if sys.platform.startswith('linux'):
        result = subprocess.run(['ps','-C','jserver','-o','pid='],capture_output=True,text=True,check=True,timeout=5)
        pids = result.stdout.split()
        if len(pids) != 1:
            raise ValueError('One existing jserver required')
        pid = int(pids[0])
        kernel = Path('/proc/sys/kernel/osrelease').read_text().lower()
        if 'microsoft' in kernel and 'wsl2' not in kernel and 'microsoft-standard' not in kernel:
            return helper.wsl1(pid)
        return helper.linux(pid,22273,require_loopback=False)
    raise ValueError('Unsupported host')


def run(folder):
    host = socket.gethostname()
    if host not in ('mari.bpsinc.jp','DESKTOP-D6GDOJD','skk-X13') or os.geteuid() == 0:
        raise ValueError('Known ordinary-user host required')
    report = dict(version=1,host=host,status='preparing',scope='live-binding-inventory-and-headers-only',
                  saved=False,frequency_payload_read=False,frequency_changed=False,
                  daily_state_changed=False,http=False,automatic_sync_changed=False,samples=[])
    try:
        configuration = json.loads((HERE/'profiles'/ (host+'.json')).read_text())
        if configuration['source'] != host:
            raise ValueError('Source differs')
        root = Path('/usr/local/lib/wnn/ja_JP/dic' if sys.platform.startswith('freebsd') else '/usr/share/wnn/ja_JP/dic')
        rows = binding.catalog((HERE/'wnn-dictionaries.tsv').read_text(),root,configuration['dictionaries'])
        compiler = shutil.which('cc')
        if not compiler:
            raise ValueError('C compiler required')
        command = [compiler,'-O2','-std=c11','-Wall','-Wextra','-Werror',
                   '-DWNN_METADATA_LOCAL_READ_ONLY','-DWNN_METADATA_NO_DELAY']
        if sys.platform.startswith('freebsd'):
            command += ['-I/usr/local/include','-L/usr/local/lib']
        command += [str(HERE/'fixed-frequency-metadata.c'),'-o',str(folder/'inventory'),'-lwnn']
        if sys.platform.startswith('freebsd'):
            command += ['-lcrypt']
        result = subprocess.run(command,capture_output=True,timeout=60)
        (folder/'compile.log').write_bytes(result.stdout+result.stderr)
        if result.returncode:
            raise ValueError('Compile failed; see compile.log')
        print('固定26辞書の版と本体/外部頻度ヘッダを照合します。',flush=True)
        proofs = binding.files(rows)
        before = identity()
        values = []
        for index in range(3):
            started = time.monotonic()
            result = subprocess.run([str(folder/'inventory'),'127.0.0.1:0','skk','skkR'],capture_output=True,timeout=12)
            if result.returncode or len(result.stdout) > 131072:
                (folder/'inventory.stderr').write_bytes(result.stderr[:8192])
                raise ValueError('Inventory failed; see inventory.stderr')
            raw = json.loads(result.stdout)
            value = binding.attest(raw,rows,before)
            values.append(value)
            report['samples'].append(dict(seconds=time.monotonic()-started,
                stable_sha256=binding.digest(value['stable']),session_sha256=binding.digest(value['session'])))
            print('%d/3: 正逆27辞書・固定26辞書の版/語数/頻度接続が一致' % (index+1),flush=True)
        after = identity()
        if before != after or any(value != values[0] for value in values):
            raise ValueError('Server or inventory changed during inspection')
        binding.verify_files(proofs)
        # 再起動の模擬判定のみ。現用jserverを再起動しない。
        previous = json.loads(json.dumps(values[0]))
        previous['session']['process'] = dict(previous['session']['process'], simulated_restart=True)
        decisions = dict(unchanged=binding.transition(values[0],values[0],application_phase=None,target_clear=True,checkpoint_complete=True),
                         restart=binding.transition(previous,values[0],application_phase='complete',target_clear=True,checkpoint_complete=True),
                         uncertain_write=binding.transition(previous,values[0],application_phase='writing',target_clear=False,checkpoint_complete=True))
        report.update(status='done',dictionaries=26,words=sum(row['count'] for row in rows if row['fixed']),
                      body_hashes=26,same_server=True,binding=values[0],restart_policy=decisions,
                      note='No durable pin rewrite. Process and inventory observations are bounded snapshots, not a continuous lease.')
    except (OSError,ValueError,KeyError,TypeError,subprocess.SubprocessError) as error:
        report.update(status='failed',error_type=type(error).__name__,error=str(error))
    path = folder/'report.json'
    path.write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
    path.chmod(0o600)
    print('現用固定辞書の接続照合: %s / 記録: %s' % (report['status'],path),flush=True)
    print('保存・頻度値の取得/更新・HTTP・設定・自動同期・日常記録の変更は行っていません。')
    print('結果送付:')
    print('scp %s skk@www.sakaki.works:/exp/home/skk/tmp/codex/wnn-fixed-binding-incoming-20261208/%s-%s.json' % (path,host,folder.name))
    return report


if __name__ == '__main__':
    if len(sys.argv) != 1:
        raise ValueError('No write or endpoint options available')
    verify()
    base = Path.home()/'tmp/codex'
    base.mkdir(parents=True,exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix='wnn-fixed-binding-',dir=base))
    sys.exit(0 if run(folder)['status'] == 'done' else 1)
