# SPDX-License-Identifier: GPL-2.0-or-later
"""Supervise one read-only native snapshot and classification; stdin cancels.

No HTTP, credentials, dictionary SAVE or mutation. Context is exported by the
Emacs owner after validating the existing progress/outbox/frequency records.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import select
import signal
import stat
import subprocess
import sys
import tempfile
import time


def private(path, directory=False):
    value = path.lstat()
    if (not (stat.S_ISDIR(value.st_mode) if directory else stat.S_ISREG(value.st_mode))
            or value.st_uid != os.getuid() or stat.S_IMODE(value.st_mode) != (0o700 if directory else 0o600)
            or (not directory and value.st_nlink != 1)):
        raise ValueError('Owned private audit path required')


def read_json(path, limit):
    private(path)
    with path.open('rb') as stream:
        raw = stream.read(limit+1)
    if len(raw)>limit:
        raise ValueError('Audit input exceeds bound')
    return json.loads(raw)


def publish(path, value):
    fd, name = tempfile.mkstemp(prefix='.result-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(value, stream, ensure_ascii=False, allow_nan=False)
            stream.write('\n');stream.flush();os.fsync(stream.fileno())
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def run(job, program, *, control=None, timeout=20):
    private(job, directory=True)
    context = read_json(job/'context.json', 4*1024*1024)
    if set(context) != {'endpoint', 'environment', 'classification'}:
        raise ValueError('Exact audit context required')
    options = context['classification']
    identity = options['identity']
    args = [str(program), context['endpoint'], context['environment'], identity['dictionary_path']]
    if not all(isinstance(value, str) and value and '\0' not in value for value in args):
        raise ValueError('Explicit native arguments required')
    path = job/'snapshot.json'
    process = None
    stopped = False

    def stop(_signum, _frame):
        nonlocal stopped
        stopped = True

    previous = signal.signal(signal.SIGTERM, stop)
    try:
        fd = os.open(path, os.O_WRONLY|os.O_CREAT|os.O_EXCL, 0o600)
        with os.fdopen(fd, 'wb') as output, (job/'native.log').open('xb') as log:
            os.chmod(job/'native.log', 0o600)
            process = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=output, stderr=log)
            deadline = time.monotonic()+timeout
            while process.poll() is None:
                if time.monotonic()>=deadline:
                    raise TimeoutError('Audit native deadline')
                if stopped:
                    raise InterruptedError('Audit cancelled')
                if control is not None:
                    ready, _, _ = select.select([control], [], [], .05)
                    if ready:
                        # Both a stop message and a parent pipe closing cancel.
                        os.read(control, 4096)
                        raise InterruptedError('Audit parent cancelled')
                else:
                    time.sleep(.01)
                if path.stat().st_size>32*1024*1024:
                    raise ValueError('Native output exceeds bound')
        if stopped:
            raise InterruptedError('Audit cancelled')
        if process.returncode:
            raise ValueError('Native audit failed; private log retained')
        snapshot = read_json(path, 32*1024*1024)
        root = Path(__file__).resolve().parent.parent
        spec = importlib.util.spec_from_file_location('wnn_ud_audit', root/'wnn_ud_audit.py')
        module = importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
        result = module.classify(snapshot, **options)
        result.update(status='done', observed_at=time.time(), identity=identity)
        publish(job/'result.json', result)
        return result
    except Exception as error:
        result = dict(status='cancelled' if isinstance(error, InterruptedError) else 'failed',
                      error=type(error).__name__, identity=identity)
        publish(job/'result.json', result)
        return result
    finally:
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                process.kill();process.wait(timeout=2)
        signal.signal(signal.SIGTERM, previous)


if __name__=='__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--job', type=Path, required=True)
    parser.add_argument('--program', type=Path, required=True)
    args = parser.parse_args()
    result = run(args.job, args.program, control=sys.stdin.fileno())
    print(json.dumps(dict(status=result['status'])))
    raise SystemExit(0 if result['status']=='done' else 1)
