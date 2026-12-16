# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""固定辞書頻度の受付・照会。明示有効化とHTTPS認証を必須にする。"""
import json
import sqlite3
from pathlib import Path
from flask import jsonify, request
from werkzeug.exceptions import BadRequest, UnsupportedMediaType, RequestEntityTooLarge

from wnn_change_log import unique_object
from wnn_frequency_store import FrequencyConflict
from wnn_web_actions import Conflict


def install(app, ledger, principal):
    def enabled():
        if app.config.get('WNN_FIXED_FREQUENCY_ENABLED') is not True:
            return jsonify(error='fixed_frequency_not_configured'), 503
        if (not isinstance(principal, str) or not principal
                or not request.is_secure or request.environ.get('REMOTE_USER') != principal):
            return jsonify(error='authentication_required'), 403
        if request.args:
            raise BadRequest()
        return None

    def read_json():
        if request.mimetype != 'application/json':
            raise UnsupportedMediaType()
        data = request.stream.read(16385)
        if len(data)>16384:
            raise RequestEntityTooLarge()
        try:
            return json.loads(data.decode('utf-8'), object_pairs_hook=unique_object)
        except (ValueError, UnicodeError) as error:
            raise BadRequest() from error

    def storage(function):
        try:
            return jsonify(function())
        except FrequencyConflict as error:
            return jsonify(error=error.code), 403 if error.code in {'principal_mismatch', 'participant_not_registered'} else 409
        except Conflict:
            return jsonify(error='control_receipt_conflict'), 409
        except ValueError:
            return jsonify(error='invalid_fixed_frequency_request'), 400
        except OSError:
            return jsonify(error='storage_unavailable'), 503
        except sqlite3.OperationalError as error:
            code=getattr(error,'sqlite_errorcode',0)&255
            if code in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):
                return jsonify(error='storage_busy'), 503, {'Retry-After': '1'}
            if code in (sqlite3.SQLITE_CANTOPEN,sqlite3.SQLITE_READONLY,sqlite3.SQLITE_PERM):
                return jsonify(error='storage_unavailable'),503
            raise

    @app.post('/fixed-frequency/controls')
    def controls():
        unavailable = enabled()
        if unavailable is not None:
            return unavailable
        service = app.config.get('WNN_FIXED_CONTROLS')
        if service is None:
            return jsonify(error='fixed_controls_not_configured'), 503
        body = read_json()
        if (not isinstance(body,dict) or set(body) != {'control_version','dictionary','dictionary_version','after','limit'}
                or type(body['control_version']) is not int or body['control_version'] != 1):
            raise BadRequest()
        return storage(lambda: service.changes(body['dictionary'],body['dictionary_version'],body['after'],body['limit']))

    @app.post('/fixed-frequency/control-receipts')
    def control_receipts():
        unavailable = enabled()
        if unavailable is not None: return unavailable
        service = app.config.get('WNN_FIXED_CONTROLS')
        if service is None: return jsonify(error='fixed_controls_not_configured'), 503
        body = read_json()
        if (not isinstance(body,dict) or set(body) != {'control_version','epoch_id','participant_id','source','stream_id','records'}
                or type(body['control_version']) is not int or body['control_version'] != 1):
            raise BadRequest()
        def save():
            from wnn_fixed_frequency_store import identifier, word, text
            from wnn_fixed_frequency_controls import check_state
            identifier(body['participant_id']);identifier(body['stream_id']);text(body['source'])
            records=body['records']
            if not isinstance(records,list) or not 1<=len(records)<=100:
                raise ValueError('Bounded receipts required')
            with ledger.connection() as connection:
                config=ledger._config(connection,principal)
                if body['epoch_id'] != config['epoch']:
                    raise FrequencyConflict('epoch_mismatch')
                row=connection.execute('SELECT source FROM participants WHERE id=?',(body['participant_id'],)).fetchone()
                if row is None or row['source'] != body['source']:
                    raise FrequencyConflict('participant_not_registered')
                for item in records:
                    check_state(item);key=word(item['word'])
                    row=connection.execute('SELECT count,active FROM dictionaries WHERE name=? AND version=?',
                        (key['dictionary'],key['dictionary_version'])).fetchone()
                    if row is None or not row['active'] or key['serial']>=row['count']:
                        raise ValueError('Unknown receipt dictionary')
            return service.acknowledge(body['participant_id'],body['stream_id'],records)
        return storage(save)

    @app.post('/fixed-frequency/contributions')
    def contribute():
        unavailable = enabled()
        if unavailable is not None:
            return unavailable
        body = read_json()
        return storage(lambda: ledger.accept(principal, body))

    @app.post('/fixed-frequency/state')
    def state():
        unavailable = enabled()
        if unavailable is not None:
            return unavailable
        body = read_json()
        if (not isinstance(body, dict) or set(body) != {'fixed_frequency_version', 'kind', 'word'}
                or type(body['fixed_frequency_version']) is not int or body['fixed_frequency_version'] != 1
                or body['kind'] != 'state'):
            raise BadRequest()
        return storage(lambda: dict(fixed_frequency_version=1, status='state', persisted=False,
                                    applied=False, state=ledger.state(principal, body['word'])))


    @app.post('/fixed-frequency/changes')
    def changes():
        unavailable = enabled()
        if unavailable is not None:
            return unavailable
        body = read_json()
        if (not isinstance(body, dict) or set(body) != {
                'fixed_frequency_version', 'kind', 'dictionary', 'dictionary_version', 'after', 'limit'}
                or type(body['fixed_frequency_version']) is not int or body['fixed_frequency_version'] != 1
                or body['kind'] != 'changes'):
            raise BadRequest()
        return storage(lambda: ledger.changes(principal, body['dictionary'], body['dictionary_version'],
                                             body['after'], body['limit']))


def install_fixed_frequency_routes(app):
    from wnn_fixed_frequency_store import Ledger, identifier, text
    principal = text(app.config.get('WNN_AUTH_USER'))
    epoch = identifier(app.config.get('WNN_FIXED_FREQUENCY_EPOCH'))
    root = app.config.get('WNN_FIXED_FREQUENCY_ROOT')
    if not isinstance(root, str) or not root:
        raise ValueError('Explicit fixed ledger root required')
    ledger = Ledger(root)
    with ledger.connection() as connection:
        if ledger._config(connection, principal)['epoch'] != epoch:
            raise ValueError('Configured fixed ledger epoch differs')
    path=app.config.get('WNN_FIXED_CONTROLS_PATH')
    if path is not None:
        if not isinstance(path,str) or not Path(path).is_absolute():
            raise ValueError('Explicit control ledger path required')
        if app.config.get('WNN_FIXED_CONTROLS') is not None:
            raise ValueError('Choose one explicit control service')
        class ConfiguredControls:
            # An unavailable Web ledger must not stop vocabulary or learning
            # sync at WSGI startup. Only control endpoints report its failure.
            def changes(self,*args):
                from wnn_web_actions import Actions
                return Actions(path).changes(*args)
            def acknowledge(self,*args):
                from wnn_web_actions import Actions
                return Actions(path).acknowledge(*args)
        app.config['WNN_FIXED_CONTROLS']=ConfiguredControls()
    install(app, ledger, principal)
