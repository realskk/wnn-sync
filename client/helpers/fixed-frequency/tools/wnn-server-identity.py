# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Process/listener fingerprints for isolated cutover adapters.
No RPC, save, file write or privilege escalation. Linux mode requires access to
/proc/PID/fd; an inaccessible server must be handled by an explicitly authorized
inspection step, never by silently weakening the listener ownership check.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid


def parse_stat(text, pid):
    end = text.rfind(')')
    if not text.startswith(str(pid) + ' (') or end < 0:
        raise ValueError('Unexpected process stat')
    rest = text[end + 1:].split()
    if len(rest) < 20 or not rest[19].isdigit():
        raise ValueError('Missing process start ticks')
    return int(rest[19])


def parse_listeners(text, port):
    matches = []
    for line in text.splitlines()[1:]:
        parts = line.split()
        if len(parts) < 10:
            raise ValueError('Malformed TCP table')
        address, encoded_port = parts[1].split(':')
        if int(encoded_port, 16) == port and parts[3] == '0A':
            # IPv4 loopback or wildcard. Non-loopback private binds are refused.
            if address not in ('0100007F', '00000000'):
                raise ValueError('Unexpected listener address')
            matches.append({'address': address, 'uid': int(parts[7]), 'inode': int(parts[9])})
    if len(matches) != 1:
        raise ValueError('Expected exactly one IPv4 listener')
    return matches[0]


def linux(pid, port, proc=Path('/proc'), require_loopback=True):
    proc = Path(proc)
    process = proc / str(pid)
    boot = str(uuid.UUID((proc / 'sys/kernel/random/boot_id').read_text().strip()))
    before = parse_stat((process / 'stat').read_text(), pid)
    uid_lines = [line.split() for line in (process / 'status').read_text().splitlines() if line.startswith('Uid:')]
    if len(uid_lines) != 1 or len(uid_lines[0]) != 5:
        raise ValueError('Missing process UID information')
    uids = list(map(int, uid_lines[0][1:]))
    if len(set(uids)) != 1:
        raise ValueError('Unexpected server credential transition')
    command = (process / 'cmdline').read_bytes().split(b'\0', 1)[0]
    if command.rsplit(b'/', 1)[-1] != b'jserver':
        raise ValueError('Expected jserver executable name')
    listener = parse_listeners((proc / 'net/tcp').read_text(), port)
    if require_loopback and listener['address'] != '0100007F':
        raise ValueError('Private listener must be loopback only')
    if listener['uid'] != uids[0]:
        raise ValueError('Listener UID differs from process')
    wanted = 'socket:[' + str(listener['inode']) + ']'
    # PermissionError is intentionally propagated. Matching a UID alone does
    # not prove that this PID owns the listening socket.
    if not any(os.readlink(fd) == wanted for fd in (process / 'fd').iterdir()):
        raise ValueError('Listener socket does not belong to expected PID')
    after = parse_stat((process / 'stat').read_text(), pid)
    if before != after or boot != (proc / 'sys/kernel/random/boot_id').read_text().strip():
        raise ValueError('Process or boot changed during inspection')
    return dict(platform='linux', pid=pid, port=port, boot_id=boot, start_ticks=before, **listener)


def freebsd(pid, port):
    context = os.environ.copy()
    context.update(LC_ALL='C', TZ='UTC')
    def started():
        return subprocess.run(['ps', '-p', str(pid), '-o', 'lstart='], env=context,
                              capture_output=True, text=True, check=True, timeout=3).stdout.strip()
    before = started()
    if not before:
        raise ValueError('Server process missing')
    text = subprocess.run(['sockstat', '-4l', '-p', str(port)], env=context,
                          capture_output=True, text=True, check=True, timeout=3).stdout
    rows = [line.split() for line in text.splitlines()[1:] if line.strip()]
    if len(rows) != 1 or int(rows[0][2]) != pid or rows[0][5] != '127.0.0.1:' + str(port):
        raise ValueError('Private listener owner/address changed')
    if started() != before:
        raise ValueError('Server restarted during inspection')
    return dict(platform='freebsd', pid=pid, port=port, started=before)


def private(pid, port):
    if port <= 23273:
        raise ValueError('Private test high port required')
    if sys.platform.startswith('linux'):
        return linux(pid, port)
    if sys.platform.startswith('freebsd'):
        return freebsd(pid, port)
    raise ValueError('Unsupported process identity platform')


def parse_windows_listener(text, port):
    """The Windows PID owns the port; it is not the WSL/Linux PID."""
    import json
    value = json.loads(text.lstrip('\ufeff').strip())
    rows = value if isinstance(value, list) else [value]
    if not rows or not all(isinstance(row, dict) for row in rows):
        raise ValueError('No Windows listener observation')
    owners = set()
    for row in rows:
        if (type(row.get('pid')) is not int or row['pid'] <= 0 or
                row.get('name', '').lower() != 'jserver' or
                row.get('port') != port or
                row.get('address') not in ('0.0.0.0', '127.0.0.1', '::', '::1') or
                not isinstance(row.get('started_utc'), str) or
                not re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z', row['started_utc'])):
            raise ValueError('Unexpected Windows listener identity')
        owners.add((row['pid'], row['started_utc']))
    if len(owners) != 1:
        raise ValueError('Multiple Windows listener owners')
    pid, started = owners.pop()
    return {'platform': 'wsl1-windows-listener', 'pid': pid, 'started_utc': started,
            'port': port, 'addresses': sorted({r['address'] for r in rows})}


def windows_listener(port=22273, powershell=None):
    """Read the native owner/start time atomically within one PowerShell run."""
    import shutil
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError('Invalid port')
    executable = powershell or shutil.which('powershell.exe')
    if not executable:
        raise ValueError('PowerShell unavailable for WSL1 listener verification')
    command = ("$ErrorActionPreference='Stop'; "
               f"$rows=@(Get-NetTCPConnection -State Listen -LocalPort {port}); "
               "$result=@(foreach($row in $rows) { "
               "$process=Get-Process -Id $row.OwningProcess; "
               "[pscustomobject]@{pid=$process.Id;name=$process.ProcessName;"
               "started_utc=$process.StartTime.ToUniversalTime().ToString('o');"
               "port=$row.LocalPort;address=$row.LocalAddress} }); "
               # Catch a restart/change while the process fields are read.
               f"$again=@(Get-NetTCPConnection -State Listen -LocalPort {port}); "
               "if(@(Compare-Object ($rows | ForEach-Object {\"$($_.LocalAddress):$($_.OwningProcess)\"}) "
               "($again | ForEach-Object {\"$($_.LocalAddress):$($_.OwningProcess)\"})).Count -ne 0) "
               "{throw 'Listener changed during inspection'}; "
               "ConvertTo-Json -InputObject $result -Compress")
    result = subprocess.run([executable, '-NoProfile', '-NonInteractive', '-Command', command],
                            capture_output=True, text=True, errors='replace', timeout=20)
    if result.returncode:
        raise ValueError('Windows listener inspection failed: ' + result.stderr.strip())
    return parse_windows_listener(result.stdout, port)


def wsl1(pid, port=22273, proc=Path('/proc')):
    """Native listener is authoritative; Linux PID is a separate restart check.
No assumption is made that Windows and Linux PID numbers are equal.
"""
    proc = Path(proc)
    process = proc / str(pid)
    kernel = (proc / 'sys/kernel/osrelease').read_text().strip().lower()
    if 'microsoft' not in kernel or 'wsl2' in kernel or 'microsoft-standard' in kernel:
        raise ValueError('Explicit WSL1 platform required')
    boot = str(uuid.UUID((proc / 'sys/kernel/random/boot_id').read_text().strip()))
    before = parse_stat((process / 'stat').read_text(), pid)
    command = (process / 'cmdline').read_bytes().split(b'\0', 1)[0]
    if command.rsplit(b'/', 1)[-1] != b'jserver':
        raise ValueError('Expected Linux jserver process')
    native = windows_listener(port)
    if parse_stat((process / 'stat').read_text(), pid) != before or (proc / 'sys/kernel/random/boot_id').read_text().strip() != boot:
        raise ValueError('Linux jserver changed during inspection')
    return {'windows_listener': native, 'linux_process_observation': {'pid': pid, 'start_ticks': before, 'boot_id': boot}}
