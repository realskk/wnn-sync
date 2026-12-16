# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""辞書Web UI。検索・操作確認・受付履歴。現用切替は別の配置作業で行う。"""
import hmac
import json
from datetime import datetime
from zoneinfo import ZoneInfo
from pathlib import Path
import secrets
import uuid

from flask import Flask, abort, g, jsonify, render_template, request, session, url_for
from itsdangerous import BadSignature, SignatureExpired, URLSafeTimedSerializer
from wnn_web_actions import Conflict
from wnn_web_catalog import browse, dictionaries, history_entries, metadata, search, selected
from wnn_web_frequencies import Frequencies
from wnn_web_ud import change as ud_change

ROOT = Path(__file__).resolve().parent / 'web-ui'
KANAS = tuple('あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよらりるれろわをん')
POS = ('名詞', '人名', '地名', '固有名詞', 'サ行(する)&名詞', '副詞', '形容詞')


def entry_key(row):
    return dict(dictionary=row['dictionary'], dictionary_version=row['dictionary_version'], serial=row['serial'])


def create_app(config):
    app = Flask(__name__, template_folder=str(ROOT / 'templates'), static_folder=str(ROOT / 'static'))
    app.config.from_mapping(WNN_WEB_CATALOG=None, WNN_AUTH_USER=None, WNN_WEB_ACTIONS=None,
                            WNN_WEB_UD=None, WNN_WEB_FREQUENCIES=None, WNN_WEB_MODE='read-only', MAX_CONTENT_LENGTH=32768,
                            SESSION_COOKIE_SECURE=True, SESSION_COOKIE_HTTPONLY=True,
                            SESSION_COOKIE_SAMESITE='Strict', SESSION_COOKIE_NAME='wnn_web_preview')
    app.config.update(config)
    if not app.config['SECRET_KEY'] or not app.config['WNN_AUTH_USER']:
        raise ValueError('UI専用SECRET_KEYと管理ユーザーの明示設定が必要です')
    if app.config['WNN_WEB_MODE'] not in ('read-only', 'sandbox', 'live'):
        raise ValueError('明示したWeb動作モードが必要です')
    if app.config['WNN_WEB_MODE'] == 'read-only' and (app.config['WNN_WEB_ACTIONS'] or app.config['WNN_WEB_UD']):
        raise ValueError('操作サービスには明示した動作設定が必要です')
    targets=app.config.get('WNN_WEB_TARGETS',{})
    if app.config['WNN_WEB_MODE'] == 'live':
        from wnn_web_live import validate_ready
        validate_ready(app.config)
    metadata(app.config['WNN_WEB_CATALOG'])
    signer = URLSafeTimedSerializer(app.config['SECRET_KEY'], salt='wnn-web-confirmation-v1')
    actions = app.config['WNN_WEB_ACTIONS']
    ud = app.config['WNN_WEB_UD']
    initial_info = metadata(app.config['WNN_WEB_CATALOG'])
    frequencies = Frequencies(app.config['WNN_WEB_FREQUENCIES'], initial_info['catalog_id']) if app.config['WNN_WEB_FREQUENCIES'] else None
    inventory = frequencies.dictionaries() if frequencies else dictionaries(app.config['WNN_WEB_CATALOG'])
    dictionary_ids = {row['dictionary'] for row in inventory}

    def inventory_rows():
        rows = [dict(row) for row in inventory]
        if ud:
            rows.insert(0, dict(dictionary='ud', family='ユーザー辞書', count=ud.counter() if ud.counter else None, captured_at=app.config.get('WNN_WEB_UD_CAPTURED_AT')))
        return rows

    def annotated(rows):
        return frequencies.annotate(rows) if frequencies else [dict(row, frequency=None, frequency_at=None) for row in rows]

    def control_states(rows):
        result = {}
        if actions:
            for state in actions.states([entry_key(row) for row in rows]):
                key = state['word']
                result[(key['dictionary'],key['dictionary_version'],key['serial'])] = state
        return result

    @app.template_filter('capture_time')
    def capture_time(value):
        if not value:
            return '未取得'
        return datetime.fromisoformat(value).astimezone(ZoneInfo('Asia/Tokyo')).strftime('%Y-%m-%d %H:%M:%S JST')

    @app.before_request
    def protect_admin():
        if request.path.startswith('/manage'):
            if not request.is_secure or request.environ.get('REMOTE_USER') != app.config['WNN_AUTH_USER']:
                abort(403)
            if request.method == 'POST':
                expected = session.get('csrf')
                supplied = request.form.get('csrf', '')
                if not expected or not hmac.compare_digest(expected.encode(), supplied.encode()):
                    abort(400, description='操作画面を開き直してください')
            elif 'csrf' not in session:
                session['csrf'] = secrets.token_urlsafe(32)
        g.info = metadata(app.config['WNN_WEB_CATALOG'])

    @app.context_processor
    def common():
        return dict(info=getattr(g, 'info', {}), sandbox=app.config['WNN_WEB_MODE'] == 'sandbox',
                    live=app.config['WNN_WEB_MODE'] == 'live',
                    controls_enabled=actions is not None, ud_enabled=ud is not None, kanas=KANAS)

    @app.after_request
    def headers(response):
        response.headers['Cache-Control'] = 'no-store'
        response.headers['X-Content-Type-Options'] = 'nosniff'
        response.headers['Content-Security-Policy'] = (
            "default-src 'none'; style-src 'self'; script-src 'self'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
        response.headers['Referrer-Policy'] = 'same-origin'
        return response

    def form_fields(required, repeated=()):
        if set(request.form) != set(required):
            abort(400, description='操作項目が不正です')
        for name in required:
            if name not in repeated and len(request.form.getlist(name)) != 1:
                abort(400)

    def signed(payload):
        return signer.dumps(dict(payload, identity=app.config['WNN_AUTH_USER'], catalog_id=g.info['catalog_id']))

    def verified(token):
        try:
            data = signer.loads(token, max_age=1800)
        except (BadSignature, SignatureExpired):
            abort(400, description='確認画面の有効期限が切れたか、内容が異なります。選び直してください')
        if data.get('identity') != request.environ.get('REMOTE_USER') or data.get('catalog_id') != g.info['catalog_id']:
            abort(409, description='辞書の索引または利用者が変わりました。再検索してください')
        return data

    def results(managing=False):
        allowed = {'q', 'match', 'after_reading', 'after_surface'}
        for key in request.args:
            if key not in allowed or len(request.args.getlist(key)) != 1:
                abort(400)
        query = request.args.get('q', '').strip()
        match = request.args.get('match', 'prefix')
        if match not in ('prefix', 'exact') or len(query) > 100:
            abort(400)
        after = None
        if 'after_reading' in request.args or 'after_surface' in request.args:
            after = (request.args.get('after_reading'), request.args.get('after_surface'))
            if any(value is None or len(value) > 256 for value in after):
                abort(400)
        groups, cursor = ([], None)
        if query:
            groups, cursor = search(app.config['WNN_WEB_CATALOG'], query, match, after)
            groups = [dict(group, entries=annotated(group['entries'])) for group in groups]
        states = {}
        if actions and managing:
            keys = []
            for group in groups:
                for row in group['entries']:
                    keys.append(entry_key(row))
            for state in actions.states(keys):
                key = state['word']
                states[(key['dictionary'], key['dictionary_version'], key['serial'])] = state
        next_url = None
        if cursor:
            next_url = url_for('manage' if managing else 'search_page', q=query, match=match,
                               after_reading=cursor[0], after_surface=cursor[1])
        return render_template('search.html', query=query, match=match, groups=groups,
                               managing=managing, next_url=next_url, states=states,
                               ud_rows=ud.search(query, match) if ud and query else [])

    @app.get('/')
    def index():
        if request.args:
            return results()
        return render_template('dictionaries.html', dictionaries=inventory_rows())

    @app.get('/search')
    def search_page():
        return results()

    def dictionary_results(name, managing=False, api=False):
        if name not in dictionary_ids and not (name == 'ud' and ud and ud.browser):
            abort(404)
        if any(key not in {'q','match','kana','after'} or len(request.args.getlist(key))!=1 for key in request.args):
            abort(400)
        query=request.args.get('q','').strip()
        match=request.args.get('match','prefix')
        kana=request.args.get('kana','')
        if len(query)>100 or match not in ('prefix','exact') or kana not in ('',*KANAS):
            abort(400)
        after=None
        if 'after' in request.args:
            try:
                raw=request.args['after']
                if len(raw)>4096:raise ValueError()
                after=json.loads(raw)
                length=3 if name=='ud' else 4
                if not isinstance(after,list) or len(after)!=length:raise ValueError()
                if any(not isinstance(v,str) or len(v)>256 for v in after[:3]):raise ValueError()
                if length==4 and (type(after[3]) is not int or not 0<=after[3]<=10000000):raise ValueError()
            except (ValueError,TypeError):
                abort(400)
        if name=='ud':
            rows,cursor=ud.browser(query,match,after,kana)
            rows=[dict(row, dictionary='ud', selection=json.dumps([row['reading'],row['surface'],row['pos']],ensure_ascii=False)) for row in rows]
        else:
            rows,cursor=browse(app.config['WNN_WEB_CATALOG'],name,query,match,after,kana)
            rows=annotated(rows)
        endpoint='dictionary_manage' if managing else 'dictionary_page'
        api_endpoint='dictionary_manage_api' if managing else 'dictionary_api'
        paging=dict(name=name,q=query,match=match,kana=kana)
        next_url=next_api=None
        if cursor:
            paging['after']=json.dumps(cursor,ensure_ascii=False,separators=(',',':'))
            next_url=url_for(endpoint,**paging)
            next_api=url_for(api_endpoint,**paging)
        context=dict(rows=rows,dictionary_id=name,managing=managing,states=control_states(rows) if managing and name!='ud' else {})
        if api:
            return jsonify(html=render_template('entry-rows.html',**context),next_url=next_url,next_api=next_api,count=len(rows),first_reading=rows[0]['reading'] if rows else None)
        dictionary=next(row for row in inventory_rows() if row['dictionary']==name)
        return render_template('dictionary.html',**context,dictionary=dictionary,query=query,match=match,kana=kana,next_url=next_url,next_api=next_api)

    @app.get('/dictionaries/<name>')
    def dictionary_page(name):
        return dictionary_results(name)

    @app.get('/api/dictionaries/<name>')
    def dictionary_api(name):
        return dictionary_results(name,api=True)

    @app.get('/manage/dictionaries/<name>')
    def dictionary_manage(name):
        return dictionary_results(name,managing=True)

    @app.get('/manage/api/dictionaries/<name>')
    def dictionary_manage_api(name):
        return dictionary_results(name,managing=True,api=True)


    @app.get('/manage/')
    def manage():
        return results(True)

    @app.post('/manage/preview')
    def preview():
        form_fields(('csrf', 'catalog_id', 'entry', 'action'), repeated=('entry',))
        if request.form['catalog_id'] != g.info['catalog_id']:
            abort(409, description='辞書の索引が更新されました。再検索してください')
        if request.form['action'] not in ('disable', 'restore'):
            abort(400)
        try:
            rows = selected(app.config['WNN_WEB_CATALOG'], request.form.getlist('entry'))
        except ValueError as error:
            abort(400, description=str(error))
        token = None
        if actions:
            expected = []
            for state in actions.states([entry_key(row) for row in rows]):
                expected.append(dict(word=state['word'], revision=state['revision']))
            token = signed(dict(kind='fixed', operation_id=str(uuid.uuid4()),
                                action=request.form['action'], expected=expected))
        return render_template('preview.html', rows=rows, action=request.form['action'], token=token)

    @app.post('/manage/commit')
    def commit():
        form_fields(('csrf', 'confirmation'))
        data = verified(request.form['confirmation'])
        if data.get('kind') != 'fixed' or actions is None:
            abort(400)
        try:
            result = actions.accept(data['identity'], data['operation_id'], data['action'], data['expected'])
        except Conflict as error:
            abort(409, description=str(error))
        return render_template('receipt.html', result=result, kind='fixed')

    @app.get('/manage/ud')
    def ud_form():
        if ud is None:
            abort(404)
        return render_template('ud.html', choices=POS, rows=ud.search('', 'prefix')[:100])

    @app.post('/manage/ud/preview')
    def ud_preview():
        if ud is None:
            abort(404)
        form_fields(('csrf', 'operation', 'reading', 'surface', 'pos'))
        try:
            change = ud_change(request.form['operation'], str(uuid.uuid4()),
                               request.form['reading'].strip(), request.form['surface'].strip(), request.form['pos'])
            if change['operation'] == 'add' and change['word']['part_of_speech'] not in POS:
                raise ValueError('品詞を選び直してください')
        except (ValueError, UnicodeError) as error:
            abort(400, description='入力を確認してください。EUC-JPで扱える読み・表記・品詞が必要です')
        return render_template('ud-preview.html', change=change, token=signed(dict(kind='ud', change=change)))

    @app.post('/manage/ud/commit')
    def ud_commit():
        if ud is None:
            abort(404)
        form_fields(('csrf', 'confirmation'))
        data = verified(request.form['confirmation'])
        if data.get('kind') != 'ud':
            abort(400)
        result = ud.accept(data['change'])
        return render_template('receipt.html', result=result, kind='ud')

    @app.post('/manage/ud/delete-preview')
    def ud_delete_preview():
        if ud is None:
            abort(404)
        form_fields(('csrf','entry'),repeated=('entry',))
        values=request.form.getlist('entry')
        if not 1<=len(values)<=100 or len(set(values))!=len(values):
            abort(400,description='削除する語を1〜100件選んでください')
        changes=[]
        for value in values:
            try:
                if len(value)>4096:raise ValueError()
                key=json.loads(value)
                if not isinstance(key,list) or len(key)!=3 or any(not isinstance(v,str) for v in key):raise ValueError()
                change=ud_change('delete',str(uuid.uuid4()),*key)
                found=any([row['reading'],row['surface'],row['pos']]==key for row in ud.search(key[0],'exact'))
                if not found:raise ValueError()
                changes.append(change)
            except (ValueError,TypeError,UnicodeError):
                abort(400,description='削除対象が見つかりません。再検索してください')
        return render_template('ud-batch-preview.html',changes=changes,token=signed(dict(kind='ud-batch',changes=changes)))

    @app.post('/manage/ud/delete-commit')
    def ud_delete_commit():
        if ud is None:
            abort(404)
        form_fields(('csrf','confirmation'))
        data=verified(request.form['confirmation'])
        if data.get('kind')!='ud-batch':
            abort(400)
        # Each retained operation ID remains replayable if a later item fails.
        results=[ud.accept(change) for change in data['changes']]
        return render_template('ud-batch-receipt.html',results=results)

    @app.get('/manage/history')
    def history():
        from wnn_status import load_status
        records = load_status(ud.history)['records'] if ud else []
        controls=actions.recent() if actions else []
        def key(word):return word['dictionary'],word['dictionary_version'],word['serial']
        words={key(target['word']):target['word'] for item in controls for target in item['result']['targets']}
        entries=history_entries(app.config['WNN_WEB_CATALOG'], words.values())
        for item in controls:
            for target in item['result']['targets']:
                target['entry']=entries.get(key(target['word']))
        if app.config['WNN_WEB_MODE']=='live':
            delivered={key(state['word']):state for state in actions.delivery(list(words.values()),targets)}
            for item in controls:
                for target in item['result']['targets']:
                    state=delivered[key(target['word'])]
                    target.update(current_revision=state['revision'],delivery=state['targets'])
        return render_template('history.html', controls=controls, ud_records=records)

    @app.errorhandler(400)
    @app.errorhandler(409)
    def form_error(error):
        return render_template('error.html', error=error), error.code

    return app
