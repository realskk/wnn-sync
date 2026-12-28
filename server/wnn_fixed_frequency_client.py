# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""通常用の固定頻度HTTPS接続。認証はメモリだけに保持し、要求IDを作り直さない。"""
import base64
import http.client
import json
from wnn_frequency_store import canonical
import math
import os
from pathlib import Path
import ssl
import stat
from urllib.parse import urlsplit

from wnn_fixed_frequency_store import contribution, word, text
from wnn_frequency_store import identifier, integer
from wnn_frequency_model import quantize
from wnn_change_log import unique_object

MAX_REQUEST = 16384
MAX_RESPONSE = 262144


class TransportError(Exception):
    """認証文字列・生の例外を含めず、失敗分類だけを親へ返す。"""
    def __init__(self, code, http_status=None, *, details=None):
        super().__init__(code)
        self.code = code
        self.http_status = http_status
        self.details = {} if details is None else dict(details)


def decode(data):
    def reject(_):
        raise ValueError('Nonfinite JSON rejected')
    return json.loads(data.decode('utf-8'), object_pairs_hook=unique_object, parse_constant=reject)


def private_json(path, maximum=65536):
    path = Path(path)
    if not path.is_absolute():
        raise ValueError('Explicit local configuration required')
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        st = os.fstat(stream.fileno())
        if (not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid()
                or st.st_nlink != 1 or stat.S_IMODE(st.st_mode) != 0o600):
            raise ValueError('Owned private configuration required')
        raw = stream.read(maximum+1)
    if len(raw) > maximum:
        raise ValueError('Configuration exceeds bound')
    return decode(raw)


def profile(value):
    if (not isinstance(value, dict) or set(value) != {'client_version','server_url','auth_user','source',
            'epoch_id','participant_id','capture_id','timeout','dictionaries'}
            or type(value['client_version']) is not int or value['client_version'] != 1):
        raise ValueError('Explicit fixed-frequency client profile required')
    url = urlsplit(value['server_url'])
    if (url.scheme != 'https' or not url.hostname or url.username is not None or url.password is not None
            or url.query or url.fragment or not url.path.endswith('/')
            or any(part == '..' for part in url.path.split('/'))
            or any(ord(c)<33 or ord(c)>126 or c == '\\' for c in value['server_url'])):
        raise ValueError('Explicit HTTPS endpoint required')
    if url.port is not None and not 1 <= url.port <= 65535:
        raise ValueError('HTTPS port out of range')
    text(value['auth_user']);text(value['source'])
    if ':' in value['auth_user']:
        raise ValueError('Basic user must not contain a colon')
    for key in ('epoch_id','participant_id','capture_id'):
        identifier(value[key])
    timeout = value['timeout']
    if type(timeout) not in (int,float) or not math.isfinite(timeout) or not 0 < timeout <= 60:
        raise ValueError('Bounded HTTPS timeout required')
    rows = value['dictionaries']
    if not isinstance(rows, list) or not 1 <= len(rows) <= 26:
        raise ValueError('Bounded fixed dictionary catalog required')
    names = set()
    for row in rows:
        if not isinstance(row, dict) or set(row) != {'dictionary','dictionary_version','count'}:
            raise ValueError('Dictionary profile shape differs')
        word(dict(dictionary=row['dictionary'],dictionary_version=row['dictionary_version'],serial=0))
        if row['dictionary'] in names or type(row['count']) is not int or not 1 <= row['count'] <= 10000000:
            raise ValueError('Distinct bounded fixed dictionaries required')
        names.add(row['dictionary'])
    return value


class Client:
    def __init__(self, configuration, password, *, context=None):
        self.profile = decode(json.dumps(profile(configuration)).encode())
        self.url = urlsplit(self.profile['server_url'])
        self.catalog = {}
        for row in self.profile['dictionaries']:
            self.catalog[row['dictionary']] = row
        if not isinstance(password, str) or not 0 < len(password.encode('utf-8')) <= 4096:
            raise ValueError('Bounded in-memory password required')
        self._authorization = 'Basic '+base64.b64encode((self.profile['auth_user']+':'+password).encode('utf-8')).decode('ascii')
        self.context = ssl.create_default_context() if context is None else context
        if self.context.verify_mode != ssl.CERT_REQUIRED or not self.context.check_hostname:
            raise ValueError('Verified TLS context required')

    def key(self, value):
        key = word(value)
        row = self.catalog.get(key['dictionary'])
        if row is None or key['dictionary_version'] != row['dictionary_version'] or key['serial'] >= row['count']:
            raise ValueError('Word is outside the configured fixed catalog')
        return key

    def validate_request(self, operation, body):
        if operation == 'controls':
            if (not isinstance(body,dict) or set(body) != {'control_version','dictionary','dictionary_version','after','limit'}
                    or type(body['control_version']) is not int or body['control_version'] != 1
                    or type(body['limit']) is not int or body['limit'] != 1):
                raise ValueError('Bounded fixed control request required')
            self.key(dict(dictionary=body['dictionary'],dictionary_version=body['dictionary_version'],serial=0))
            integer(body['after'])
        elif operation == 'control-receipts':
            from wnn_fixed_frequency_controls import check_state
            if (not isinstance(body,dict) or set(body) != {'control_version','epoch_id','participant_id','source','stream_id','records'}
                    or type(body['control_version']) is not int or body['control_version'] != 1
                    or not isinstance(body['records'],list) or not 1<=len(body['records'])<=100):
                raise ValueError('Bounded control receipts required')
            identifier(body['stream_id'])
            for key in ('epoch_id','participant_id','source'):
                if body[key] != self.profile[key]: raise ValueError('Receipt participant differs')
            seen=set()
            for item in body['records']:
                check_state(item);self.key(item['word'])
                key=tuple(item['word'][k] for k in ('dictionary','dictionary_version','serial'))
                if key in seen: raise ValueError('Duplicate control receipt')
                seen.add(key)
        elif operation == 'contributions':
            contribution(body)
            for key in ('epoch_id','participant_id','source'):
                if body[key] != self.profile[key]:
                    raise ValueError('Contribution belongs to another client')
            self.key(body['word'])
        elif operation == 'state':
            if (not isinstance(body,dict) or set(body) != {'fixed_frequency_version','kind','word'}
                    or type(body['fixed_frequency_version']) is not int or body['fixed_frequency_version'] != 1
                    or body['kind'] != 'state'):
                raise ValueError('Explicit fixed state request required')
            self.key(body['word'])
        elif operation == 'changes':
            if (not isinstance(body,dict) or set(body) != {'fixed_frequency_version','kind','dictionary','dictionary_version','after','limit'}
                    or type(body['fixed_frequency_version']) is not int or body['fixed_frequency_version'] != 1
                    or body['kind'] != 'changes' or type(body['limit']) is not int or not 1 <= body['limit'] <= 8):
                raise ValueError('Bounded fixed changes request required')
            self.key(dict(dictionary=body['dictionary'],dictionary_version=body['dictionary_version'],serial=0))
            integer(body['after'])
        else:
            raise ValueError('Unsupported fixed-frequency operation')

    def state(self, value, expected_word=None):
        if (not isinstance(value,dict) or set(value) != {'epoch_id','word','initial_frequency',
                'target_frequency','expected_frequency','revision','contributions'}
                or value['epoch_id'] != self.profile['epoch_id']):
            raise ValueError('Fixed state identity differs')
        self.key(value['word'])
        if expected_word is not None and value['word'] != expected_word:
            raise ValueError('Fixed state word differs')
        for key in ('initial_frequency','target_frequency','expected_frequency','revision'):
            integer(value[key])
        if value['initial_frequency'] > 2063 or not isinstance(value['contributions'],list) or len(value['contributions']) > 1024:
            raise ValueError('Fixed state values exceed bound')
        total = value['initial_frequency'];participants = set()
        for row in value['contributions']:
            if not isinstance(row,dict) or set(row) != {'participant_id','contribution_total'}:
                raise ValueError('Fixed cumulative contribution differs')
            identifier(row['participant_id']);integer(row['contribution_total'])
            if row['participant_id'] in participants:
                raise ValueError('Duplicate state participant')
            participants.add(row['participant_id'])
            total = integer(total+row['contribution_total'])
        if total != value['target_frequency'] or quantize(total) != value['expected_frequency']:
            raise ValueError('Fixed aggregate or rounded value differs')

    def validate_response(self, operation, body, response):
        if not isinstance(response,dict):
            raise ValueError('Fixed response object required')
        if operation == 'control-receipts':
            expected=dict(control_version=1,stream_id=body['stream_id'],target=body['participant_id'],
                          status='saved',records=body['records'])
            if canonical(response) != canonical(expected):
                raise ValueError('Control receipt acknowledgement differs')
            return response
        if operation == 'controls':
            from wnn_fixed_frequency_controls import check_state
            if (set(response) != {'control_version','stream_id','after','next_sequence','has_more','records'}
                    or type(response['control_version']) is not int or response['control_version'] != 1
                    or type(response['after']) is not int or response['after'] != body['after']
                    or type(response['next_sequence']) is not int or response['next_sequence'] < body['after']
                    or type(response['has_more']) is not bool or not isinstance(response['records'],list)
                    or len(response['records']) > 100):
                raise ValueError('Bounded matching fixed control page required')
            identifier(response['stream_id'])
            if (response['has_more'] or response['records']) and response['next_sequence'] == body['after']:
                raise ValueError('Fixed control cursor made no progress')
            for row in response['records']:
                check_state(row);self.key(row['word'])
                if any(row['word'][key] != body[key] for key in ('dictionary','dictionary_version')):
                    raise ValueError('Control belongs to another dictionary')
            return response
        if operation == 'changes':
            if (set(response) != {'epoch_id','after','next_sequence','has_more','records'}
                    or response['epoch_id'] != self.profile['epoch_id'] or response['after'] != body['after']
                    or type(response['has_more']) is not bool or not isinstance(response['records'],list)
                    or len(response['records']) > body['limit']):
                raise ValueError('Fixed change page differs')
            integer(response['after'])
            integer(response['next_sequence'])
            previous = body['after']
            for row in response['records']:
                if not isinstance(row,dict) or set(row) != {'sequence','state'}:
                    raise ValueError('Fixed change record differs')
                integer(row['sequence'])
                if not previous < row['sequence'] <= response['next_sequence']:
                    raise ValueError('Fixed sequence order differs')
                self.state(row['state'])
                if (row['state']['word']['dictionary'] != body['dictionary']
                        or row['state']['word']['dictionary_version'] != body['dictionary_version']):
                    raise ValueError('Change belongs to another dictionary')
                previous = row['sequence']
            if response['next_sequence'] < body['after'] or (response['has_more'] and not response['records']):
                raise ValueError('Fixed cursor regressed')
        else:
            expected = {'fixed_frequency_version','status','persisted','applied','state'}
            if operation == 'contributions':expected.add('receipt')
            if (set(response) != expected or type(response['fixed_frequency_version']) is not int
                    or response['fixed_frequency_version'] != 1 or response['applied'] is not False
                    or response['persisted'] is not (operation == 'contributions')):
                raise ValueError('Fixed receipt envelope differs')
            self.state(response['state'], body['word'])
            if operation == 'state':
                if response['status'] != 'state':raise ValueError('State status differs')
            else:
                receipt = response['receipt']
                if (response['status'] not in ('accepted','unchanged','replayed')
                        or not isinstance(receipt,dict) or set(receipt) != {'request_id','accepted_revision','result'}
                        or receipt['request_id'] != body['request_id'] or receipt['result'] not in ('accepted','unchanged')):
                    raise ValueError('Contribution receipt differs')
                if response['status'] != 'replayed' and response['status'] != receipt['result']:
                    raise ValueError('Receipt result differs from response status')
                accepted_total = 0
                for row in response['state']['contributions']:
                    if row['participant_id'] == self.profile['participant_id']:
                        accepted_total = row['contribution_total']
                if accepted_total < body['contribution_total']:
                    raise ValueError('Accepted cumulative value is missing')
                integer(receipt['accepted_revision'])
                if receipt['accepted_revision'] > response['state']['revision']:
                    raise ValueError('Receipt revision exceeds state')
        return response

    def request(self, operation, body):
        self.validate_request(operation, body)
        data = json.dumps(body,ensure_ascii=False,separators=(',',':'),allow_nan=False).encode('utf-8')
        if len(data) > MAX_REQUEST:raise ValueError('Request exceeds bound')
        connection = http.client.HTTPSConnection(self.url.hostname,self.url.port or 443,
                                                timeout=self.profile['timeout'],context=self.context)
        phase='connect'
        try:
            connection.connect()
            phase='request'
            connection.request('POST',self.url.path+'fixed-frequency/'+operation,body=data,
                               headers={'Content-Type':'application/json','Accept':'application/json',
                                        'Authorization':self._authorization,'Connection':'close'})
            phase='response_headers'
            response = connection.getresponse()
            if response.status != 200:
                raise TransportError('http_status',response.status)
            if (response.getheader('Content-Type','').split(';')[0].strip().lower() != 'application/json'
                    or response.getheader('Content-Encoding','identity') != 'identity'):
                raise TransportError('response_encoding')
            length = response.getheader('Content-Length')
            if length is not None and (not length.isdecimal() or not 0 < int(length) <= MAX_RESPONSE):
                raise TransportError('response_length')
            phase='response_body'
            raw = response.read(MAX_RESPONSE+1)
            # A bounded read can return early on EOF even with Content-Length.
            # Discard partial data, including a syntactically valid JSON prefix.
            if length is not None and len(raw)<int(length):
                raise TransportError('transport_error',details={'cause':'IncompleteRead'})
            if len(raw)>MAX_RESPONSE or (length is not None and len(raw)!=int(length)):
                raise TransportError('response_length')
            try:
                return self.validate_response(operation,body,decode(raw))
            except (ValueError,KeyError,TypeError,UnicodeError) as error:
                raise TransportError('response_validation') from error
        except TransportError as error:
            error.details.update(operation=operation,phase=phase)
            raise
        except (OSError,http.client.HTTPException) as error:
            # 生の例外文は認証文字列や応答本文を含み得るので保持しない。
            details=dict(operation=operation,phase=phase,cause=type(error).__name__)
            number=getattr(error,'errno',None)
            if type(number) is int:details['errno']=number
            raise TransportError('transport_error',details=details) from error
        finally:
            connection.close()
