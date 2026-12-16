# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""udのWeb受付。既存の変更履歴と適用経路を利用する。"""
from datetime import datetime, timezone
from wnn_change_log import append_change, validate_word


class UdService:
    def __init__(self, history, reader, applier=None, *, browser=None, counter=None):
        self.history = history
        self.reader = reader
        self.applier = applier
        self.browser = browser
        self.counter = counter

    def search(self, query, match):
        return self.reader(query, match)

    def accept(self, change):
        # 確認画面で固定した日時/IDをそのまま再送し、再クリックで別操作を作らない。
        record = append_change(self.history, change)
        application = None
        error = None
        if self.applier is not None:
            try:
                application = self.applier(self.history, change['word'])
            except Exception:
                # 履歴受付を取り消さない。内部の接続情報はブラウザへ出さない。
                error = 'application_pending'
        return dict(operation_id=change['operation_id'], record=record,
                    application=application, error=error, status='accepted',
                    applied=bool(application and application.get('operation_id') == change['operation_id']
                                 and application.get('status') == 'saved'))


def change(operation, identifier, reading, surface, pos):
    if operation not in ('add', 'delete'):
        raise ValueError('udの操作が不正です')
    word = dict(dictionary='ud', reading=reading, surface=surface, part_of_speech=pos)
    validate_word(word)
    # 公開辞書へ変換できない文字を黙って落とさない。
    for field in ('reading', 'surface', 'part_of_speech'):
        word[field].encode('euc_jp')
    return dict(schema_version=2, operation_id=identifier, source='wnn-web-ui', operation=operation,
                occurred_at=datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.%fZ'), word=word)
