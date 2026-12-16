# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""非同期更新の子処理。RPC/HTTPSなし。進捗・結果は秘密を含まない。"""
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile


def load_package(bundle):
    spec = importlib.util.spec_from_file_location('mobile_package', bundle / 'helpers/setup/package.py')
    package = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(package)
    return package


def write_result(output, result):
    """Report even import/installer failures; do not depend on package globals."""
    fd, name = tempfile.mkstemp(prefix='.update-result-', dir=output.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(result, stream, ensure_ascii=False)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, output)
        directory = os.open(output.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def run(bundle, emacs, action, output):
    output = Path(output).absolute()
    private = (Path.home() / 'tmp/codex').resolve(strict=True)
    if (output.is_symlink() or not output.parent.resolve(strict=True).is_relative_to(private)
            or output.parent.stat().st_mode & 0o077):
        raise ValueError('Private result directory required')
    def progress(phase):
        print(json.dumps(dict(phase=phase)), flush=True)
    try:
        bundle = Path(bundle).resolve(strict=True)
        package = load_package(bundle)
        package.verify(bundle)
        installer = package.Installer(Path.home(), bundle, emacs)
        with installer.guard.pilot.locked(installer.guard.fixed / 'pilot-worker.lock', create=True):
            if action == 'apply':
                progress('compile-and-apply')
                job = installer.apply(progress)
            elif action == 'commit':
                progress('commit')
                job = installer.recover(commit=True)
            elif action == 'rollback':
                progress('rollback')
                if installer.pending.exists():
                    job = installer.recover()
                else:
                    installer.check_code()
                    job = None
            else:
                raise ValueError('Unknown update action')
        result = dict(status='done', action=action, job=str(job) if job else None,
                      dictionary_rpc=False, http=False)
    except Exception as error:
        result = dict(status='failed', action=action, error_type=type(error).__name__, error=str(error),
                      dictionary_rpc=False, http=False)
    write_result(output, result)
    print(json.dumps(result), flush=True)
    return 0 if result['status'] == 'done' else 1


if __name__ == '__main__':
    sys.exit(run(*sys.argv[1:]))
