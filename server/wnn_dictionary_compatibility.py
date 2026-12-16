# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Explicit, byte-verified POS-only dictionary compatibility.

A caller must supply a reviewed rule and the actual POS/grammar paths. Nothing is
loaded or enabled implicitly. Sharing IDs remain unchanged; the physical body,
frequency binding, and loaded server inventory still require normal verification.
"""
import hashlib
import copy
import json
import pwd
import os
from pathlib import Path
import re
import stat
import struct
import sys

MAGIC = bytes.fromhex('a3d7a3eea3eea4cea5d5a5a1a5a4a5eb')


def sha(data):
    return hashlib.sha256(data).hexdigest()


def signature(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def windows_runtime_checkout(path):
    """Known personal DrvFS code checkout uses Windows ACLs, not mode bits.

    Only the two distribution metadata files qualify. Installed dictionaries,
    POS/grammar, arbitrary mounts and other users retain strict POSIX checks.
    """
    path=Path(path)
    checkout=Path('/mnt/c/Users/skk/svn/.elisp')
    runtime=checkout/'wnn-sync/helpers/fixed-frequency'
    home=Path('/home/skk')
    if (sys.platform!='linux' or 'microsoft' not in os.uname().release.lower()
            or os.geteuid()!=1000 or Path.home()!=home
            or path.name not in ('wnn_dictionary_compatibility.json','manifest.json')
            or not (home/'.elisp').is_symlink() or (home/'.elisp').resolve()!=checkout
            or path.is_symlink() or path.parent.resolve()!=runtime):
        return False
    mounts=[]
    for line in Path('/proc/mounts').read_text().splitlines():
        fields=line.split()
        if len(fields)<4:raise ValueError('Malformed mount entry')
        decoded=[]
        for field in fields[:4]:
            for old,new in (('\\040',' '),('\\011','\t'),('\\012','\n'),('\\134','\\')):
                field=field.replace(old,new)
            decoded.append(field)
        source,mountpoint,filesystem,options=decoded
        mount=Path(mountpoint)
        if mount.is_absolute() and runtime.is_relative_to(mount):
            mounts.append((len(mount.parts),filesystem,options))
    if not mounts:return False
    _,filesystem,options=max(mounts)
    return filesystem=='drvfs' or (filesystem=='9p' and 'aname=drvfs' in options.replace(';',',').split(','))


def read_fixed(path, limit, *, runtime_metadata=False):
    owners = {0, os.geteuid()}
    try:
        owners.add(pwd.getpwnam('wnn').pw_uid)
    except KeyError:
        pass
    fd = os.open(Path(path).resolve(strict=True), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        before = os.fstat(stream.fileno())
        shared_mode = before.st_mode & 0o022
        windows = (shared_mode and runtime_metadata and before.st_uid==os.geteuid()
                   and windows_runtime_checkout(path))
        if (not stat.S_ISREG(before.st_mode) or before.st_uid not in owners
                or (shared_mode and not windows) or before.st_size > limit):
            raise ValueError('Trusted bounded compatibility input required: '+str(path)
                             +' uid='+str(before.st_uid)+' mode='+oct(stat.S_IMODE(before.st_mode)))
        data = stream.read(limit+1)
        if len(data) != before.st_size or signature(before) != signature(os.fstat(stream.fileno())):
            raise ValueError('Compatibility input changed while reading')
    if signature(Path(path).stat()) != signature(before):
        raise ValueError('Compatibility input replaced while reading')
    return data, signature(before)


class PosCompatibility:
    def __init__(self, rule, *, hinsi, grammar):
        required = {'format', 'dictionary', 'count', 'sharing_version', 'physical_version',
                    'hinsi_sha256', 'grammar_payload_sha256', 'edits'}
        if (not isinstance(rule, dict) or set(rule) != required or rule['format'] != 'pos-only-v1'
                or rule['dictionary'] != 'kihon' or type(rule['count']) is not int
                or not 4 <= rule['count'] <= 100000
                or not isinstance(rule['edits'], list) or len(rule['edits']) != 4):
            raise ValueError('Explicit bounded kihon POS rule required')
        for key in ('sharing_version', 'physical_version', 'hinsi_sha256', 'grammar_payload_sha256'):
            if not isinstance(rule[key], str) or not re.fullmatch('[0-9a-f]{64}', rule[key]):
                raise ValueError('Exact compatibility hashes required')
        if rule['sharing_version'] == rule['physical_version']:
            raise ValueError('Distinct physical and sharing versions required')
        seen = set()
        for edit in rule['edits']:
            if (not isinstance(edit, dict) or set(edit) != {'serial', 'before', 'after'}
                    or any(type(edit[key]) is not int for key in edit)
                    or not 0 <= edit['serial'] < rule['count'] or edit['serial'] in seen
                    or not 0 <= edit['before'] <= 65535 or not 0 <= edit['after'] <= 65535
                    or edit['before'] == edit['after']):
                raise ValueError('Four distinct exact POS transitions required')
            seen.add(edit['serial'])
        # Copy all mutable input; later caller edits must not change authorization.
        self.rule = {**rule, 'edits': [dict(row) for row in rule['edits']]}
        self.rule_inputs = []
        self.hinsi, self.grammar = Path(hinsi), Path(grammar)
        if not self.hinsi.is_absolute() or not self.grammar.is_absolute():
            raise ValueError('Absolute POS/grammar paths required')

    def sharing_version(self, row, body):
        rule = self.rule
        if (row['dictionary'] != rule['dictionary'] or row['count'] != rule['count']
                or row['dictionary_version'] != rule['sharing_version']
                or body['version'] != rule['physical_version']):
            raise ValueError('Physical dictionary not covered by compatibility rule')
        hinsi, hinsi_signature = read_fixed(self.hinsi, 1024*1024)
        grammar, grammar_signature = read_fixed(self.grammar, 16*1024*1024)
        if (sha(hinsi) != rule['hinsi_sha256'] or len(grammar) < 192
                or grammar[:16] != MAGIC or struct.unpack_from('>I', grammar, 16)[0] != 3
                or sha(grammar[128:]) != rule['grammar_payload_sha256']):
            raise ValueError('POS/grammar compatibility set differs')
        raw, current = read_fixed(row['body'], 64*1024*1024)
        if current != body['signature'] or sha(raw[128:]) != rule['physical_version']:
            raise ValueError('Physical dictionary changed since inspection')
        if len(raw) < 248:
            raise ValueError('Truncated REV body')
        kind, comment, pos, count = struct.unpack_from('>4I', raw, 128)
        offset = 248+2*(comment+pos)
        if kind != 3 or count != rule['count'] or offset+3*count > len(raw):
            raise ValueError('Expected REV dictionary layout required')
        normalized = bytearray(raw)
        for edit in rule['edits']:
            position = offset+count+2*edit['serial']
            if struct.unpack_from('>H', raw, position)[0] != edit['after']:
                raise ValueError('Approved POS transition differs')
            struct.pack_into('>H', normalized, position, edit['before'])
        if sha(normalized[128:]) != rule['sharing_version']:
            raise ValueError('Dictionary changed beyond approved POS edits')
        self._inputs = [dict(path=str(path), signature=signature) for path, signature in
                        ((self.hinsi, hinsi_signature), (self.grammar, grammar_signature))]
        return rule['sharing_version']

    def verification_inputs(self):
        return [dict(item) for item in self._inputs+self.rule_inputs]


class BoundCompatibility:
    """Ephemeral proof for an Observer; never changes its durable shared pin."""
    def __init__(self, compatibility, row, proof):
        import wnn_fixed_frequency_binding as bindings
        if ('compatibility_inputs' not in proof or proof['dictionary'] != compatibility.rule['dictionary']
                or row['body'] != proof['body']['path']
                or row['dictionary_version'] != compatibility.rule['sharing_version']):
            raise ValueError('Verified compatible body required')
        self.body = row['body']
        self.sharing_version = row['dictionary_version']
        self.physical_version = compatibility.rule['physical_version']
        self.proof = copy.deepcopy(proof)
        bindings.verify_files([self.proof])

    def verify_current(self):
        import wnn_fixed_frequency_binding as bindings
        bindings.verify_files([self.proof])

    def cache_identity(self):
        return sha(json.dumps(dict(physical_version=self.physical_version,
                                  inputs=self.proof['compatibility_inputs']), sort_keys=True).encode())

    def resolve(self, value):
        if value != self.physical_version:
            raise ValueError('Unknown physical body in observation')
        self.verify_current()
        return self.sharing_version


def reviewed(runtime, dictionary_root):
    """Load only a rule covered by the immutable runtime distribution manifest.

    Missing rules keep the old strict behavior. A present but invalid rule stops
    before dictionary RPC. Existing (old) physical bodies do not use the alias.
    """
    runtime, dictionary_root = Path(runtime), Path(dictionary_root)
    path = runtime/'wnn_dictionary_compatibility.json'
    if not path.exists():
        return None
    raw, rule_signature = read_fixed(path, 32768, runtime_metadata=True)
    manifest, manifest_signature = read_fixed(runtime/'manifest.json', 1024*1024, runtime_metadata=True)
    files = json.loads(manifest)['files']
    if files.get(path.name) != sha(raw):
        raise ValueError('Compatibility rule is outside reviewed runtime manifest')
    rule = json.loads(raw)
    result = PosCompatibility(rule, hinsi=dictionary_root.parent/'hinsi.data',
                              grammar=dictionary_root/'pubdic/full.fzk')
    result.rule_inputs = [dict(path=str(path), signature=rule_signature),
                          dict(path=str(runtime/'manifest.json'), signature=manifest_signature)]
    return result


def bound_catalog(compatibility, rows, proofs):
    result = {}
    by_name = {row['dictionary']: row for row in rows}
    for proof in proofs:
        if 'compatibility_inputs' in proof:
            if compatibility is None:
                raise ValueError('Explicit rule required for compatibility proof')
            result[proof['dictionary']] = BoundCompatibility(compatibility, by_name[proof['dictionary']], proof)
    return result


def saved_version(compatibility, name, path, physical_version, count):
    """Keep catalog/control keys stable only for the reviewed POS-only body.

    Callers still check that their own read/export remains unchanged. Unknown
    bodies keep their physical version; they cannot acquire the old shared key.
    """
    if (compatibility is None or name != compatibility.rule['dictionary']
            or physical_version == compatibility.rule['sharing_version']):
        return physical_version
    row = dict(dictionary=name, body=str(path), count=count,
               dictionary_version=compatibility.rule['sharing_version'])
    body = dict(version=physical_version, signature=signature(Path(path).stat()))
    return compatibility.sharing_version(row, body)
