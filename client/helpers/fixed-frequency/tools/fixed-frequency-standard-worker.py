# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Bounded private standard-API apply/recovery worker core.
No default endpoint/transport and no process/timer installation. The caller must
provide verified private live-binding and bounded, cancellable transport methods.
An independent same-attempt writer must not outlive the worker lease/recovery check.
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
module=load('standard_application','fixed-frequency-standard-application.py')


def run(application, transport, ticket=None, checkpoint=lambda _:None):
    """At most one new write; recover unknown writes without replaying them.

    transport.open_writer(writer) -> exact acknowledged writer identity
    transport.write_once(plan) -> ordinary HINDO_SET response or IO failure
    transport.close_writer() ends the writer opened by THIS invocation
    transport.old_absent(writer) -> observed JS_WHO absence, not a timer guess
    transport.save_snapshot() -> normalized fresh snapshot AFTER explicit SAVE

    done means this local rebase is terminal, not that all shared values applied.
    The round driver must inspect exchange inbox/remaining and replan deficits.
    These method contracts require a real adapter; mock success is not IO proof.
    """
    with module.obs.locked(application.observation.root/'application-worker.lock',create=True):
        return _run_locked(application,transport,ticket,checkpoint)


def _run_locked(application, transport, ticket=None, checkpoint=lambda _:None):
    """Internal entry: caller already holds application-worker.lock throughout."""
    phase=application.recover(checkpoint)
    if phase in ('idle','complete'):
        application.transfer.consume(checkpoint)
        if ticket is None:
            return dict(status='done',new_write=False,rebased=False)
        application._ticket(ticket)
        if ticket['expected_encoded']==ticket['before_encoded']:
            return dict(status='done',new_write=False,rebased=False)
        capability=application.prepare(ticket,checkpoint)
        opened=False
        try:
            # open途中の失敗でもcloseを呼び、同じwriterを別のrunで開き直さない。
            opened=True
            writer=transport.open_writer(capability['writer'])
            checkpoint('writer-opened')
            plan=application.allow_write(capability,writer,checkpoint)
            transport.write_once(plan)
            checkpoint('write-returned')
        except OSError as error:
            return dict(status='retry',phase='await-quiesced-save',new_write=True,rebased=False,
                        failure_stage='open-or-write',error_type=type(error).__name__,error=str(error)[:512])
        finally:
            if opened:
                transport.close_writer()
        new_write=True
    elif phase=='await-quiesced-save':
        capability=application._cap(application._read())
        new_write=False
    else:
        raise module.ReviewRequired('Unexpected standard recovery phase')
    # 旧workerはleaseで除外済み。OPEN/書込をもう一度発行してはならない。
    try:
        absent=transport.old_absent(capability['writer'])
    except OSError as error:
        return dict(status='retry',phase='await-quiesced-save',new_write=new_write,rebased=False,
                    failure_stage='old-writer-check',error_type=type(error).__name__,error=str(error)[:512])
    if absent is not True:
        return dict(status='waiting-old-writer',new_write=new_write,rebased=False)
    checkpoint('old-writer-absent')
    try:
        normalized=transport.save_snapshot()
    except OSError as error:
        return dict(status='retry',phase='await-quiesced-save',new_write=new_write,rebased=False,
                    failure_stage='save-snapshot',error_type=type(error).__name__,error=str(error)[:512])
    checkpoint('fresh-saved-snapshot')
    evidence=dict(pin=application.observation.pin,writer=capability['writer'],old_absent=True,saved=True)
    application.saved_rebase(capability,normalized,evidence,checkpoint)
    application.publish(capability,checkpoint)
    application.transfer.consume(checkpoint)
    return dict(status='done',new_write=new_write,rebased=True)
