# SPDX-License-Identifier: GPL-2.0-or-later
"""Compile the read-only ud helper in a relocatable package. No RPC/HTTP."""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile


def build(root):
    root = Path(root)
    compiler = shutil.which('cc')
    if not compiler:
        raise ValueError('C compiler required')
    target = root/'bin/ud-audit-snapshot'
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.ud-audit-', dir=target.parent)
    os.close(fd)
    try:
        command = [compiler, '-O2', '-std=c11', '-Wall', '-Wextra', '-Werror']
        if sys.platform.startswith('freebsd'):
            command += ['-I/usr/local/include', '-L/usr/local/lib']
        command += [str(root/'tools/ud-audit-snapshot.c'), str(root/'wnn-client.c'), '-o', temporary, '-lwnn']
        if sys.platform.startswith('freebsd'):
            command += ['-liconv', '-lcrypt']
        result = subprocess.run(command, capture_output=True, timeout=60)
        if result.returncode:
            raise ValueError('Audit helper compilation failed: '+result.stderr.decode(errors='replace'))
        os.chmod(temporary, 0o700)
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return target
