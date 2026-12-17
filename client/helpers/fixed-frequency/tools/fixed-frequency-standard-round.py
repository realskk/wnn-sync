# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Bounded PRIVATE standard-API observation/exchange/application round core.
No CLI, HTTP configuration, default endpoint, scheduler or production installation.
Caller supplies enrolled stores, cancellable IO and live-binding validation.
"""
import importlib.util
from pathlib import Path
import sys

HERE=Path(__file__).resolve().parent
_loader_path=HERE/'fixed-frequency-modules.py'
_loader_key='_wnn_fixed_frequency_loader:' + str(_loader_path)
if _loader_key not in sys.modules:
    _spec=importlib.util.spec_from_file_location(_loader_key,_loader_path)
    _loader=importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(_loader)
    sys.modules[_loader_key]=_loader
load=sys.modules[_loader_key].load
worker=load('standard_worker','fixed-frequency-standard-worker.py')
checkpoint_module=load('checkpoint','fixed-frequency-checkpoint.py')
exchange_module=load('exchange','fixed-frequency-exchange.py')


def run(application, transport, accept, fetch, *, max_applications=8,
        checkpoint_batches=64, check=lambda:None, checkpoint=lambda _:None,
        controls=None, fetch_controls=None):
    """One send page, one receive page and at most eight new word writes.

    Recover old writes BEFORE observing. Unknown writes are never replayed.
    A stopped round retains its ordinary journals/inbox/request IDs for next run.
    Cancellation exceptions propagate after releasing leases/owned writer sockets;
    IO helpers must provide their own bounded cancellation and child collection.
    """
    if type(max_applications) is not int or not 1 <= max_applications <= 8:
        raise ValueError('Bounded standard round application count required')
    if type(checkpoint_batches) is not int or not 1 <= checkpoint_batches <= 1024:
        raise ValueError('Bounded standard round checkpoint threshold required')
    if (controls is None) != (fetch_controls is None):
        raise ValueError('Control store and feed must be configured together')
    if controls is not None:
        controls.attach(transport)
    transfer=application.transfer
    observation=application.observation
    exchange=exchange_module.Exchange(transfer)
    cleaner=checkpoint_module.Checkpoint(transfer)
    summary=dict(status='complete',recovered_checkpoint=0,recovered_application=0,
                 sent=0,fetched=0,applied=0,new_writes=0,checkpoints=0,feed_has_more=False)
    phase='checkpoint-recovery'
    def boundary(point):
        check();checkpoint(point);check()
    def deferred(result):
        summary.update(status='incomplete',phase='application',waiting=result['status'],application_result=result)
        return summary
    try:
        check()
        try:maintenance=cleaner._json(cleaner.path)
        except FileNotFoundError:maintenance=None
        if maintenance and maintenance.get('phase') != 'complete':
            cleaner.run(boundary,check=check)
            summary['recovered_checkpoint']=1
        with worker.module.obs.locked(observation.root/'application-worker.lock',create=True):
            # 整理部品のleaseとは重ねない。同じlease内で回復・観測・反映を進める。
            phase='application-recovery'
            check();application.validate()
            record=application._read()
            pending=(record is not None and record['phase'] != 'complete') or application._gate()[0] != 'clear'
            result=worker._run_locked(application,transport,checkpoint=boundary)
            if pending:summary['recovered_application']=1
            if result['status'] != 'done':return deferred(result)
            if controls is not None:
                phase='controls'
                # Finish uncertain local writes even while HTTPS is unavailable.
                # No new control write is started by this recovery-only pass.
                summary['control_recovery']=controls.run(transport,checkpoint=boundary,recover_only=True)
                if summary['control_recovery']['status'] != 'done':
                    summary.update(status='incomplete',phase='controls')
                    return summary
                check();controls.receive(fetch_controls(controls.cursor()))
                summary['controls']=controls.run(transport,checkpoint=boundary)
                if summary['controls']['status'] != 'done':
                    summary.update(status='incomplete',phase='controls')
                    return summary
            phase='observation'
            check();summary['observation']=observation.observe()['status']
            transfer.consume(boundary)
            phase='sending'
            summary['sent']=exchange.send(accept,check,boundary)
            phase='receiving'
            summary['fetched'],summary['feed_has_more']=exchange.receive(fetch,check,boundary)
            phase='application'
            tickets=exchange.plans()
            for ticket in tickets[:max_applications]:
                check()
                result=worker._run_locked(application,transport,ticket,boundary)
                summary['new_writes']+=int(result['new_write'])
                if result['status'] != 'done':return deferred(result)
                summary['applied']+=int(result['rebased'])
            exchange.plans(reconcile_only=True)
            remaining,inbox,held=exchange.backlog()
            summary.update(send_remaining=remaining,inbox_remaining=inbox,disabled_held=held)
            if summary['feed_has_more'] or remaining or inbox>held:summary['status']='incomplete'
            need_checkpoint=observation._state()['pending_count'] >= checkpoint_batches
        phase='checkpoint'
        if need_checkpoint:
            check();cleaner.run(boundary,check=check);summary['checkpoints']=1
        summary['phase']='complete'
        return summary
    except OSError as error:
        # 不確定な送信も同じ要求IDで再試行。入力不正や取消はここでは握り潰さない。
        summary.update(status='incomplete',phase=phase,error=type(error).__name__)
        return summary
