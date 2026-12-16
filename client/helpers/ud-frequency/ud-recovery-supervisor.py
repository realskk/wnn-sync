# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
#!/usr/bin/env python3
"""Bound one private UD recovery worker and reap every descendant."""
import argparse
import ctypes
import errno
import json
import math
import os
from pathlib import Path
import re
import select
import signal
import stat
import subprocess
import sys
import tempfile
import time


class Failure(Exception):
    def __init__(self, kind):
        self.kind = kind
        super().__init__(kind)


class Reaper:
    """Own descendants even when a helper starts a separate session."""
    class Status(ctypes.Structure):
        _fields_ = [("flags", ctypes.c_uint), ("children", ctypes.c_uint),
                    ("descendants", ctypes.c_uint), ("reaper", ctypes.c_int),
                    ("pid", ctypes.c_int), ("padding", ctypes.c_uint * 15)]

    class Kill(ctypes.Structure):
        _fields_ = [("signal", ctypes.c_int), ("flags", ctypes.c_uint),
                    ("subtree", ctypes.c_int), ("killed", ctypes.c_uint),
                    ("failed_pid", ctypes.c_int), ("padding", ctypes.c_uint * 15)]

    def __init__(self):
        self.libc = ctypes.CDLL(None, use_errno=True)
        self.freebsd = sys.platform.startswith("freebsd")
        if self.freebsd:
            self.libc.procctl.argtypes = [ctypes.c_int, ctypes.c_int64,
                                         ctypes.c_int, ctypes.c_void_p]
            self.libc.procctl.restype = ctypes.c_int
            self._procctl(2, None)
            self.empty()
        elif sys.platform.startswith("linux"):
            if self.libc.prctl(36, 1, 0, 0, 0) != 0:
                raise Failure("reaper-unavailable")
            self.children_path = Path(f"/proc/self/task/{os.getpid()}/children")
            self._children()
        else:
            raise Failure("reaper-unavailable")

    def _procctl(self, command, argument):
        if self.libc.procctl(0, 0, command, argument) != 0:
            raise OSError(ctypes.get_errno(), "procctl failed")

    def _children(self):
        return [int(pid) for pid in self.children_path.read_text().split()]

    def empty(self):
        if self.freebsd:
            status = self.Status()
            self._procctl(4, ctypes.byref(status))
            return status.descendants == 0
        return not self._children()

    def kill(self):
        if self.freebsd:
            request = self.Kill()
            request.signal = signal.SIGKILL
            try:
                self._procctl(6, ctypes.byref(request))
            except OSError as error:
                if error.errno != errno.ESRCH:
                    raise
        else:
            for pid in self._children():
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass

    def finish(self):
        deadline = time.monotonic() + 5
        while True:
            self.kill()
            no_children = False
            while True:
                try:
                    pid, _status = os.waitpid(-1, os.WNOHANG)
                except ChildProcessError:
                    no_children = True
                    break
                if pid == 0:
                    break
            if no_children and self.empty():
                return True
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.01)


def object_pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise Failure("invalid-json")
        result[key] = value
    return result


def private_path(path, exists):
    if not path.is_absolute() or path.is_symlink():
        raise Failure("unsafe-path")
    parent = path.parent.stat()
    if (path.parent.resolve() != path.parent or parent.st_uid != os.getuid()
            or stat.S_IMODE(parent.st_mode) & 0o077):
        raise Failure("unsafe-path")
    if exists:
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or stat.S_IMODE(info.st_mode) & 0o077):
            raise Failure("unsafe-path")
    elif path.exists():
        raise Failure("report-already-exists")


def read_json(path, limit):
    private_path(path, True)
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, "rb") as source:
        if os.fstat(source.fileno()).st_size > limit:
            raise Failure("report-too-large")
        raw = source.read(limit + 1)
    if len(raw) > limit:
        raise Failure("report-too-large")
    try:
        value = json.loads(raw, object_pairs_hook=object_pairs,
                           parse_constant=lambda _value: (_ for _ in ()).throw(Failure("invalid-json")))
    except (ValueError, UnicodeError, RecursionError) as error:
        raise Failure("invalid-json") from error
    if not isinstance(value, dict):
        raise Failure("invalid-json")
    return value


def cancelled(state):
    if state[0]:
        return True
    try:
        readable, _, _ = select.select([sys.stdin.fileno()], [], [], 0)
        if readable:
            os.read(sys.stdin.fileno(), 1)
            state[0] = True
    except (OSError, ValueError):
        state[0] = True
    return state[0]


def failure_report(job_id, kind, reaped=False):
    return dict(version=1, kind="ud", job_id=job_id, status="error",
                recovery_only=True, safe_to_restore=False, pending_clear=False,
                gate_clear=False, target_validated=False, set_calls=0,
                http_requests=0, child_reaped=reaped, error_type=kind,
                retryable=kind in {"timeout", "wnn-sync-frequency-ud-transport-error",
                                   "wnn-sync-target-lock-busy"})


def checked_report(report, job_id, returncode):
    if (type(report.get("version")) is not int or report["version"] != 1
            or report.get("kind") != "ud" or report.get("job_id") != job_id
            or report.get("recovery_only") is not True):
        raise Failure("invalid-worker-report")
    for name in ("set_calls", "http_requests"):
        if type(report.get(name)) is not int or report[name] != 0:
            raise Failure("unsafe-worker-proof")
    if report.get("status") == "error":
        kind = report.get("error_type")
        if not isinstance(kind, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", kind):
            raise Failure("invalid-worker-report")
        return failure_report(job_id, kind)
    if report.get("status") != "ok":
        raise Failure("invalid-worker-report")
    if returncode != 0:
        raise Failure("worker-nonzero-exit")
    for name in ("safe_to_restore", "pending_clear", "gate_clear", "target_validated"):
        if report.get(name) is not True:
            raise Failure("unsafe-worker-proof")
    result = failure_report(job_id, None)
    result.update(status="ok", safe_to_restore=True, pending_clear=True,
                  gate_clear=True, target_validated=True)
    return result


def supervise(args, state):
    deadline = time.monotonic() + args.timeout
    job_id = None
    reaper = child = directory = None
    reaped = False
    result = failure_report(None, "invalid-request")
    try:
        private_path(args.report, False)
        request = read_json(args.request, args.max_output)
        job_id = request.get("job_id")
        if (type(request.get("version")) is not int or request["version"] != 1
                or not isinstance(job_id, str)
                or not re.fullmatch(r"[A-Za-z0-9_-]{16,128}", job_id)):
            raise Failure("invalid-request")
        if (not args.worker.is_absolute() or args.worker.is_symlink()
                or not args.worker.is_file()):
            raise Failure("invalid-worker")
        reaper = Reaper()
        if cancelled(state):
            raise Failure("cancelled")
        directory = tempfile.TemporaryDirectory(prefix="ud-worker-", dir=args.report.parent)
        worker_report = Path(directory.name) / "report.json"
        environment = os.environ.copy()
        environment.update(WNN_UD_RECOVERY_REQUEST=str(args.request),
                           WNN_UD_RECOVERY_REPORT=str(worker_report))
        child = subprocess.Popen(
            [args.emacs, "-Q", "--batch", "-L", str(args.worker.parent),
             "-l", str(args.worker), "--eval", "(wnn-sync-frequency-ud-recovery-main)"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            env=environment, close_fds=True, start_new_session=True)
        output = 0
        while True:
            if cancelled(state):
                raise Failure("cancelled")
            if time.monotonic() >= deadline:
                raise Failure("timeout")
            if worker_report.exists() and worker_report.lstat().st_size > args.max_output:
                raise Failure("report-too-large")
            readable, _, _ = select.select([sys.stdin.fileno(), child.stdout.fileno()], [], [],
                                           min(0.02, max(0, deadline - time.monotonic())))
            if cancelled(state):
                raise Failure("cancelled")
            if child.stdout.fileno() in readable:
                chunk = os.read(child.stdout.fileno(), min(8192, args.max_output + 1))
                output += len(chunk)
                if output > args.max_output:
                    raise Failure("output-limit")
            code = child.poll()
            if code is not None:
                while select.select([child.stdout.fileno()], [], [], 0)[0]:
                    if cancelled(state):
                        raise Failure("cancelled")
                    if time.monotonic() >= deadline:
                        raise Failure("timeout")
                    chunk = os.read(child.stdout.fileno(), min(8192, args.max_output + 1))
                    if not chunk:
                        break
                    output += len(chunk)
                    if output > args.max_output:
                        raise Failure("output-limit")
                if time.monotonic() >= deadline:
                    raise Failure("timeout")
                result = checked_report(read_json(worker_report, args.max_output), job_id, code)
                break
    except Failure as error:
        result = failure_report(job_id, error.kind)
    except FileNotFoundError:
        result = failure_report(job_id, "missing-input-or-report")
    except (OSError, ValueError, AttributeError):
        result = failure_report(job_id, "supervisor-error")
    finally:
        reaped = child is None
        if reaper is not None:
            try:
                reaped = reaper.finish()
            except (OSError, ValueError):
                reaped = False
        if child is not None and child.stdout is not None:
            child.stdout.close()
        if directory is not None:
            directory.cleanup()
    if not reaped:
        result = failure_report(job_id, "descendants-not-reaped")
    if cancelled(state):
        result = failure_report(job_id, "cancelled")
    result["child_reaped"] = reaped
    return result


def publish(path, result, limit):
    private_path(path, False)
    raw = (json.dumps(result, ensure_ascii=True, separators=(",", ":")) + "\n").encode()
    if len(raw) > limit:
        raise Failure("report-too-large")
    descriptor, temporary = tempfile.mkstemp(prefix=".ud-report-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as output:
            output.write(raw)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return raw


def emit_stdout(raw):
    """Best-effort notification; the atomic report remains authoritative."""
    deadline = time.monotonic() + 1
    try:
        descriptor = sys.stdout.fileno()
        os.set_blocking(descriptor, False)
        remaining = memoryview(raw)
        while remaining:
            if time.monotonic() >= deadline:
                return
            try:
                count = os.write(descriptor, remaining)
            except BlockingIOError:
                select.select([], [descriptor], [],
                              max(0, deadline - time.monotonic()))
                continue
            if count <= 0:
                return
            remaining = remaining[count:]
    except (OSError, ValueError):
        return


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--request", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--worker", type=Path, required=True)
    parser.add_argument("--emacs", default="emacs")
    parser.add_argument("--timeout", type=float, default=20)
    parser.add_argument("--max-output", type=int, default=65536)
    args = parser.parse_args()
    if not math.isfinite(args.timeout) or args.timeout <= 0 or args.max_output < 1024:
        parser.error("positive finite timeout and max-output >= 1024 required")
    state = [False]
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, lambda _number, _frame: state.__setitem__(0, True))
    result = supervise(args, state)
    try:
        raw = publish(args.report, result, args.max_output)
    except (OSError, Failure):
        return 1
    emit_stdout(raw)
    return 0 if result["status"] == "ok" else 1


if __name__ == "__main__":
    raise SystemExit(main())
