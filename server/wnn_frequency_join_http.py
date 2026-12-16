# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""新規語参加の隔離API。明示install・設定・台帳初期化が必要。通常入口へ未接続。"""
import json
import sqlite3

from flask import jsonify, request
from werkzeug.exceptions import BadRequest, UnsupportedMediaType

from wnn_change_log import unique_object
from wnn_frequency_join import accept_join, validate_join
from wnn_frequency_store import FrequencyConflict


def install_join_routes(app):
    @app.post("/frequency/join")
    def frequency_join():
        if (app.config.get("WNN_FREQUENCY_ENABLED") is not True
                or app.config.get("WNN_FREQUENCY_JOIN_ENABLED") is not True
                or not app.config.get("WNN_HISTORY_DB")
                or not isinstance(app.config.get("WNN_AUTH_USER"), str)
                or not app.config["WNN_AUTH_USER"]):
            return jsonify(error="join_not_configured"), 503
        if not request.is_secure or request.environ.get("REMOTE_USER") != app.config["WNN_AUTH_USER"]:
            return jsonify(error="authentication_required"), 403
        if request.args:
            raise BadRequest()
        if request.mimetype != "application/json":
            raise UnsupportedMediaType()
        try:
            body = validate_join(json.loads(request.get_data().decode("utf-8"), object_pairs_hook=unique_object))
        except (ValueError, UnicodeError) as error:
            raise BadRequest() from error
        try:
            return jsonify(accept_join(app.config["WNN_HISTORY_DB"], app.config["WNN_AUTH_USER"], body))
        except FrequencyConflict as error:
            forbidden = error.code in {"principal_mismatch", "participant_not_registered"}
            return jsonify(error=error.code), 403 if forbidden else 409
        except sqlite3.OperationalError as error:
            code = getattr(error, "sqlite_errorcode", 0) & 255
            if code in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):
                return jsonify(error="storage_busy"), 503, {"Retry-After": "1"}
            if code == sqlite3.SQLITE_CANTOPEN:
                return jsonify(error="storage_unavailable"), 503
            raise
