#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Download and verify one pinned release into ~/tmp/codex. Never installs it."""
import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import tarfile
import tempfile
import urllib.request

LIMIT = 32 * 1024 * 1024


def download(url, destination, limit):
    with urllib.request.urlopen(url, timeout=60) as response:
        if not response.geturl().startswith('https://'):
            raise ValueError('HTTPS required')
        with destination.open('xb') as stream:
            total = 0
            while chunk := response.read(65536):
                total += len(chunk)
                if total > limit:
                    raise ValueError('Download exceeds bound')
                stream.write(chunk)


def unpack(archive, work, version):
    """Validate all members before writing; links and duplicate paths forbidden."""
    prefix = 'wnn-sync-' + version
    with tarfile.open(archive, 'r:') as tar:
        members = tar.getmembers()
        if not 1 <= len(members) <= 2000:
            raise ValueError('Archive inventory exceeds bound')
        seen = set()
        total = 0
        for member in members:
            path = PurePosixPath(member.name)
            if (not member.isfile() or path.is_absolute() or '..' in path.parts
                    or len(path.parts) < 2 or path.parts[0] != prefix
                    or str(path) != member.name or member.name in seen):
                raise ValueError('Unexpected archive member')
            seen.add(member.name)
            total += member.size
            if total > LIMIT:
                raise ValueError('Expanded archive exceeds bound')
        root = work / prefix
        root.mkdir(mode=0o700)
        for member in members:
            target = work / member.name
            target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            with tar.extractfile(member) as source, target.open('xb') as destination:
                destination.write(source.read())
            target.chmod(0o600)
    manifest = json.loads((root / 'manifest.json').read_text())
    if (manifest.get('package_version') != version
            or manifest.get('kind') != 'wnn-sync-unified-client'
            or manifest.get('contains_host_state') is not False):
        raise ValueError('Release identity differs')
    actual = {p.relative_to(root).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
              for p in root.rglob('*') if p.is_file() and p != root / 'manifest.json'}
    if actual != manifest['files']:
        raise ValueError('Release manifest differs')
    if not (root / 'install.el').is_file():
        raise ValueError('Update entry missing')
    return root


def fetch(version, expected_sha256):
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
        raise ValueError('Explicit numeric release version required')
    if not re.fullmatch(r'[0-9a-f]{64}', expected_sha256):
        raise ValueError('Pinned SHA-256 required')
    base = Path.home() / 'tmp/codex'
    base.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix='wnn-release-' + version + '-', dir=base))
    name = 'wnn-sync-' + version + '.tar'
    url = 'https://github.com/realskk/wnn-sync/releases/download/v' + version + '/'
    sums = work / 'SHA256SUMS'
    archive = work / name
    download(url + 'SHA256SUMS', sums, 65536)
    matches = [line for line in sums.read_text().splitlines() if line == expected_sha256 + '  ' + name]
    if len(matches) != 1:
        raise ValueError('Published checksum differs from pinned checksum: ' + str(work))
    download(url + name, archive, LIMIT)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != expected_sha256:
        raise ValueError('Archive checksum differs: ' + str(work))
    root = unpack(archive, work, version)
    print('取得・検証のみ完了。現用コード・設定・辞書は変更していません。')
    print('Emacsで評価（既存の通常配置済み端末のみ）:')
    print('(progn (load-file ' + json.dumps(str(root / 'install.el')) + ') (wnn-sync-install-client))')
    return root


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version', required=True)
    parser.add_argument('--sha256', required=True)
    args = parser.parse_args()
    fetch(args.version, args.sha256)
