# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""実辞書モードの配置時照合。試用データを本番の操作台帳に持ち込まない。"""
from contextlib import closing
import json
from pathlib import Path
import uuid

from wnn_web_catalog import versions, metadata


def validate_ready(config):
    """Explicit barrier prepared from all client readiness reports.

    This validates deployment identity, not a live availability/health claim.
    Receipt state alone determines whether an individual edit was saved.
    """
    path=Path(config.get('WNN_WEB_READY_FILE',''))
    if not path.is_absolute() or path.is_symlink() or not path.is_file():
        raise ValueError('全端末の準備確認記録が必要です')
    record=json.loads(path.read_text())
    if set(record)!={'version','catalog_id','stream_id','targets','dictionaries'} or record['version']!=1:
        raise ValueError('Web有効化記録が不正です')
    if record['catalog_id'] != metadata(config['WNN_WEB_CATALOG'])['catalog_id']:
        raise ValueError('Web索引の版が準備時と異なります')
    targets=config.get('WNN_WEB_TARGETS')
    if not isinstance(targets,dict) or not targets or record['targets']!=targets:
        raise ValueError('対象端末の確認記録が異なります')
    for target,label in targets.items():
        if str(uuid.UUID(target))!=target or not isinstance(label,str) or not label:
            raise ValueError('対象端末の識別が不正です')
    catalog=versions(config['WNN_WEB_CATALOG'])
    if record['dictionaries']!=catalog:
        raise ValueError('対象辞書の版が異なります')
    actions=config.get('WNN_WEB_ACTIONS')
    if actions is None: raise ValueError('本番の制御台帳が必要です')
    with closing(actions.connect()) as db:
        stream=db.execute('SELECT stream_id FROM control_stream').fetchone()[0]
        if record['stream_id']!=stream:
            raise ValueError('配信する制御台帳が異なります')
    # The deployment creates UD using the existing journal/backend. Test-copy
    # backends have an explicit class and cannot be supplied as a live service.
    ud=config.get('WNN_WEB_UD')
    if ud is not None:
        from wnn_web_preview_data import PreviewDictionary
        reader=getattr(ud.reader,'__self__',None)
        if isinstance(reader,PreviewDictionary):
            raise ValueError('試用udを実辞書モードに使えません')
    return record


def live_app(settings):
    """Construct the UI using existing production journals and explicit readiness.

    Construction does not append a change, apply a dictionary operation, or
    initialize a database. Only authenticated confirmed POST requests mutate.
    """
    from wnn_command_backend import CommandBackend
    from wnn_http_apply import CurrentApplier
    from wnn_web_actions import Actions
    from wnn_web_saved_ud import SavedUd
    from wnn_web_ud import UdService
    from wnn_web_ui import create_app
    config=json.loads(Path(settings).read_text())
    if config.get('version')!=1:raise ValueError('Explicit live deployment settings required')
    secret=Path(config['secret']).read_bytes()
    if len(secret)!=32:raise ValueError('Dedicated live UI secret required')
    backend=CommandBackend(**config['backend'])
    applier=CurrentApplier(config['journal'],config['host'],backend,
                           target_lock_file=config['target_lock'],
                           origin_directory=config['origin_directory'],origin_identity=config['origin_identity'])
    reader=SavedUd(config['backend']['dictionary'],config['dtoa'])
    ud=UdService(config['history'],reader.search,applier,browser=reader.browse,counter=reader.total)
    return create_app(dict(SECRET_KEY=secret,SESSION_COOKIE_NAME='wnn_web_live',
        WNN_AUTH_USER=config['auth_user'],WNN_WEB_MODE='live',
        WNN_WEB_CATALOG=config['catalog'],WNN_WEB_FREQUENCIES=config['frequencies'],
        WNN_WEB_ACTIONS=Actions(config['actions']),WNN_WEB_UD=ud,
        WNN_WEB_READY_FILE=config['ready'],WNN_WEB_TARGETS=config['targets']))
