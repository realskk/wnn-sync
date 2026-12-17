# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Bounded private ledger exchange. Stable delivery receipts and durable inbox.
Transport is supplied by the caller; this component performs no HTTP or RPC.
"""
import importlib.util
import sys
import json
from pathlib import Path

HERE=Path(__file__).resolve().parent
# -Iでもsys.pathを広げず、同じ私有ソースのloaderだけを共有する。
_loader_path = HERE / 'fixed-frequency-modules.py'
_loader_key = '_wnn_fixed_frequency_loader:' + str(_loader_path)
if _loader_key not in sys.modules:
    _loader_spec = importlib.util.spec_from_file_location(_loader_key, _loader_path)
    _loader = importlib.util.module_from_spec(_loader_spec)
    _loader_spec.loader.exec_module(_loader)
    sys.modules[_loader_key] = _loader
load = sys.modules[_loader_key].load

planner=load('apply_plan','fixed-frequency-apply-plan.py')


class Exchange:
    def __init__(self,transfer):self.transfer=transfer;self.observation=transfer.observation

    def initialize(self):
        # 明示的な試験導入だけ。紛失したDB/参加者を自動で作り直さない。
        with self.transfer._connection() as connection:
            with connection:
                connection.execute('BEGIN IMMEDIATE');self.transfer._meta(connection)
                connection.execute('CREATE TABLE exchange_meta (singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL, cursor INTEGER NOT NULL)')
                connection.execute('INSERT INTO exchange_meta VALUES (1,1,0)')
                connection.execute('CREATE TABLE exchange_delivery (request_id TEXT PRIMARY KEY, body TEXT NOT NULL, receipt TEXT NOT NULL)')
                connection.execute('CREATE TABLE exchange_inbox (serial INTEGER PRIMARY KEY, body TEXT NOT NULL)')
                connection.execute('CREATE TABLE exchange_seen (serial INTEGER PRIMARY KEY, revision INTEGER NOT NULL)')

    def _meta(self,connection):
        self.transfer._meta(connection)
        row=connection.execute('SELECT * FROM exchange_meta WHERE singleton=1').fetchone()
        if row is None or row['version']!=1:raise ValueError('Explicit exchange initialization required')
        return row

    def _common(self,connection,state):
        serial=planner.ledger.word(state['word'])['serial']
        row=connection.execute('SELECT total FROM transfer_totals WHERE serial=?',(serial,)).fetchone()
        local=row['total'] if row else 0;sharing=self.transfer.sharing
        key=dict(dictionary=sharing['dictionary'],dictionary_version=sharing['dictionary_version'],serial=serial)
        # 構造/論理値/epoch/自端末の累積が失われていないことを共通のplanで検証。
        planner.plan(key,sharing['epoch_id'],sharing['participant_id'],local,0,state)
        return serial,local

    def _inbox(self,connection,state):
        serial,local=self._common(connection,state)
        old=connection.execute('SELECT body FROM exchange_inbox WHERE serial=?',(serial,)).fetchone()
        if old:
            previous=json.loads(old['body'])
            if state['revision']<previous['revision']:return
            if state['revision']==previous['revision'] and state!=previous:
                raise ValueError('Common state changed without a revision')
        connection.execute('INSERT INTO exchange_inbox VALUES (?,?) ON CONFLICT(serial) DO UPDATE SET body=excluded.body',
                           (serial,planner.ledger.canonical(state)))

    def send(self,accept,check=lambda:None,checkpoint=lambda _:None):
        with self.transfer._connection() as connection:
            self._meta(connection)
            rows=connection.execute('SELECT r.body FROM transfer_requests r LEFT JOIN exchange_delivery d ON d.request_id=r.request_id WHERE d.request_id IS NULL ORDER BY r.rowid LIMIT 8').fetchall()
        sent=0
        for row in rows:
            check();body=json.loads(row['body']);response=accept(body);checkpoint('ledger-accepted');check()
            if (type(response.get('fixed_frequency_version')) is not int or response.get('fixed_frequency_version')!=1 or response.get('persisted') is not True
                    or response.get('applied') is not False or response.get('status') not in ('accepted','unchanged','replayed')
                    or response['receipt']['request_id']!=body['request_id']):
                raise ValueError('Explicit matching ledger receipt required')
            planner.integer(response['receipt']['accepted_revision'])
            with self.transfer._connection() as connection:
                with connection:
                    connection.execute('BEGIN IMMEDIATE');self._meta(connection)
                    serial,local=self._common(connection,response['state'])
                    owner=0
                    for item in response['state']['contributions']:
                        if item['participant_id']==body['participant_id']:owner=item['contribution_total']
                    if (response['state']['word']!=body['word'] or owner<body['contribution_total']
                            or response['receipt']['accepted_revision']>response['state']['revision']):
                        raise ValueError('Ledger receipt does not cover this contribution')
                    connection.execute('INSERT INTO exchange_delivery VALUES (?,?,?)',
                        (body['request_id'],row['body'],planner.ledger.canonical(response['receipt'])))
                    self._inbox(connection,response['state'])
            sent+=1;checkpoint('delivery-committed')
        return sent

    def receive(self,fetch,check=lambda:None,checkpoint=lambda _:None):
        with self.transfer._connection() as connection:after=self._meta(connection)['cursor']
        check();page=fetch(after);check()
        if (set(page)!={'epoch_id','after','next_sequence','has_more','records'}
                or page['epoch_id']!=self.transfer.sharing['epoch_id'] or page['after']!=after
                or type(page['next_sequence']) is not int or page['next_sequence']<after
                or type(page['has_more']) is not bool or not isinstance(page['records'],list)
                or len(page['records'])>8 or (page['has_more'] and not page['records'])):
            raise ValueError('Bounded matching change page required')
        previous=after
        with self.transfer._connection() as connection:
            with connection:
                connection.execute('BEGIN IMMEDIATE')
                if self._meta(connection)['cursor']!=after:raise ValueError('Exchange cursor changed')
                for record in page['records']:
                    check()
                    if (set(record)!={'sequence','state'} or type(record['sequence']) is not int
                            or not previous<record['sequence']<=page['next_sequence']):
                        raise ValueError('Change sequence differs')
                    self._inbox(connection,record['state']);previous=record['sequence']
                connection.execute('UPDATE exchange_meta SET cursor=? WHERE singleton=1',(page['next_sequence'],))
                checkpoint('inbox-staged')
        checkpoint('inbox-committed')
        return len(page['records']),page['has_more']

    def plans(self,reconcile_only=False):
        state=self.observation._state();baseline=self.observation._read(state['reference']);tickets=[]
        with self.transfer._connection() as connection:
            with connection:
                connection.execute('BEGIN IMMEDIATE');self._meta(connection)
                disabled=getattr(self.observation,'disabled_serials',lambda:())()
                if disabled:
                    # Exclude bans before LIMIT, so eight banned words cannot
                    # starve enabled words later in the inbox. Keep their inbox
                    # records intact for application after a future restore.
                    connection.execute('CREATE TEMP TABLE exchange_disabled(serial INTEGER PRIMARY KEY)')
                    connection.executemany('INSERT INTO exchange_disabled VALUES(?)',[(i,) for i in disabled])
                    rows=connection.execute('SELECT i.serial,i.body FROM exchange_inbox i LEFT JOIN exchange_disabled d ON i.serial=d.serial WHERE d.serial IS NULL ORDER BY i.serial LIMIT 8').fetchall()
                else:
                    rows=connection.execute('SELECT serial,body FROM exchange_inbox ORDER BY serial LIMIT 8').fetchall()
                for row in rows:
                    common=json.loads(row['body']);serial,local=self._common(connection,common)
                    received=connection.execute('SELECT revision FROM transfer_applied WHERE serial=?',(serial,)).fetchone()
                    seen=connection.execute('SELECT revision FROM exchange_seen WHERE serial=?',(serial,)).fetchone()
                    revision=max(received['revision'] if received else -1,seen['revision'] if seen else -1)
                    done=revision>=common['revision']
                    if not done and not reconcile_only:
                        if serial>=len(baseline):raise ValueError('Common serial outside baseline')
                        sharing=self.transfer.sharing
                        ticket=planner.plan(common['word'],sharing['epoch_id'],sharing['participant_id'],local,baseline[serial],common)
                        done=ticket['expected_encoded']==baseline[serial]
                        if not done:tickets.append(ticket)
                    if done:
                        connection.execute('INSERT INTO exchange_seen VALUES (?,?) ON CONFLICT(serial) DO UPDATE SET revision=max(revision,excluded.revision)',
                                           (serial,max(revision,common['revision'])))
                        connection.execute('DELETE FROM exchange_inbox WHERE serial=?',(serial,))
        return tickets

    def remaining(self):
        """Raw counts, including disabled entries retained for restoration."""
        return self.backlog(classify=False)[:2]

    def backlog(self,classify=True):
        """Count sent-side work, all inbox rows and the disabled subset."""
        with self.transfer._connection() as connection:
            self._meta(connection)
            pending=connection.execute('SELECT count(*) FROM transfer_requests r LEFT JOIN exchange_delivery d ON d.request_id=r.request_id WHERE d.request_id IS NULL').fetchone()[0]
            inbox=connection.execute('SELECT count(*) FROM exchange_inbox').fetchone()[0]
            held=0
            if inbox and classify:
                # 禁止解除時に使う受信記録は消さず、通常の反映待ちと分ける。
                for serial in set(getattr(self.observation,'disabled_serials',lambda:())()):
                    if connection.execute('SELECT 1 FROM exchange_inbox WHERE serial=?',(serial,)).fetchone():
                        held+=1
            return pending,inbox,held
