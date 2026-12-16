# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private durable CAS application coordinator; no RPC or HTTP on its own.
Only copied observation/transfer state below ~/tmp/codex is supported.
The caller validates the live binding and supplies explicit CAS/SAVE receipts.
"""
from contextlib import contextmanager
import importlib.util
import sys
import json
import os
from pathlib import Path
import uuid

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

apply=load('fixed_apply','fixed-frequency-apply-plan.py')
protocol=load('fixed_receipts','fixed-frequency-receipt-protocol.py')
transfer_module=load('fixed_transfer','fixed-frequency-transfer.py')
observer_module=transfer_module.observer_module
ReviewRequired=apply.ReviewRequired


class Application:
    journal_version=1
    def __init__(self, transfer, validate):
        if not callable(validate):raise ValueError('Live binding validator required')
        self.transfer=transfer
        self.observation=transfer.observation
        self.validate=validate
        self.path=self.observation.root/'application-current.json'

    def _read(self):
        try:fd=observer_module.regular(self.path)
        except FileNotFoundError:return None
        with os.fdopen(fd,'rb') as stream:data=stream.read(131073)
        if len(data)>131072:raise ReviewRequired('Oversized application journal')
        record=json.loads(data)
        if (record['version']!=self.journal_version or record['pin']!=self.observation.pin
                or record['sharing']!=self.transfer.sharing):
            raise ReviewRequired('Application identity differs')
        apply.identifier(record['transaction_id'])
        return record

    def _write(self,record):
        ref=self.observation._stage(uuid.uuid4().hex+'.journal.json',observer_module.encoded(record))
        self.observation._sync()
        os.replace(self.observation.root/ref['file'],self.path)
        self.observation._sync()

    def _gate(self):
        fd=observer_module.regular(self.observation.target_lock)
        with os.fdopen(fd,'rb') as stream:data=stream.read(39)
        if not data:return 'clear',None
        if len(data)!=38 or data[:1] not in (b'C',b'B') or data[-1:]!=b'\n':
            raise ReviewRequired('Invalid target gate')
        token=data[1:-1].decode();apply.identifier(token)
        return ('blocked' if data[:1]==b'B' else 'clear'),token

    def _set_gate(self,blocked,token):
        fd=os.open(self.observation.target_lock,os.O_RDWR|os.O_NOFOLLOW)
        try:
            data=(('B' if blocked else 'C')+token+'\n').encode()
            if os.pwrite(fd,data,0)!=len(data):raise ReviewRequired('Incomplete target gate write')
            os.ftruncate(fd,len(data));os.fsync(fd)
        finally:os.close(fd)

    @contextmanager
    def _edit(self):
        with observer_module.target_locked(self.observation) as target:
            with observer_module.locked(self.observation.root/'observation.lock') as store:
                self.observation._maintenance()
                self.validate();target();store();self.observation._version()
                yield
                target();store()

    def _owned(self,record):
        state,token=self._gate()
        if state!='blocked' or token!=record['transaction_id']:
            raise ReviewRequired('Application does not own the blocked gate')

    def _exact(self,record):
        state=self.observation._state()
        if state!=record['original']:raise ReviewRequired('Observation changed while applying')
        return state

    def arm(self,ticket,checkpoint=lambda _:None,transport=None):
        """Return a capability only after PREPARED, blocked gate and WRITING persist."""
        with self._edit():
            old=self._read();gate,_=self._gate()
            if gate!='clear' or (old and old['phase'] not in ('complete','aborted','conflict')):
                raise ReviewRequired('Recover the previous application before arming')
            state=self.observation._state()
            baseline=self.observation._read(state['reference'])
            # Validate and preflight without publishing a received-value baseline.
            apply.rebase(baseline,ticket,dict(status='applied',encoded=ticket['expected_encoded'],ima=0))
            if (ticket['word']['dictionary']!=self.transfer.sharing['dictionary']
                    or ticket['word']['dictionary_version']!=self.transfer.sharing['dictionary_version']
                    or ticket['epoch_id']!=self.transfer.sharing['epoch_id']
                    or ticket['participant_id']!=self.transfer.sharing['participant_id']):
                raise ReviewRequired('Application plan does not match enrollment')
            with self.transfer._connection() as connection:
                connection.execute('BEGIN')
                meta=self.transfer._meta(connection)
                if meta['generation']!=state['generation'] or json.loads(meta['head'])!=state['head']:
                    raise ReviewRequired('Consume all learning records before arming')
                row=connection.execute('SELECT total FROM transfer_totals WHERE serial=?',(ticket['word']['serial'],)).fetchone()
                received=connection.execute('SELECT revision FROM transfer_applied WHERE serial=?',(ticket['word']['serial'],)).fetchone()
                if received and ticket['revision']<received['revision']:
                    raise ReviewRequired('Common revision precedes a received application')
                if (row['total'] if row else 0)!=ticket['local_total']:
                    raise ReviewRequired('Local cumulative total changed')
            if old:
                self.observation._stage(uuid.uuid4().hex+'.completed-application.json',observer_module.encoded(old))
                self.observation._sync()
            record=dict(version=1,pin=self.observation.pin,sharing=self.transfer.sharing,
                        transaction_id=str(uuid.uuid4()),phase='prepared',ticket=ticket,
                        original=state,acknowledgement=None,saved_reference=None,publication=None)
            if transport is not None:
                record['request']=protocol.request(record['transaction_id'],ticket,transport)
            self._write(record);checkpoint('prepared')
            self._set_gate(True,record['transaction_id']);checkpoint('gate-blocked')
            record['phase']='writing';self._write(record);checkpoint('writing')
            return dict(transaction_id=record['transaction_id'],ticket=ticket)

    def _capability(self,capability):
        record=self._read()
        if (record is None or capability!=dict(transaction_id=record['transaction_id'],ticket=record['ticket'])):
            raise ReviewRequired('Application capability differs')
        return record

    def acknowledge(self,capability,response,checkpoint=lambda _:None):
        with self._edit():
            record=self._capability(capability);self._owned(record);self._exact(record)
            if 'request' in record:raise ReviewRequired('Bound request acknowledgement required')
            return self._acknowledge(record,response,checkpoint)

    def _acknowledge(self,record,response,checkpoint):
        if record['phase']!='writing':raise ReviewRequired('Not awaiting a CAS response')
        if (isinstance(response,dict) and set(response)=={'status','encoded','ima'}
                and response['status']=='conflict' and type(response['encoded']) is int
                and 0<=response['encoded']<=126 and type(response['ima']) is int and response['ima'] in (0,1)):
            record['phase']='conflict';record['acknowledgement']=response
            self._write(record);checkpoint('conflict-recorded')
            self._set_gate(False,record['transaction_id']);checkpoint('gate-cleared')
            return 'reobserve'
        baseline=self.observation._read(record['original']['reference'])
        apply.rebase(baseline,record['ticket'],response)
        record['acknowledgement']=response;record['phase']='applied'
        self._write(record);checkpoint('applied')
        return 'save-required'


    def resume_request(self,capability,live):
        """Return the exact persisted request; never mint a replacement ID."""
        with self._edit():
            record=self._capability(capability);self._owned(record);self._exact(record)
            if record['phase']!='writing' or 'request' not in record:
                raise ReviewRequired('No durable receipt request awaiting a result')
            expected=protocol.request(record['transaction_id'],record['ticket'],protocol.binding(live))
            if expected!=record['request']:
                raise ReviewRequired('Server instance or dictionary binding changed')
            protocol.packet(expected,protocol.LOOKUP)
            return expected

    def acknowledge_request(self,capability,request,raw,checkpoint=lambda _:None):
        """Transport must associate raw bytes with this exact outgoing request."""
        with self._edit():
            record=self._capability(capability);self._owned(record);self._exact(record)
            if 'request' not in record or request!=record['request']:
                raise ReviewRequired('Receipt belongs to another request')
            expected=protocol.request(record['transaction_id'],record['ticket'],request['binding'])
            if expected!=request:raise ReviewRequired('Durable request content differs')
            try:response=protocol.response(raw)
            except ValueError as error:raise ReviewRequired(str(error)) from error
            return self._acknowledge(record,response,checkpoint)

    def saved(self,capability,normalized,checkpoint=lambda _:None):
        """Caller must supply bytes only after actual SAVE/validated fresh receipt."""
        with self._edit():
            record=self._capability(capability);self._owned(record);self._exact(record)
            if record['phase']!='applied':raise ReviewRequired('Explicit CAS acknowledgement required before SAVE')
            serial=record['ticket']['word']['serial'];expected=record['ticket']['expected_encoded']
            if (not isinstance(normalized,bytes) or len(normalized)!=record['original']['reference']['length']
                    or normalized.translate(None,bytes(range(128)))
                    or not expected<=normalized[serial]<=126):
                raise ReviewRequired('SAVE receipt missing or applied value decreased')
            ref=self.observation._stage(uuid.uuid4().hex+'.saved.bin',normalized)
            self.observation._sync();checkpoint('save-proof-staged')
            record['saved_reference']=ref;record['phase']='saved'
            self._write(record);checkpoint('saved')

    def _finish(self,record,checkpoint):
        self._owned(record)
        state=self.observation._state()
        if record['phase']=='saved':
            if state!=record['original']:raise ReviewRequired('Observation changed before reference publication')
            baseline=self.observation._read(state['reference'])
            updated=apply.rebase(baseline,record['ticket'],record['acknowledgement'])
            saved=self.observation._read(record['saved_reference'])
            if saved[record['ticket']['word']['serial']]<record['ticket']['expected_encoded']:
                raise ReviewRequired('Saved proof differs')
            generation=uuid.uuid4().hex
            reference=self.observation._stage(generation+'.bin',updated)
            receipt=dict(transaction_id=record['transaction_id'],sharing=self.transfer.sharing,dictionary=self.transfer.sharing['dictionary'],
                         dictionary_version=self.transfer.sharing['dictionary_version'],
                         serial=record['ticket']['word']['serial'],before_encoded=record['ticket']['before_encoded'],
                         expected_encoded=record['ticket']['expected_encoded'],revision=record['ticket']['revision'],
                         acknowledgement=record['acknowledgement'],saved_reference=record['saved_reference'])
            proof=self.observation._stage(generation+'.application.json',observer_module.encoded(receipt))
            batch=dict(id=str(uuid.uuid4()),dictionary_version=self.transfer.sharing['dictionary_version'],
                       from_generation=state['generation'],to_generation=generation,previous=state['head'],
                       rows=[],kind='received-apply',receipt=proof)
            head=self.observation._stage(generation+'.batch.json',observer_module.encoded(batch))
            self.observation._sync();checkpoint('reference-staged')
            record['publication']=dict(state,generation=generation,reference=reference,head=head,
                                       pending_count=state['pending_count']+1)
            record['phase']='publishing';self._write(record);checkpoint('publication-planned')
        if record['phase']=='publishing':
            if state==record['original']:
                self.observation._publish(record['publication'],checkpoint)
            elif state!=record['publication']:
                raise ReviewRequired('Unknown observation branch during recovery')
            record['phase']='complete';self._write(record);checkpoint('completed')
        elif record['phase']=='complete':
            if state!=record['publication']:raise ReviewRequired('Completed reference differs under blocked gate')
        else:raise ReviewRequired('SAVE confirmation required before publication')
        self._set_gate(False,record['transaction_id']);checkpoint('gate-cleared')
        return 'complete'

    def publish(self,capability,checkpoint=lambda _:None):
        with self._edit():
            record=self._capability(capability)
            if record['phase']=='complete' and self._gate()[0]=='clear':return 'complete'
            return self._finish(record,checkpoint)

    def recover(self,checkpoint=lambda _:None):
        with self._edit():
            record=self._read()
            if record is None:
                if self._gate()[0]!='clear':raise ReviewRequired('Blocked gate has no application record')
                return 'idle'
            phase=record['phase'];gate,token=self._gate()
            if phase in ('complete','aborted','conflict'):
                if gate=='blocked':
                    self._owned(record)
                    if phase=='complete':return self._finish(record,checkpoint)
                    self._set_gate(False,record['transaction_id'])
                return phase
            if phase=='prepared':
                if gate=='blocked':self._owned(record)
                record['phase']='aborted';self._write(record)
                if gate=='blocked':self._set_gate(False,record['transaction_id'])
                return 'aborted'
            self._owned(record)
            if phase=='writing':raise ReviewRequired('CAS result unknown; never infer success from a matching value')
            if phase=='applied':return 'save-required'
            if phase in ('saved','publishing'):return self._finish(record,checkpoint)
            raise ReviewRequired('Unknown application phase')
