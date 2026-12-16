# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""統合クライアントの検証・コンパイル・コード公開。辞書RPC/HTTPは実行しない。"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import uuid

BUNDLE = Path(__file__).resolve().parents[2]


def load(path):
    spec = importlib.util.spec_from_file_location('unified_' + uuid.uuid4().hex, path)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def files(root):
    result = {}
    for path in sorted(root.rglob('*')):
        if path.is_symlink():
            raise ValueError('Symlink in code tree: ' + str(path))
        if path.is_file():
            result[str(path.relative_to(root))] = digest(path)
        elif not path.is_dir():
            raise ValueError('Non-regular code tree entry')
    return result


def verify(root, manifest='manifest.json'):
    record = json.loads((root / manifest).read_text())
    actual = files(root)
    actual.pop(manifest)
    if actual != record['files']:
        raise ValueError('Package inventory differs: ' + str(root))
    return record


def prepare(bundle, destination, emacs, log):
    record = verify(bundle)
    if record['kind'] != 'wnn-sync-unified-client' or record['version'] != 1:
        raise ValueError('Unified client package required')
    if record['contains_host_state'] is not False:
        raise ValueError('Code-only package required')
    shutil.copytree(bundle, destination, dirs_exist_ok=False)
    runtime = destination / 'helpers/fixed-frequency'
    pilot = load(runtime / 'tools/fixed-frequency-special-pilot.py')
    compile_work = log / 'compile'
    compile_work.mkdir()
    pilot.compile_helpers(compile_work)
    (runtime / 'bin').mkdir()
    for name in ('saved-snapshot', 'scanner', 'metadata'):
        shutil.copyfile(compile_work / name, runtime / 'bin' / name)
        (runtime / 'bin' / name).chmod(0o700)
    audit = destination / 'helpers/ud-audit'
    if audit.is_dir():
        load(audit / 'build.py').build(audit)
    runtime_files = files(runtime)
    runtime_files.pop('manifest.json')
    (runtime / 'manifest.json').write_text(json.dumps(dict(version=1, files=runtime_files), indent=2) + '\n')
    script = log / 'compile.el'
    text = '(setq native-comp-jit-compilation nil byte-compile-error-on-warn t)\n'
    text += "(add-to-list 'load-path " + json.dumps(str(destination)) + ')\n'
    for name in record['modules'] + record.get('batch_modules', []):
        text += '(unless (byte-compile-file ' + json.dumps(str(destination / (name + '.el'))) + ') (error "Compilation failed"))\n'
    script.write_text(text)
    result = subprocess.run([emacs, '-Q', '--batch', '-l', str(script)], capture_output=True, timeout=180)
    (log / 'compile.log').write_bytes(result.stdout + result.stderr)
    if result.returncode:
        raise ValueError('Compilation failed: ' + str(log / 'compile.log'))
    inventory = files(destination)
    inventory.pop('manifest.json')
    record['files'] = inventory
    record['compiled_locally'] = True
    (destination / 'manifest.json').write_text(json.dumps(record, indent=2) + '\n')
    verify(destination)
    return destination


class Installer:
    def __init__(self, home, bundle, emacs):
        self.home = Path(home).absolute()
        self.bundle = Path(bundle).absolute()
        self.emacs = emacs
        self.daily = load(self.bundle / 'helpers/setup/daily-state.py')
        self.guard = self.daily.Installer(self.home, self.bundle, emacs)
        self.code = self.guard.code
        self.pending = self.guard.fixed / 'installation/unified-pending.json'
        self.guard.pilot = load(self.bundle / 'helpers/fixed-frequency/tools/fixed-frequency-special-pilot.py')

    def state_hashes(self):
        # 参加profileも含めて保存する。更新器自身の回復メタデータだけを除外する。
        result = {}
        for path in self.guard.data.rglob('*'):
            relative = path.relative_to(self.guard.data)
            if relative.parts[:2] == ('fixed-frequency', 'installation'):
                continue
            if path.is_symlink():
                raise ValueError('State symlink is unsupported')
            if path.is_file():
                result[str(relative)] = digest(path)
        return result

    def check_code(self):
        if (self.code / 'manifest.json').is_file():
            return verify(self.code)
        previous = json.loads((self.code / 'installed.json').read_text())
        expected = {'installed.json', 'fixed-frequency'}
        for item in previous['files']:
            name = item['name']
            if Path(name).name != name or digest(self.code / name) != item['sha256']:
                raise ValueError('Installed code changed: ' + name)
            expected.add(name)
        loader = self.code.parent / 'wnn-sync.el'
        if digest(loader) != previous['loader_sha256']:
            raise ValueError('Legacy entry changed')
        if {path.name for path in self.code.iterdir()} != expected:
            raise ValueError('Unknown installed files; preserve for review')
        extension = self.code / 'fixed-frequency'
        for path in extension.iterdir():
            if path.name != 'runtime' and not path.name.startswith(('.previous-', '.aborted-')):
                raise ValueError('Unknown fixed-frequency extension')
            verify(path)
        files(self.code)
        return previous

    def recover(self, commit=False):
        if not self.pending.exists():
            raise ValueError('No pending package update')
        pointer = self.guard.pilot.private_json(self.pending)
        job = Path(pointer['job'])
        if not job.resolve().is_relative_to((self.home / 'tmp/codex').resolve()):
            raise ValueError('Private update record required')
        record = self.guard.pilot.private_json(job / 'journal.json', maximum=8 * 1024 * 1024)
        backup = Path(record['backup'])
        stage = Path(record['stage'])
        for path, prefix in ((backup, '.wnn-sync-previous-'), (stage, '.wnn-sync-stage-')):
            if path.parent != self.code.parent or not path.name.startswith(prefix) or path.is_symlink():
                raise ValueError('Invalid publication path')
        current = files(self.code) if self.code.exists() else None
        if commit or record['phase'] == 'committed':
            if current != record['after'] or self.state_hashes() != record['state']:
                raise ValueError('Published package/state changed; retain journal')
            record['phase'] = 'committed'
        else:
            if current not in (None, record['before'], record['after']):
                raise ValueError('Unknown code edits after interruption')
            if backup.exists():
                if files(backup) != record['before']:
                    raise ValueError('Package backup changed')
                if self.code.exists():
                    self.code.rename(self.code.parent / ('.wnn-sync-aborted-' + uuid.uuid4().hex))
                backup.rename(self.code)
            elif current != record['before']:
                raise ValueError('Previous package is missing')
            record['phase'] = 'rolled-back'
        self.daily.write_json(job / 'journal.json', record)
        if record['phase'] == 'committed':
            report = self.guard.pilot.private_json(job / 'report.json')
            report['status'] = 'installed'
            self.daily.write_json(job / 'report.json', report)
        self.pending.unlink()
        self.daily.sync_directory(self.code.parent)
        self.daily.sync_directory(self.pending.parent)
        return job

    def apply(self, checkpoint=lambda _: None):
        if self.pending.exists():
            self.recover()
        verify(self.bundle)
        self.check_code()
        if self.guard.pending.exists():
            raise ValueError('Complete the previous fixed-only installation first')
        configuration = self.guard.check_state()
        before_state = self.state_hashes()
        before = files(self.code)
        (self.home / 'tmp/codex').mkdir(parents=True, exist_ok=True)
        job = Path(tempfile.mkdtemp(prefix='wnn-client-update-', dir=self.home / 'tmp/codex'))
        stage = self.code.parent / ('.wnn-sync-stage-' + uuid.uuid4().hex)
        prepare(self.bundle, stage, self.emacs, job)
        if before_state != self.state_hashes() or before != files(self.code):
            raise ValueError('Code/state changed during compilation')
        record = dict(version=1, phase='prepared', job=str(job), stage=str(stage),
                      backup=str(self.code.parent / ('.wnn-sync-previous-' + uuid.uuid4().hex)),
                      before=before, after=files(stage), state=before_state)
        if len(json.dumps(record).encode()) > 8 * 1024 * 1024:
            raise ValueError('Update journal exceeds bound; code not published')
        self.daily.write_json(job / 'journal.json', record)
        self.daily.write_json(self.pending, dict(job=str(job)))
        try:
            checkpoint('prepared')
            self.code.rename(record['backup'])
            self.daily.sync_directory(self.code.parent)
            checkpoint('retired')
            stage.rename(self.code)
            self.daily.sync_directory(self.code.parent)
            checkpoint('published')
            if before_state != self.state_hashes():
                raise ValueError('Sync state changed during publication')
        except Exception:
            self.recover()
            raise
        self.daily.write_json(job / 'report.json', dict(status='published-awaiting-activation',
                              state_unchanged=True, rpc=False, http=False,
                              participant_id=configuration['participant_id'], capture_id=configuration['capture_id']))
        return job


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--emacs', required=True)
    parser.add_argument('--action', choices=('check', 'apply', 'commit', 'rollback'), default='check')
    args = parser.parse_args()
    installer = Installer(Path.home(), BUNDLE, args.emacs)
    verify(BUNDLE)
    with installer.guard.pilot.locked(installer.guard.fixed / 'pilot-worker.lock', create=True):
        if args.action in ('commit', 'rollback'):
            print(installer.recover(commit=args.action == 'commit'))
        elif args.action == 'apply':
            print(installer.apply())
        else:
            installer.check_code()
            installer.guard.check_state()
            print('checked: code and enrollment; no RPC/HTTP/state changes')


if __name__ == '__main__':
    main()
