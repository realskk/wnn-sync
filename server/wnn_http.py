# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""Flaskの試験用受付。履歴保存と辞書への適用を区別する。"""
import json
import sqlite3
from pathlib import Path

from flask import Flask, jsonify, render_template, request
from werkzeug.exceptions import BadRequest, HTTPException, UnsupportedMediaType

from wnn_change_log import (
    MAX_JSON_BYTES, OperationConflictError, ImportPreconditionError,
    append_change, append_import, unique_object, validate_change, validate_import,
)

from wnn_changes_feed import (
    DEFAULT_PAGE_SIZE, MAX_PAGE_SIZE, MAX_SEQUENCE,
    HistoryPositionAheadError, read_changes_page,
)


def create_app(config=None):
    app = Flask(__name__, template_folder=str(Path(__file__).resolve().parent / "templates"))
    app.config.from_mapping(MAX_CONTENT_LENGTH=MAX_JSON_BYTES, WNN_HISTORY_DB=None, WNN_APPLIER=None, WNN_JOURNAL_DB=None, WNN_HOST=None, WNN_AUTH_USER=None, WNN_FREQUENCY_ENABLED=False, WNN_FIXED_FREQUENCY_ENABLED=False,
                            WNN_FIXED_FREQUENCY_ROOT=None, WNN_FIXED_FREQUENCY_EPOCH=None)
    if config is not None:
        app.config.update(config)
    app.config.setdefault("WNN_UD_IMPORT_ENABLED", False)
    app.json.ensure_ascii = False

    @app.before_request
    def require_configured_identity():
        expected = app.config["WNN_AUTH_USER"]
        if expected is not None:
            # REMOTE_USERはApacheの認証結果だけを使う。HTTPヘッダーの同名値は読まない。
            if not request.is_secure or request.environ.get("REMOTE_USER") != expected:
                return jsonify(error="authentication_required"), 403

    def read_json():
        if request.mimetype != "application/json":
            raise UnsupportedMediaType()
        raw = request.get_data()
        try:
            # 既存CLIと同じく、重複キーを最後の値で上書きせず拒否する。
            return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)
        except (ValueError, UnicodeError) as error:
            raise BadRequest() from error

    def read_change():
        try:
            return validate_change(read_json())
        except ValueError as error:
            raise BadRequest() from error

    @app.get("/")
    def status_page():
        from wnn_status import load_status
        history = app.config["WNN_HISTORY_DB"]
        if not history:
            return jsonify(error="storage_not_configured"), 503
        before = request.args.get("before")
        if before is not None:
            if not before.isascii() or not before.isdigit() or len(before) > 19:
                raise BadRequest()
            before = int(before)
            if not 0 < before <= 9223372036854775807:
                raise BadRequest()
        view = load_status(history, app.config["WNN_JOURNAL_DB"], app.config["WNN_HOST"], before)
        return render_template("status.html", application_enabled=app.config["WNN_APPLIER"] is not None, **view)

    @app.get("/health")
    def health():
        # アプリの稼働確認だけ。DBやjserverの健全性検査ではない。
        mode = "history-only" if app.config["WNN_HISTORY_DB"] else "validation-only"
        if app.config["WNN_APPLIER"] is not None:
            mode = "application-enabled"
        return jsonify(status="ok", mode=mode)

    @app.post("/validate")
    def validate():
        change = read_change()
        return jsonify(
            status="validated", operation_id=change["operation_id"],
            persisted=False, applied=False,
        )

    @app.get("/changes")
    def changes_page():
        # 認証は既存before_requestとApacheを共用する。未知・重複パラメータは拒否。
        if any(key not in {"after", "limit"} or len(request.args.getlist(key)) != 1
               for key in request.args):
            raise BadRequest()

        def integer_argument(name, default, maximum):
            value = request.args.get(name, str(default))
            if (not value or len(value) > 19 or not value.isascii()
                    or not value.isdecimal()):
                raise BadRequest()
            number = int(value)
            if number > maximum:
                raise BadRequest()
            return number

        after = integer_argument("after", 0, MAX_SEQUENCE)
        limit = integer_argument("limit", DEFAULT_PAGE_SIZE, MAX_PAGE_SIZE)
        if limit == 0:
            raise BadRequest()
        history = app.config["WNN_HISTORY_DB"]
        if not history:
            return jsonify(error="storage_not_configured"), 503
        try:
            return jsonify(read_changes_page(history, after, limit))
        except HistoryPositionAheadError as error:
            return jsonify(error="history_position_ahead",
                           latest_sequence=error.latest_sequence), 409
        except sqlite3.OperationalError as error:
            if getattr(error, "sqlite_errorcode", None) in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):
                return jsonify(error="storage_busy"), 503, {"Retry-After": "1"}
            raise

    def persist_change(change, expected=()):
        history = app.config["WNN_HISTORY_DB"]
        if not history:
            return jsonify(error="storage_not_configured"), 503
        try:
            record = (append_import(history, change, expected[0]) if expected
                      else append_change(history, change))
        except OperationConflictError:
            return jsonify(error="operation_id_conflict"), 409
        except ImportPreconditionError:
            return jsonify(error="import_precondition_changed", persisted=False,
                           applied=False), 409
        except sqlite3.OperationalError as error:
            if getattr(error, "sqlite_errorcode", None) in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):
                return jsonify(error="storage_busy"), 503, {"Retry-After": "1"}
            raise
        # append_changeはCOMMIT後に戻る。以降の適用失敗でも履歴は取り消さない。
        applier = app.config["WNN_APPLIER"]
        if applier is None:
            return jsonify(status="recorded", persisted=True, applied=False, record=record)
        try:
            application = applier(history, change["word"])
        except Exception:
            app.logger.exception("dictionary application incomplete after history commit")
            # 対象IDは完了確認できていない。pendingはHTTP受付の未完了状態を示し、
            # 必ず進捗DBへpendingを書けたと保証するものではない。
            return jsonify(
                status="pending", persisted=True, applied=False, record=record,
                application={"operation_id": None, "status": "pending"},
                error="application_incomplete",
            ), 202
        same_operation = application["operation_id"] == change["operation_id"]
        return jsonify(
            status="applied" if same_operation else "superseded",
            persisted=True, applied=same_operation, record=record, application=application,
        )

    @app.post("/changes")
    def receive_change():
        return persist_change(read_change())

    @app.post("/changes/import")
    def receive_import():
        # 配置しただけでは新しい書込経路を有効にしない。
        if app.config["WNN_UD_IMPORT_ENABLED"] is not True:
            return jsonify(error="import_not_enabled"), 503
        body = read_json()
        try:
            if not isinstance(body, dict) or set(body) != {"change", "expected_operation_id"}:
                raise ValueError("invalid import request")
            change = validate_import(body["change"], body["expected_operation_id"])
        except (ValueError, TypeError, AttributeError) as error:
            raise BadRequest() from error
        return persist_change(change, (body["expected_operation_id"],))

    @app.errorhandler(HTTPException)
    def http_error(error):
        response = error.get_response()
        response.data = app.json.dumps({"error": error.name})
        response.content_type = "application/json"
        return response

    @app.errorhandler(Exception)
    def internal_error(error):
        app.logger.exception("trial HTTP handler failed")
        return jsonify(error="internal_error"), 500

    @app.after_request
    def no_store(response):
        response.headers["Cache-Control"] = "no-store"
        return response

    if app.config["WNN_FREQUENCY_ENABLED"] is True:
        from wnn_frequency_http import install_frequency_routes
        install_frequency_routes(app)
    if app.config["WNN_FIXED_FREQUENCY_ENABLED"] is True:
        from wnn_fixed_frequency_http import install_fixed_frequency_routes
        install_fixed_frequency_routes(app)
    return app
