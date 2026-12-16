# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""既存の未完了反映だけを整理する。認証・HTTPS・新しい頻度設定なし。"""
import hashlib
import importlib.util
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]


def runtime_root(root, home):
    """Installed package workers run inside the verified native runtime.

    The old standalone recovery bundle has no native binaries; retain its
    legacy installed-helper lookup, rather than requiring legacy paths for
    package.el installations.
    """
    return root if (root/'bin').is_dir() else home/'.elisp/wnn-sync/helpers/fixed-frequency'


def main():
    manifest_path = ROOT/('bundle.json' if (ROOT/'bundle.json').exists() else 'manifest.json')
    manifest = json.loads(manifest_path.read_text())['files']
    for name, expected in manifest.items():
        path = ROOT/name
        if path.is_symlink() or not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError('Recovery bundle differs: '+name)
    spec = importlib.util.spec_from_file_location('recovery_pilot', ROOT/'tools/fixed-frequency-special-pilot.py')
    pilot = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(pilot)
    # Python部品はこの一式、C補助は端末内の通常配置のhash固定版を使う。
    pilot.ROOT = runtime_root(ROOT, Path.home())
    pilot.PROFILE_ROOT = Path.home()/'.emacs.d/wnn-sync/fixed-frequency/client'
    pilot.DAILY = True
    work = Path(sys.argv[1]).resolve(strict=True)
    base = (Path.home()/'tmp/codex').resolve(strict=True)
    if not work.is_relative_to(base) or work.stat().st_mode & 0o077:
        raise ValueError('Private recovery work directory required')
    try:
        config = pilot.private_json(pilot.PROFILE_ROOT/pilot.socket.gethostname()/'profile.json')
        names = []
        for row in config['dictionaries']:
            names.append(row['dictionary'])
        if len(names) != 26:
            raise ValueError('Existing 26 dictionary enrollment required')
        result = pilot.run(None, work, names=tuple(names), maintenance=True, recovery_only=True)
    except Exception as error:
        result = pilot.failure_report(error, work)
    pilot.atomic(work/'report.json', result)
    print(json.dumps(dict(status=result['status'],report=str(work/'report.json'))), flush=True)
    return 0 if result['status'] == 'done' else 1


if __name__ == '__main__':
    sys.exit(main())
