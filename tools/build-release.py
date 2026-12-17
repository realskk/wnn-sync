#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Build source archives from the checked-out public repository. No install."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import tarfile

ROOT=Path(__file__).resolve().parents[1]


def paths(root):
    for path in sorted(root.rglob('*')):
        relative=path.relative_to(root)
        if any(part in ('.git','__pycache__','.pytest_cache') for part in relative.parts):continue
        if path.is_symlink():raise ValueError('No symlinks in release')
        if path.is_file():
            if path.suffix in ('.pyc','.elc','.o','.dic','.fzk','.sqlite3','.db','.bin'):
                raise ValueError('Compiled/private data in source release: '+str(relative))
            if 'bin' in relative.parts:raise ValueError('Locally built helpers must not be released')
            if path.name in ('profile.json','state.json','origins.json','.authinfo','.authinfo.gpg'):
                raise ValueError('Private state must not be released')
            with path.open('rb') as stream:magic=stream.read(4)
            if magic.startswith((b'\x7fELF',b'MZ')):
                raise ValueError('Native binary must not be released')
            yield path


def build(output):
    output=Path(output).absolute()
    if output.exists() or output.is_relative_to(ROOT):raise ValueError('New output outside the source tree required')
    source=(ROOT/'client/wnn-sync.el').read_text()
    version=re.search(r'^;; Version: (.+)$',source,re.MULTILINE).group(1)
    manifest=json.loads((ROOT/'client/manifest.json').read_text())
    if version!=manifest['package_version']:raise ValueError('Package versions differ')
    client=list(paths(ROOT/'client'));all_files=list(paths(ROOT))
    actual={p.relative_to(ROOT/'client').as_posix():hashlib.sha256(p.read_bytes()).hexdigest()
            for p in client if p!=ROOT/'client/manifest.json'}
    if actual!=manifest['files']:raise ValueError('Client manifest differs')
    output.mkdir(parents=True)
    def archive(destination,files,base,prefix):
        with tarfile.open(destination,'w:gz' if destination.name.endswith('.gz') else 'w',format=tarfile.USTAR_FORMAT) as tar:
            for path in files:
                info=tar.gettarinfo(str(path),arcname=prefix+'/'+path.relative_to(base).as_posix())
                info.uid=info.gid=0;info.uname=info.gname='';info.mtime=0;info.mode=0o644
                with path.open('rb') as stream:tar.addfile(info,stream)
    archive(output/f'wnn-sync-{version}.tar',client,ROOT/'client',f'wnn-sync-{version}')
    archive(output/f'wnn-sync-{version}-source.tar.gz',all_files,ROOT,f'wnn-sync-{version}-source')
    (output/'prepare-update.py').write_bytes((ROOT/'tools/prepare-update.py').read_bytes())
    sums=''.join(hashlib.sha256(p.read_bytes()).hexdigest()+'  '+p.name+'\n' for p in sorted(output.iterdir()))
    (output/'SHA256SUMS').write_text(sums)
    print(output)
    return output


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--output',required=True,type=Path)
    build(parser.parse_args().output)
