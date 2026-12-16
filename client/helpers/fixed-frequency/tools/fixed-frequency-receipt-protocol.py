# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Private receipt protocol encoding. No sockets, fallback, timers or IO."""
import struct
import uuid

CAPABILITY=0x7f575302
APPLY=0x7f575303
LOOKUP=0x7f575304
CONSUME=0x7f575305
ROTATE=0x7f575306


def binding(value):
    if not isinstance(value,dict) or set(value)!={'nonce','environment_id','dictionary_id','body_id','frequency_id'}:
        raise ValueError('Complete receipt binding required')
    nonce=value['nonce']
    if not isinstance(nonce,list) or len(nonce)!=4:raise ValueError('128-bit process nonce required')
    for word in nonce:
        if type(word) is not int or not 0<=word<=0xffffffff:raise ValueError('Invalid process nonce')
    for name in ('environment_id','dictionary_id','body_id','frequency_id'):
        if type(value[name]) is not int or not 0<=value[name]<=0x7fffffff:raise ValueError('Invalid live binding')
    return value


def request(transaction_id,ticket,live):
    binding(live)
    ident=uuid.UUID(transaction_id)
    if str(ident)!=transaction_id or ident.version!=4:raise ValueError('Canonical UUID4 required')
    values=[]
    for name in ('serial',):values.append(ticket['word'][name])
    values.extend([ticket['before_encoded'],ticket['target_frequency']])
    for value in values:
        if type(value) is not int or not 0<=value<=0x7fffffff:raise ValueError('Invalid CAS argument')
    if values[1]>126 or values[2]>2063:raise ValueError('CAS argument exceeds experimental range')
    return dict(version=1,transaction_id=transaction_id,binding=live,arguments=values)


def packet(value,operation):
    if operation not in (APPLY,LOOKUP,CONSUME):raise ValueError('Explicit receipt operation required')
    if not isinstance(value,dict) or set(value)!={'version','transaction_id','binding','arguments'} or value['version']!=1:
        raise ValueError('Invalid durable receipt request')
    live=binding(value['binding']);ident=uuid.UUID(value['transaction_id'])
    if str(ident)!=value['transaction_id'] or ident.version!=4:raise ValueError('Invalid request ID')
    args=value['arguments']
    if not isinstance(args,list) or len(args)!=3:raise ValueError('Invalid durable arguments')
    for item in args:
        if type(item) is not int or not 0<=item<=0x7fffffff:raise ValueError('Invalid durable argument')
    if args[1]>126 or args[2]>2063:raise ValueError('Invalid CAS range')
    words=[operation]+live['nonce']+list(struct.unpack('!4I',ident.bytes))
    for name in ('environment_id','dictionary_id','body_id','frequency_id'):words.append(live[name])
    return struct.pack('!16I',*(words+args))


def response(raw):
    if not isinstance(raw,bytes) or len(raw)!=12:raise ValueError('Complete fixed-size reply required')
    status,encoded,ima=struct.unpack('!3i',raw)
    if status not in (0,1):raise ValueError('No confirmed CAS result: '+str(status))
    if not 0<=encoded<=126 or ima not in (0,1):raise ValueError('Invalid CAS reply')
    return dict(status='applied' if status==1 else 'conflict',encoded=encoded,ima=ima)


def rotation_packet(live):
    binding(live)
    return struct.pack('!6I',ROTATE,*live['nonce'],live['environment_id'])
