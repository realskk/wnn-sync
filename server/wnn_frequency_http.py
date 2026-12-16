# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""頻度APIの明示有効化用ルート。受付・照会だけで、辞書反映や自動初期化はしない。"""
import json
import sqlite3

from flask import jsonify, request
from werkzeug.exceptions import BadRequest, UnsupportedMediaType

from wnn_change_log import MAX_JSON_BYTES, unique_object, validate_word
from wnn_frequency_store import (
    FrequencyConflict, accept_contribution, get_frequency_state, get_frequency_states,
    validate_contribution, validate_state_words,
)


def install_frequency_routes(app):
    def enabled():
        if (app.config.get("WNN_FREQUENCY_ENABLED") is not True
                or not app.config.get("WNN_HISTORY_DB")
                or not isinstance(app.config.get("WNN_AUTH_USER"), str)
                or not app.config["WNN_AUTH_USER"]):
            return jsonify(error="frequency_not_configured"), 503
        # 全体のbefore_requestでも認証するが、頻度だけは認証省略モードを許さない。
        if not request.is_secure or request.environ.get("REMOTE_USER") != app.config["WNN_AUTH_USER"]:
            return jsonify(error="authentication_required"), 403
        if request.args:
            raise BadRequest()
        return None

    def read_json():
        if request.mimetype != "application/json":
            raise UnsupportedMediaType()
        try:
            return json.loads(request.get_data().decode("utf-8"), object_pairs_hook=unique_object)
        except (ValueError, UnicodeError) as error:
            raise BadRequest() from error

    def storage_call(function):
        try:
            return jsonify(function())
        except FrequencyConflict as error:
            forbidden = error.code in {"principal_mismatch", "participant_not_registered"}
            return jsonify(error=error.code), 403 if forbidden else 409
        except ValueError:
            return jsonify(error="frequency_value_out_of_range"), 400
        except sqlite3.OperationalError as error:
            code = getattr(error, "sqlite_errorcode", 0) & 255
            if code in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):
                return jsonify(error="storage_busy"), 503, {"Retry-After": "1"}
            if code == sqlite3.SQLITE_CANTOPEN:
                return jsonify(error="storage_unavailable"), 503
            raise

    @app.post("/frequency/contributions")
    def frequency_contributions():
        unavailable = enabled()
        if unavailable is not None:
            return unavailable
        try:
            body = validate_contribution(read_json())
        except (ValueError, UnicodeError) as error:
            raise BadRequest() from error
        return storage_call(lambda: accept_contribution(
            app.config["WNN_HISTORY_DB"], app.config["WNN_AUTH_USER"], body))

    @app.post("/frequency/state")
    def frequency_state():
        unavailable = enabled()
        if unavailable is not None:
            return unavailable
        body = read_json()
        try:
            if not isinstance(body, dict) or set(body) != {"frequency_version", "kind", "word"}:
                raise ValueError("unexpected state request members")
            if type(body["frequency_version"]) is not int or body["frequency_version"] != 1 or body["kind"] != "state":
                raise ValueError("unsupported frequency state request")
            validate_word(body["word"])
        except (ValueError, UnicodeError) as error:
            raise BadRequest() from error
        return storage_call(lambda: dict(
            frequency_version=1, status="state", persisted=False, applied=False,
            state=get_frequency_state(app.config["WNN_HISTORY_DB"], app.config["WNN_AUTH_USER"], body["word"])))

    @app.post("/frequency/states")
    def frequency_states():
        unavailable = enabled()
        if unavailable is not None:
            return unavailable
        body = read_json()
        try:
            if not isinstance(body, dict) or set(body) != {"frequency_version", "kind", "words"}:
                raise ValueError("unexpected states request members")
            if type(body["frequency_version"]) is not int or body["frequency_version"] != 1 or body["kind"] != "states":
                raise ValueError("unsupported frequency states request")
            validate_state_words(body["words"])
        except (ValueError, UnicodeError) as error:
            raise BadRequest() from error
        response = storage_call(lambda: dict(
            frequency_version=1, status="states", persisted=False, applied=False,
            states=get_frequency_states(app.config["WNN_HISTORY_DB"], app.config["WNN_AUTH_USER"], body["words"])))
        # クライアントの既存64KiB上限を拡大せず、長い語/多数参加者では件数を減らす。
        if hasattr(response, "get_data") and len(response.get_data()) > MAX_JSON_BYTES:
            return jsonify(error="frequency_response_too_large"), 413
        return response
