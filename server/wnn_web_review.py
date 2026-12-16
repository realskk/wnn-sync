# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""試用版の明示設定。現用の辞書・HTTP・頻度台帳を指定する入口は持たない。"""
from pathlib import Path
import json
import hashlib
from wnn_apply import initialize_journal
from wnn_http_apply import CurrentApplier
from wnn_web_actions import Actions
from wnn_web_preview_data import PreviewDictionary
from wnn_web_ud import UdService
from wnn_web_ui import create_app


def review_app(data):
    data = Path(data).resolve(strict=True)
    if (data/'review-only').read_text() != 'sandbox-v1\n':
        raise ValueError('試用専用データが必要です')
    secret = (data/'session.key').read_bytes()
    if len(secret) != 32:
        raise ValueError('試用版の秘密鍵が不正です')
    backend = PreviewDictionary(data/'ud.sqlite3')
    ud = UdService(data/'history.sqlite3', backend.search,
                   CurrentApplier(data/'progress.sqlite3', 'web-review-copy', backend,
                                  target_lock_file=data/'ud-target.lock'),
                   browser=backend.browse, counter=backend.total)
    return create_app(dict(SECRET_KEY=secret, WNN_AUTH_USER='skk', WNN_WEB_MODE='sandbox',
                           SESSION_COOKIE_NAME='wnn_web_preview_'+hashlib.sha256(str(data).encode()).hexdigest()[:12],
                           WNN_WEB_CATALOG=str(data/'catalog.sqlite3'),
                           WNN_WEB_UD_CAPTURED_AT=json.loads((data/'ud-capture.json').read_text())['captured_at'] if (data/'ud-capture.json').exists() else None,
                           WNN_WEB_FREQUENCIES=str(data/'frequencies.sqlite3') if (data/'frequencies.sqlite3').is_file() else None,
                           WNN_WEB_ACTIONS=Actions(data/'actions.sqlite3'), WNN_WEB_UD=ud))
