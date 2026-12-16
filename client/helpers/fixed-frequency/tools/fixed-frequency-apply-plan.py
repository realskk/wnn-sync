# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private fixed-frequency apply planning; no RPC, IO, hooks or timers.
Durable write intent and baseline publication are the caller's responsibility.
"""
import importlib.util
import sys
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

ledger=load('fixed_ledger','fixed-frequency-ledger.py')
from wnn_frequency_model import expand,quantize,ReviewRequired,Deferred
from wnn_frequency_store import identifier,integer


def encoded(value):
    integer(value)
    for candidate in range(127):
        if expand(candidate)==value:return candidate
    raise ReviewRequired('Not an observable enabled frequency')


def plan(key, epoch, participant, local_total, before, common, last_revision=-1):
    key=ledger.word(key);identifier(epoch);identifier(participant);integer(local_total)
    if type(before) is not int or not 0<=before<=126:
        raise ReviewRequired('Enabled normalized local frequency required')
    if not isinstance(common,dict) or set(common)!={
        'epoch_id','word','initial_frequency','target_frequency','expected_frequency','revision','contributions'
    }:
        raise ReviewRequired('Complete common state required')
    if common['epoch_id']!=epoch or ledger.word(common['word'])!=key:
        raise ReviewRequired('Common dictionary identity or epoch differs')
    integer(common['revision'])
    if type(last_revision) is not int or last_revision < -1:
        raise ReviewRequired('Invalid previous revision')
    if common['revision']<last_revision:raise Deferred('Older common revision')
    base=common['initial_frequency'];encoded(base)
    if not isinstance(common['contributions'],list):raise ReviewRequired('Contribution list required')
    total=base;owner=0;seen=set()
    for row in common['contributions']:
        if not isinstance(row,dict) or set(row)!={'participant_id','contribution_total'}:
            raise ReviewRequired('Invalid common contribution')
        ident=row['participant_id'];identifier(ident);integer(row['contribution_total'])
        if ident in seen:raise ReviewRequired('Duplicate participant')
        seen.add(ident);total=integer(total+row['contribution_total'])
        if ident==participant:owner=row['contribution_total']
    integer(common['target_frequency']);integer(common['expected_frequency'])
    if total!=common['target_frequency'] or quantize(total)!=common['expected_frequency']:
        raise ReviewRequired('Common logical/rounded total differs')
    if owner>local_total:raise ReviewRequired('Server knows missing local cumulative growth')
    goal=integer(total-owner+local_total)
    expected=encoded(quantize(goal))
    if expected<before:raise ReviewRequired('Application would decrease frequency')
    return dict(word=key,epoch_id=epoch,participant_id=participant,local_total=local_total,
                revision=common['revision'],before_encoded=before,target_frequency=goal,
                expected_encoded=expected)


def validate_rebase(count,before,ticket,response):
    """Validate one sparse replacement without copying the baseline array."""
    if not isinstance(ticket,dict) or set(ticket)!={
        'word','epoch_id','participant_id','local_total','revision','before_encoded',
        'target_frequency','expected_encoded'
    }:
        raise ReviewRequired('Validated application ticket required')
    key=ledger.word(ticket['word'])
    identifier(ticket['epoch_id']);identifier(ticket['participant_id'])
    for name in ('local_total','revision','before_encoded','target_frequency','expected_encoded'):
        integer(ticket[name])
    if (not 0<=ticket['before_encoded']<=ticket['expected_encoded']<=126
            or ticket['expected_encoded']!=encoded(quantize(ticket['target_frequency']))):
        raise ReviewRequired('Application ticket values differ')
    if not isinstance(response,dict) or set(response)!={'status','encoded','ima'}:
        raise ReviewRequired('Explicit CAS acknowledgement required')
    if response['status']=='conflict':raise Deferred('CAS saw intervening learning; observe and replan')
    if (response['status']!='applied' or type(response['encoded']) is not int
            or response['encoded']!=ticket['expected_encoded']
            or type(response['ima']) is not int or response['ima'] not in (0,1)):
        raise ReviewRequired('CAS result unknown or differs')
    serial=key['serial']
    if type(count) is not int or not 0<=serial<count or before!=ticket['before_encoded']:
        raise ReviewRequired('Observation baseline changed')
    return serial,ticket['expected_encoded']


def rebase(baseline,ticket,response):
    """Replace only an acknowledged word; a matching readback is not an ack."""
    if not isinstance(baseline,bytes):raise ReviewRequired('Immutable baseline bytes required')
    if not isinstance(ticket,dict) or 'word' not in ticket:
        raise ReviewRequired('Validated application ticket required')
    serial=ledger.word(ticket['word'])['serial']
    before=baseline[serial] if serial<len(baseline) else None
    serial,value=validate_rebase(len(baseline),before,ticket,response)
    result=bytearray(baseline);result[serial]=value
    return bytes(result)
