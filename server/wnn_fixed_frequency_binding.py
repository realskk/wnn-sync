# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""現用の正逆辞書構成を照合する。RPC・保存・接続pinの書換えは行わない。"""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import struct

MAGIC = bytes.fromhex('a3d7a3eea3eea4cea5d5a5a1a5a4a5eb')


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def signature(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def path_inside(root, relative):
    path = Path(relative)
    if path.is_absolute() or '..' in path.parts or not path.parts:
        raise ValueError('Relative catalog path required')
    logical = root/path
    real = logical.resolve(strict=True)
    if not real.is_relative_to(root.resolve(strict=True)):
        raise ValueError('Dictionary path escaped root')
    return logical


def catalog(text, root, enrolled):
    """設定TSVと参加済み26辞書の版を対応付ける。udは構成だけ照合する。"""
    root = Path(root)
    if not root.is_absolute():
        raise ValueError('Absolute dictionary root required')
    versions = {}
    for row in enrolled:
        if (not isinstance(row, dict) or set(row) != {'dictionary', 'dictionary_version', 'count'}
                or not isinstance(row['dictionary'], str) or row['dictionary'] in versions
                or not re.fullmatch('[0-9a-f]{64}', row['dictionary_version'])
                or type(row['count']) is not int or not 0 < row['count'] <= 10000000):
            raise ValueError('Enrolled catalog differs')
        versions[row['dictionary']] = row
    result = []
    names = set()
    paths = set()
    for line in text.splitlines():
        if not line or line.startswith('#'):
            continue
        fields = line.split('\t')
        if len(fields) != 6:
            raise ValueError('Six catalog fields required')
        name, body, frequency, priority, body_rw, frequency_rw = fields
        if not re.fullmatch('[a-z0-9][a-z0-9-]{0,127}', name) or name in names:
            raise ValueError('Distinct dictionary names required')
        names.add(name)
        fixed = name != 'ud'
        if (body_rw != ('0' if fixed else '1') or frequency_rw != '1'
                or not re.fullmatch('-?[0-9]{1,3}', priority) or not -100 <= int(priority) <= 100
                or (fixed and frequency == '-') or (not fixed and frequency != '-')):
            raise ValueError('Unexpected dictionary policy')
        row = dict(dictionary=name, priority=int(priority), fixed=fixed)
        for key, relative in (('body', body), ('frequency', frequency)):
            if relative == '-':
                row[key] = None
                continue
            path = path_inside(root, relative.replace('{user}', 'skk'))
            real = str(path.resolve(strict=True))
            if real in paths:
                raise ValueError('Distinct dictionary files required')
            paths.add(real)
            row[key] = str(path)
        if fixed:
            if name not in versions:
                raise ValueError('Unenrolled fixed dictionary')
            row.update(dictionary_version=versions[name]['dictionary_version'], count=versions[name]['count'])
        result.append(row)
    if len(versions) != 26 or len(result) != 27 or names != set(versions) | {'ud'}:
        raise ValueError('Known 26 fixed dictionaries and ud required')
    return result


def header(path, kind, full_hash=False):
    """頻度はヘッダだけ。本体の版は先頭128バイトを除く既存形式。生ヘッダは出力しない。"""
    logical = Path(path)
    real = logical.resolve(strict=True)
    fd = os.open(real, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb', buffering=0) as stream:
        before = os.fstat(stream.fileno())
        # 外部頻度はjserver用グループとの共有書込み(0660)を許可する。
        # 固定本体のグループ書込みと、全ファイルのその他ユーザー書込みは拒否する。
        forbidden = 0o022 if kind == 1 else 0o002
        if not stat.S_ISREG(before.st_mode) or before.st_mode & forbidden:
            raise ValueError('Unexpected file kind or mode: %s (kind=%d mode=%s)'
                             % (path, kind, oct(stat.S_IMODE(before.st_mode))))
        raw = stream.read(192)
        if len(raw) != 192 or raw[:16] != MAGIC or struct.unpack('>I', raw[16:20])[0] != kind:
            raise ValueError('Wnn header differs')
        count = struct.unpack('>I', raw[140:144] if kind == 1 else raw[160:164])[0]
        if not 0 < count <= 10000000:
            raise ValueError('Dictionary count differs')
        version = None
        if full_hash:
            value = hashlib.sha256(raw[128:])
            while True:
                block = stream.read(1024*1024)
                if not block:
                    break
                value.update(block)
            version = value.hexdigest()
        if signature(before) != signature(os.fstat(stream.fileno())):
            raise ValueError('Dictionary file changed during inspection')
    if logical.resolve(strict=True) != real or signature(real.stat()) != signature(before):
        raise ValueError('Dictionary path changed during inspection')
    return dict(count=count, version=version, binding=raw[48:76] if kind == 1 else raw[128:156],
                signature=signature(before), realpath=str(real))


def files(rows, *, compatibility=None):
    proofs = []
    for row in rows:
        if not row['fixed']:
            continue
        body = header(row['body'], 1, full_hash=True)
        frequency = header(row['frequency'], 2)
        version = body['version']
        used_compatibility = False
        if version != row['dictionary_version'] and compatibility is not None:
            version = compatibility.sharing_version(row, body)
            used_compatibility = True
        if (version != row['dictionary_version'] or body['count'] != row['count']
                or frequency['count'] != row['count'] or body['binding'] != frequency['binding']):
            raise ValueError('Enrolled body/frequency binding differs: '+row['dictionary'])
        # 頻度値・ヘッダ内のパスワード等を記録しない。
        proofs.append(dict(dictionary=row['dictionary'], body=dict(path=row['body'], signature=body['signature'],
                            realpath=body['realpath']), frequency_path=row['frequency'],
                            frequency_count=frequency['count'], frequency_binding=frequency['binding'].hex()))
        if used_compatibility:
            proofs[-1]['compatibility_inputs'] = compatibility.verification_inputs()
    return proofs


def verify_files(proofs):
    # 学習で変わる頻度ファイルのmtimeは固定しない。本体の版だけを再利用する。
    for proof in proofs:
        for item in proof.get('compatibility_inputs', []):
            if signature(Path(item['path']).stat()) != tuple(item['signature']):
                raise ValueError('Compatibility POS/grammar changed since verification')
        body = proof['body']
        path = Path(body['path'])
        if str(path.resolve(strict=True)) != body['realpath'] or signature(path.stat()) != tuple(body['signature']):
            raise ValueError('Dictionary body changed since verification')
        frequency = header(proof['frequency_path'], 2)
        if frequency['count'] != proof['frequency_count'] or frequency['binding'].hex() != proof['frequency_binding']:
            raise ValueError('External frequency binding changed')


def attest(value, rows, process, endpoint='127.0.0.1:0'):
    """照合済み版を持つcatalogと二環境の一覧を対応付ける。processは外側で前後照合する。"""
    if endpoint != '127.0.0.1:0' or not isinstance(process, dict) or not process:
        raise ValueError('Explicit local process proof required')
    if not isinstance(value, dict) or set(value) != {'environments'}:
        raise ValueError('Inventory required')
    environments = value['environments']
    if not isinstance(environments, list) or len(environments) != 2:
        raise ValueError('Normal and reverse inventories required')
    expected = {}
    for row in rows:
        expected[str(Path(row['body']).resolve(strict=True))] = row
    if len(expected) != 27:
        raise ValueError('Known complete catalog required')
    stable = []
    session = []
    shared_ids = {}
    env_ids = set()
    for env, name, direction in zip(environments, ('skk', 'skkR'), (0, 1)):
        if (not isinstance(env, dict) or set(env) != {'name', 'id', 'rows'} or env['name'] != name
                or type(env['id']) is not int or env['id'] < 0 or env['id'] in env_ids
                or not isinstance(env['rows'], list) or len(env['rows']) != 27):
            raise ValueError('Existing normal/reverse environment differs')
        env_ids.add(env['id'])
        seen = set()
        dictionary_ids = set()
        body_ids = set()
        frequency_ids = set()
        bindings = []
        for actual in env['rows']:
            if not isinstance(actual, list) or len(actual) != 17:
                raise ValueError('Inventory row differs')
            for index in (0,1,2,3,4,5,6,7,13,14,15,16):
                if type(actual[index]) is not int:
                    raise ValueError('Inventory integer required')
            # 現用のサーバー側ファイルだけを使い、クライアント送信ファイルは許可しない。
            if (actual[15] != 1 or not isinstance(actual[9], str) or '!' in actual[9]
                    or not Path(actual[9]).is_absolute()):
                raise ValueError('Server-local body required')
            row = expected.get(str(Path(actual[9]).resolve(strict=True)))
            if row is None or row['dictionary'] in seen or actual[0] in dictionary_ids:
                raise ValueError('Unexpected or duplicate dictionary')
            seen.add(row['dictionary'])
            dictionary_ids.add(actual[0])
            if actual[1] in body_ids or (actual[2] >= 0 and actual[2] in frequency_ids):
                raise ValueError('Distinct loaded dictionary objects required')
            body_ids.add(actual[1])
            frequency_ids.add(actual[2])
            fixed = row['fixed']
            if (actual[0] < 0 or actual[1] < 0 or actual[3] != int(fixed) or actual[4] != 0
                    or actual[5] != 1 or actual[6] != row['priority'] or actual[7] != direction
                    or actual[13] != 3):
                raise ValueError('Dictionary flags, priority or direction differ')
            if fixed:
                if (actual[2] < 0 or actual[16] != 1 or not isinstance(actual[10], str)
                        or '!' in actual[10] or not Path(actual[10]).is_absolute()
                        or Path(actual[10]).resolve(strict=True) != Path(row['frequency']).resolve(strict=True)
                        or actual[14] != row['count']):
                    raise ValueError('External frequency or word count differs')
            elif actual[2] != -1 or actual[10] != '':
                raise ValueError('ud internal frequency differs')
            pair = (actual[1], actual[2])
            if direction and pair != shared_ids.get(row['dictionary']):
                raise ValueError('Normal/reverse files are not the same loaded objects')
            shared_ids[row['dictionary']] = pair
            bindings.append(dict(dictionary=row['dictionary'], dictionary_id=actual[0], body_id=actual[1], frequency_id=actual[2]))
        if len(seen) != 27:
            raise ValueError('Incomplete environment')
        session.append(dict(environment=name, environment_id=env['id'], bindings=sorted(bindings,key=lambda x:x['dictionary'])))
    for row in sorted(rows,key=lambda x:x['dictionary']):
        stable.append(dict(row))
    return dict(version=1, stable=dict(endpoint=endpoint, dictionaries=stable),
                session=dict(process=process, environments=session))


def transition(previous, current, *, application_phase, target_clear, checkpoint_complete):
    """再接続の判定だけ。基準/要求ID/観測pinを書き換える権限は持たない。"""
    allowed = (None, 'prepared', 'writing', 'saved', 'publishing', 'complete')
    if (application_phase not in allowed or type(target_clear) is not bool
            or type(checkpoint_complete) is not bool):
        raise ValueError('Explicit recovery state required')
    for binding in (previous, current):
        if not isinstance(binding, dict) or set(binding) != {'version','stable','session'} or type(binding['version']) is not int or binding['version'] != 1:
            raise ValueError('Versioned binding required')
    if previous['stable'] != current['stable']:
        return 'configuration-review'
    # PIDが同じでも開始時刻・環境ID等の変化を検出する。
    if application_phase not in (None, 'complete') or not target_clear or not checkpoint_complete:
        return 'recover-before-rebind'
    if previous['session'] == current['session']:
        return 'retained'
    # SAVE/新しい観測/二重計上しない基準更新の完了までは旧pinを置換しない。
    return 'saved-reconciliation-required'


def selection(binding, name, environment='skk', *, private_test=False):
    """検証済み構成から、単一RPCの数値IDとパスを取り出す。"""
    if binding.get('version') != 1 or environment not in (('standard-a',) if private_test else ('skk','skkR')):
        raise ValueError('Verified normal binding required')
    rows=binding['stable']['dictionaries']
    selected=[]
    for row in rows:
        if row['dictionary']==name and row['fixed']:
            selected.append(row)
    environments=[]
    for item in binding['session']['environments']:
        if item['environment']==environment:
            environments.append(item)
    if len(selected)!=1 or len(environments)!=1:
        raise ValueError('Unique fixed selection required')
    row=selected[0];env=environments[0];matches=[]
    for item in env['bindings']:
        if item['dictionary']==name:matches.append(item)
    if len(matches)!=1:raise ValueError('Unique loaded dictionary required')
    ids=matches[0]
    return dict(endpoint=binding['stable']['endpoint'],environment=environment,env=env['environment_id'],
                dic=ids['dictionary_id'],body_id=ids['body_id'],hindo_id=ids['frequency_id'],count=row['count'],
                catalog_size=len(rows),body=row['body'],frequency=row['frequency'])
