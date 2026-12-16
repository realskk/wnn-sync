# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private durable standard-API rebase using existing binary/SQLite stores.
No network on its own. Caller holds application-worker.lock across RPC calls,
validates live binding, ends all old writers and supplies a fresh saved snapshot.
Unlike the CAS coordinator this deliberately permits uncertain learning loss.
"""
import json
import os
import uuid
import importlib.util
from pathlib import Path
import sys

HERE=Path(__file__).resolve().parent
_loader_path=HERE/'fixed-frequency-modules.py'
_loader_key='_wnn_fixed_frequency_loader:' + str(_loader_path)
if _loader_key not in sys.modules:
    _spec=importlib.util.spec_from_file_location(_loader_key, _loader_path)
    _loader=importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(_loader)
    sys.modules[_loader_key]=_loader
load=sys.modules[_loader_key].load
legacy=load('standard_base', 'fixed-frequency-application.py')
receipt=load('standard_receipt', 'fixed-frequency-standard-receipt.py')
apply=legacy.apply
obs=legacy.observer_module
ReviewRequired=obs.ReviewRequired


class Application(legacy.Application):
    """Version 3 cannot be mistaken for an old CAS-success journal."""
    journal_version=3

    def _unsupported(self, *args, **kwargs):
        raise ReviewRequired('CAS interface is unavailable for standard application')

    arm = acknowledge = acknowledge_request = resume_request = saved = _unsupported

    def _ticket(self, ticket):
        if not isinstance(ticket, dict) or set(ticket) != {
            'word','epoch_id','participant_id','local_total','revision','before_encoded',
            'target_frequency','expected_encoded'
        }:
            raise ReviewRequired('Explicit standard application ticket required')
        sharing=self.transfer.sharing
        expected=dict(dictionary=sharing['dictionary'], dictionary_version=sharing['dictionary_version'],
                      serial=ticket['word'].get('serial')) if isinstance(ticket['word'],dict) else None
        if (ticket['word'] != expected or ticket['epoch_id'] != sharing['epoch_id']
                or ticket['participant_id'] != sharing['participant_id']):
            raise ReviewRequired('Standard ticket belongs to another enrollment')
        for name in ('local_total','revision','before_encoded','target_frequency','expected_encoded'):
            apply.integer(ticket[name])
        apply.integer(ticket['word']['serial'])
        if (not 0 <= ticket['before_encoded'] <= ticket['expected_encoded'] <= 126
                or apply.expand(ticket['expected_encoded']) != apply.quantize(ticket['target_frequency'])):
            raise ReviewRequired('Standard ticket frequency differs')

    def _read(self):
        try:
            descriptor=obs.regular(self.path)
        except FileNotFoundError:
            return None
        with os.fdopen(descriptor,'rb') as stream:
            data=stream.read(131073)
        if len(data)>131072:
            raise ReviewRequired('Bounded standard application journal required')
        record=json.loads(data)
        if (not isinstance(record,dict) or set(record) != {
                'version','kind','pin','sharing','transaction_id','writer','phase','ticket',
                'original','saved_reference','publication'}
                or type(record['version']) is not int or record['version'] != 3
                or record['kind'] != 'standard-api' or record['pin'] != self.observation.pin
                or record['sharing'] != self.transfer.sharing
                or record['phase'] not in ('prepared','writing','saved','publishing','complete')):
            raise ReviewRequired('Standard application journal identity or format differs')
        if record['writer'] != receipt.writer(record['transaction_id']):
            raise ReviewRequired('Standard writer correlation differs')
        self._ticket(record['ticket'])
        return record

    def _capability(self, capability):
        record=self._read()
        if record is None or capability != self._cap(record):
            raise ReviewRequired('Standard application capability differs')
        return record

    @staticmethod
    def _cap(record):
        return dict(transaction_id=record['transaction_id'], ticket=record['ticket'], writer=record['writer'])

    def prepare(self, ticket, checkpoint=lambda _:None):
        self._ticket(ticket)
        with self._edit():
            old=self._read()
            if self._gate()[0] != 'clear' or (old is not None and old['phase'] != 'complete'):
                raise ReviewRequired('Recover standard application before a new write')
            state=self.observation._state()
            baseline=self.observation._read(state['reference'])
            serial=ticket['word']['serial']
            if (not 0 <= serial < len(baseline) or baseline[serial] != ticket['before_encoded']
                    or state['pending_count'] >= 1024):
                raise ReviewRequired('Standard baseline or observation queue differs')
            with self.transfer._connection() as connection:
                connection.execute('BEGIN')
                meta=self.transfer._meta(connection)
                if meta['generation'] != state['generation'] or json.loads(meta['head']) != state['head']:
                    raise ReviewRequired('Consume existing learning before preparing')
                row=connection.execute('SELECT total FROM transfer_totals WHERE serial=?',(serial,)).fetchone()
                previous=connection.execute('SELECT revision FROM transfer_applied WHERE serial=?',(serial,)).fetchone()
                if (row['total'] if row else 0) != ticket['local_total']:
                    raise ReviewRequired('Confirmed cumulative changed')
                if previous and ticket['revision'] < previous['revision']:
                    raise ReviewRequired('Common revision went backwards')
            if old is not None:
                self.observation._stage(uuid.uuid4().hex+'.completed-application.json',obs.encoded(old))
                self.observation._sync()
            transaction=str(uuid.uuid4())
            record=dict(version=3,kind='standard-api',pin=self.observation.pin,sharing=self.transfer.sharing,
                        transaction_id=transaction,writer=receipt.writer(transaction),phase='prepared',
                        ticket=ticket,original=state,saved_reference=None,publication=None)
            self._write(record);checkpoint('prepared')
            self._set_gate(True,transaction);checkpoint('gate-blocked')
            return self._cap(record)

    def allow_write(self, capability, opened_writer, checkpoint=lambda _:None):
        """Caller has observed JS_OPEN/CONNECT success for this unique writer."""
        with self._edit():
            record=self._capability(capability)
            self._owned(record);self._exact(record)
            if record['phase'] != 'prepared' or opened_writer != record['writer']:
                raise ReviewRequired('Cannot replay armed write or use another writer')
            record['phase']='writing'
            self._write(record);checkpoint('writing')
            # 展開済みの表現可能値を渡し、標準APIの整数範囲を超えない。
            return dict(serial=record['ticket']['word']['serial'],
                        frequency=apply.expand(record['ticket']['expected_encoded']))

    def saved_rebase(self, capability, normalized, evidence, checkpoint=lambda _:None):
        """Evidence comes from validated worker IO, never from frequency equality."""
        with self._edit():
            record=self._capability(capability)
            self._owned(record);self._exact(record)
            if record['phase'] not in ('prepared','writing'):
                raise ReviewRequired('Recover already recorded saved rebase first')
            expected=dict(pin=self.observation.pin,writer=record['writer'],old_absent=True,saved=True)
            if (not isinstance(evidence,dict) or evidence != expected
                    or evidence.get('old_absent') is not True or evidence.get('saved') is not True):
                raise ReviewRequired('Old writer disappearance and saved fresh read required')
            serial=record['ticket']['word']['serial']
            if (not isinstance(normalized,bytes) or len(normalized) != record['original']['reference']['length']
                    or normalized.translate(None,bytes(range(128)))
                    or not record['ticket']['before_encoded'] <= normalized[serial] <= 126):
                raise ReviewRequired('Saved standard rebase value or shape differs')
            reference=self.observation._stage(uuid.uuid4().hex+'.saved.bin',normalized)
            self.observation._sync();checkpoint('save-proof-staged')
            record['saved_reference']=reference;record['phase']='saved'
            self._write(record);checkpoint('saved')

    def _finish(self, record, checkpoint):
        self._owned(record)
        state=self.observation._state()
        if record['phase']=='saved':
            if state != record['original']:
                raise ReviewRequired('Observation changed before standard rebase')
            baseline=self.observation._read(state['reference'])
            saved=self.observation._read(record['saved_reference'])
            ticket=record['ticket'];serial=ticket['word']['serial']
            if len(saved) != len(baseline) or not ticket['before_encoded'] <= saved[serial] <= 126:
                raise ReviewRequired('Saved rebase proof differs')
            updated=bytearray(baseline);updated[serial]=saved[serial]
            generation=uuid.uuid4().hex
            reference=self.observation._stage(generation+'.bin',bytes(updated))
            proof=dict(standard_rebase_version=1,transaction_id=record['transaction_id'],sharing=self.transfer.sharing,
                       serial=serial,before_encoded=ticket['before_encoded'],expected_encoded=ticket['expected_encoded'],
                       settled_encoded=saved[serial],revision=ticket['revision'],saved_reference=record['saved_reference'],
                       writer=record['writer'],outcome='observation-rebased')
            receipt.validate(proof,self.transfer.sharing,len(baseline))
            proof_ref=self.observation._stage(generation+'.application.json',obs.encoded(proof))
            batch=dict(id=str(uuid.uuid4()),dictionary_version=self.transfer.sharing['dictionary_version'],
                       from_generation=state['generation'],to_generation=generation,previous=state['head'],
                       rows=[],kind='received-standard-rebase',receipt=proof_ref)
            head=self.observation._stage(generation+'.batch.json',obs.encoded(batch))
            self.observation._sync();checkpoint('reference-staged')
            record['publication']=dict(state,generation=generation,reference=reference,head=head,
                                       pending_count=state['pending_count']+1)
            record['phase']='publishing';self._write(record);checkpoint('publication-planned')
        if record['phase']=='publishing':
            if state == record['original']:
                self.observation._publish(record['publication'],checkpoint)
            elif state != record['publication']:
                raise ReviewRequired('Unknown standard rebase branch')
            record['phase']='complete';self._write(record);checkpoint('completed')
        elif record['phase']=='complete':
            if state != record['publication']:
                raise ReviewRequired('Completed standard rebase differs under blocked gate')
        else:
            raise ReviewRequired('Saved fresh read required before standard publication')
        self._set_gate(False,record['transaction_id']);checkpoint('gate-cleared')
        return 'complete'

    def recover(self, checkpoint=lambda _:None):
        with self._edit():
            record=self._read()
            gate,token=self._gate()
            if record is None:
                if gate != 'clear':
                    raise ReviewRequired('Blocked gate without standard journal')
                return 'idle'
            if record['phase']=='complete' and gate=='clear':
                return 'complete'
            if gate=='clear' and record['phase']=='prepared':
                self._set_gate(True,record['transaction_id'])
            self._owned(record)
            if record['phase'] in ('prepared','writing'):
                self._exact(record)
                return 'await-quiesced-save'
            return self._finish(record,checkpoint)
