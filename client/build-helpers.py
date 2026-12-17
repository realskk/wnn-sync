#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Build a host-local helper runtime. Package sources remain unchanged."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent


def inventory(root):
    return {p.relative_to(root).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(root.rglob('*')) if p.is_file() and p != root / 'manifest.json'
            and '__pycache__' not in p.parts and p.suffix != '.pyc'}


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


def verify_source(root):
    manifest = (root / 'manifest.json').read_bytes()
    record = json.loads(manifest)
    if record.get('kind') != 'wnn-sync-unified-client' or record.get('contains_host_state') is not False:
        raise ValueError('Source-only WnnSync client required')
    for name, expected in record['files'].items():
        relative = Path(name)
        if relative.is_absolute() or '..' in relative.parts:
            raise ValueError('Unsafe manifest path')
        path = root / name
        if path.is_symlink() or not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError('Package source changed: ' + name)
    return manifest


def build(data, platform, *, root=ROOT):
    root = Path(root).absolute()
    data = Path(data).expanduser().absolute()
    if data.is_symlink() or (data.exists() and data.stat().st_uid != os.geteuid()):
        raise ValueError('Owned local data directory required')
    manifest = verify_source(root)
    key = hashlib.sha256(manifest + b'\0' + platform.encode()).hexdigest()
    base = Path.home() / 'tmp/codex'
    base.mkdir(parents=True, exist_ok=True)
    builds = data / 'build'
    builds.mkdir(parents=True, exist_ok=True, mode=0o700)
    if builds.is_symlink() or builds.stat().st_uid != os.geteuid():
        raise ValueError('Owned build directory required')
    destination = builds / key
    if destination.exists():
        if destination.is_symlink():
            raise ValueError('Build symlink is unsupported')
        ready = json.loads((destination / 'ready.json').read_text())
        if ready.get('key') != key or ready.get('platform') != platform:
            raise ValueError('Existing build differs; retain for review')
        for name, digest in ready['files'].items():
            path = destination / name
            if path.is_symlink() or hashlib.sha256(path.read_bytes()).hexdigest() != digest:
                raise ValueError('Existing helper changed; retain for review')
        return destination
    with tempfile.TemporaryDirectory(prefix='wnn-package-build-', dir=base) as temporary:
        work = Path(temporary)
        result_root = work / 'result'
        result_root.mkdir()
        helpers = result_root / 'helpers'
        # Only copy files explicitly listed by the checked source manifest.
        for name in json.loads(manifest)['files']:
            relative = Path(name)
            if relative.parts[0] == 'helpers':
                target = result_root / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(root / relative, target)
        runtime = helpers / 'fixed-frequency'
        module = load(runtime / 'tools/fixed-frequency-special-pilot.py', 'wnn_local_build')
        module.compile_helpers(work)
        compiler = shutil.which('cc')
        if not compiler:
            raise ValueError('C compiler required')
        compiled = subprocess.run([compiler, '-O2', '-std=c11', '-Wall', '-Wextra', '-Werror',
                                   str(helpers / 'sources/wnn-dic-lock.c'), '-o', str(work / 'wnn-dic-lock')],
                                  capture_output=True, text=True, timeout=60)
        if compiled.returncode:
            raise ValueError('Lock helper compilation failed: ' + compiled.stderr)
        for name in ('saved-snapshot', 'scanner', 'metadata', 'wnn-dic-lock'):
            target = (helpers / 'bin' if name == 'wnn-dic-lock' else runtime / 'bin') / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(work / name, target)
            target.chmod(0o700)
        audit = helpers / 'ud-audit'
        load(audit / 'build.py', 'wnn_audit_build').build(audit)
        (runtime / 'manifest.json').write_text(json.dumps(dict(version=1, files=inventory(runtime)), indent=2) + '\n')
        ready = dict(version=1, key=key, platform=platform, source_sha256=hashlib.sha256(manifest).hexdigest(),
                     files=inventory(result_root))
        (result_root / 'ready.json').write_text(json.dumps(ready, indent=2) + '\n')
        if verify_source(root) != manifest:
            raise ValueError('Package source changed during build')
        if result_root.stat().st_dev != builds.stat().st_dev:
            raise ValueError('Build staging and destination must share a filesystem')
        result_root.rename(destination)
    return destination


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data-directory', required=True, type=Path)
    parser.add_argument('--platform', required=True)
    args = parser.parse_args()
    print(build(args.data_directory, args.platform))
    print('Host helpers ready. Package sources, dictionaries and network untouched.')
