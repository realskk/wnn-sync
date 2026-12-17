# WnnSync

FreeWnnのユーザー辞書と学習頻度を、複数の端末で共有するためのEmacsクライアントと集約サーバーです。

Tamago/EGGのWnn接続を利用して単語の登録・削除を記録し、HTTPS経由で共有します。ユーザー辞書の頻度に加え、固定辞書の外部頻度にも対応しています。別のIMEが同じjserver・外部頻度に保存した学習も、Emacs側から観測する構成です。

## 現在の位置付け

**0.14.0は公開プレビュー版です。** FreeBSDとUbuntu/WSL1の既存3端末で使ってきた実装を、配布可能なソース一式として整理しました。

コードをインストールすることと、端末を同期へ参加させることは別です。特に固定辞書の初期参加には、検証環境の辞書構成、環境名、既存記録を前提とした検査が残っています。任意の新規マシンにコピーするだけで全機能が動く汎用インストーラーではありません。既存の参加IDや学習記録を他端末へコピーしないでください。

## 主な機能

- ユーザー辞書への登録・削除と、未送信操作の永続記録。
- ユーザー辞書の頻度、新規語の頻度共有への参加、固定辞書の外部頻度の共有。
- 共通の待機タイマー1本による自動同期。入力中は次の処理境界で延期。
- 通信断・スリープ・処理中断後の、保存済み記録を利用した再開と回復。
- `M-x wnn-sync-health-status`による機能別の最終成功・待機理由・残件の表示。
- サーバー側のWeb UIによる単語の登録・削除と、固定候補の使用禁止・解除。

読み込むだけでは通信・認証取得・自動同期は始まりません。

## 構成

```text
client/        EmacsパッケージとPython/C補助ソース
server/        Flaskの同期API・Web UIと必要なモジュール
examples/      個人の設定を含まない設定例
tools/         リリース生成・ソース点検
tests/         公開配布の検証
COPYING        GPL第2版の全文
NOTICE         元コードの出典と改変について
```

FreeWnn、Tamago、辞書本体、個人の頻度、認証情報、参加ID、同期データベースは同梱していません。

## 必要なもの

- Emacs 30.1以降と、動作するTamago/EGGのFreeWnn接続。
- Python 3.11以降（SQLite・TLS・POSIX機能を含む）。日常クライアントにpipパッケージは不要。
- jserver、libwnn、対応する辞書。ビルド時にはCコンパイラとlibwnnの開発ヘッダー。
- 集約サーバーのみFlaskと、HTTPS・認証を提供するWebサーバー。

FreeBSDではFreeWnnのパッケージ、Ubuntuでは`freewnn-jserver`と`libwnn-dev`等を別途準備します。OSのパッケージ導入やsudoは自動実行しません。Windowsネイティブ環境、WSL2、macOSでのクライアント一式は未検証です。

## Emacsコードのインストール

GitHub Releasesから、導入する版のクライアント用tar（`wnn-sync-0.x.x.tar`）を取得し、`M-x package-install-file`で選択します。`0.x.x`は対象の版番号に読み替えてください。`-source.tar.gz`はサーバーを含むソース一式で、Emacsへ入れるtarとは別です。GNU ELPA/MELPAへの登録はまだ行っていません。

ソースをそのまま使う場合は、`client/`を`load-path`へ加えます。

```elisp
(add-to-list 'load-path "/path/to/wnn-sync/client")
(require 'wnn-sync)
```

C補助は端末ごとに生成します。自動同期を有効にする前に`M-x wnn-sync-build-helpers`を実行してください。専用バッファでコンパイル結果を確認できます。辞書RPC・HTTP・認証取得は行いません。生成物は`user-emacs-directory`以下の`wnn-sync/build/`へ置き、パッケージのソースやmanifestを書き換えません。

設定項目の入口は[examples/client.el](examples/client.el)です。これは接続先等を指定する例で、初期参加の記録を作るものではありません。まずTamagoで日本語変換を確定してWnn接続を用意します。認証は`auth-source`等から取得し、パスワードを設定ファイルへ直接書きません。

0.13.0からコードの導入・更新はpackage.elへ統一します。通常の配置先は`~/.emacs.d/elpa/wnn-sync-版番号/`です（`package-user-dir`で変更可能）。`.elisp/wnn-sync.el`の専用ローダーや手動の`load-path`追加は不要です。旧方式の上書き更新器は同梱しません。

`M-x wnn-sync-setup`で補助の準備と既存の頻度参加記録の有無を確認できます。これは確認だけで、参加記録の作成や認証は行いません。設定後の`(wnn-sync-mode 1)`が語彙・参加済み頻度系の統一起動入口です。接続先・認証ユーザー・udの場所は利用者設定に残し、内部パスや既定の実行間隔を大量に初期化ファイルへ書く必要はありません。

旧`.elisp/wnn-sync/`配置からは、参加ID・要求ID・学習・進捗を保持した移行が必要です。ディレクトリを手で移すだけでは起動設定や更新記録が旧配置を参照します。コードの新規導入と旧配置の移行は区別してください。更新後に新しいコードを使うには、同期の停止・回復を確認してEmacsを再起動します。無条件の稼働中上書き更新は行いません。

## ローカルudへ直接登録した語の点検と取込み

`M-x wnn-sync-ud-audit`で点検し、`M-x wnn-sync-ud-audit-list`で一覧を開きます。
点検は辞書保存・登録・削除・頻度設定を行いません。自動点検は既定では無効です。
必要なら`M-x wnn-sync-ud-audit-auto-mode`を有効にします。既存の共通スケジューラを使います。
起動時も有効にする場合は`wnn-sync-ud-audit-at-startup`を設定します。

未共有候補にカーソルを置き、`i`で内容・接続先を確認して取込みます。
この操作ではローカル辞書を保存し、語番号・頻度・印を保持して語彙の共有要求を送ります。
共有先には`WNN_UD_IMPORT_ENABLED=True`の設定が必要です。
削除済み・競合・未送信操作がある語は自動復活させません。
取込み時点の条件が変わった場合は停止し、再確認します。

中断後は`M-x wnn-sync-ud-import-status`で確認し、
`M-x wnn-sync-ud-import-resume`で同じ要求IDから再開します。自動取込みは行いません。
語彙の共有受付・他端末への反映・既存学習の頻度共有への参加は別の状態です。
この版では直接登録語の既存学習を頻度共有へ参加させる処理は未完了です。

## パスワードを端末ごとに保存する（任意）

初回の `M-x wnn-sync-now` で手入力したパスワードは、同期に成功すると保存するか確認します。
確認が出るのは以下の暗号化方式を利用できる場合です。既存の `auth-source` から取得した値は複製しません。

- WSLではWindows PowerShellのDPAPI（CurrentUser）を使用します。Windowsの同じユーザー権限を持つプロセスは復号可能です。Windows実機での動作確認はこれからです。
- GnuPGを使う場合は起動前に `wnn-sync-vault-gpg-fingerprint` に本人の暗号化鍵の完全な指紋を設定します。鍵の作成や選択は自動化しません。復号には秘密鍵が必要です。

暗号文は `user-emacs-directory` の `wnn-sync/credentials/` 以下に置きます。同期先URLとアカウントごとに分け、端末間では共有しません。
次回の `wnn-sync-mode` 起動時に一度だけ非同期で読み出します。自動処理では鍵解除画面を出しません。
鍵を解除した後の再読込みは `M-x wnn-sync-unlock-password`、現在のEmacsだけで忘れるには `M-x wnn-sync-forget-password`、
この接続先の端末保存値を削除するには `M-x wnn-sync-delete-saved-password` を使います。
変更する場合は現在の値を忘れてから手動同期し、保存の確認に答えてください。
認証情報の取得と同期の成功は `M-x wnn-sync-health-status` で別々に確認できます。

## package.elで導入済みの端末を更新する

`tools/fetch-client.py --version 0.14.0 --sha256 <公開時に確認したSHA-256>`で、
指定版を`~/tmp/codex/`へ取得し、tarのハッシュと展開後のmanifestを照合します。
出力される`package-install-file`の式をEmacsで評価すると、検証したtarをpackage.elで導入します。旧手動配置の端末は移行を先に行ってください。
取得だけでは配置・再読込みしません。チェックサムは内容一致の確認で、独立した署名ではありません。

Releases の `prepare-update.py` を使う場合は、同じリリースのクライアントtarと同じ空の作業ディレクトリに保存し、実行前に両方のSHA-256を確認します。
`python3 -I -B prepare-update.py --version 0.14.0 --sha256 <tarのSHA-256>` で別のEmacsを起動し、既定の `~/.emacs.d/elpa/` へ配置する前にC補助と回復用ファイルを検証します。
別の構成では `--emacs`、`--emacs-directory`、`--packages` で普段の実行ファイルと配置先を指定してください。
`PREPARED` を確認し、処理・回復が終わってからEmacsを再起動してください。旧版は保持します。

手動で更新する場合は次の順序で行います。

1. `M-x wnn-sync-mode`で全体を無効にし、`M-x wnn-sync-health-status`で処理・回復の終了を確認します。未完了反映があれば、その回復を先に行います。
2. 新版のtarを`M-x package-install-file`で導入します。設定の自動有効化を一時的に外してEmacsを再起動し、新しい版を読み込みます。
3. `M-x wnn-sync-build-helpers`でその版のC補助を生成し、`Build exit: 0`を確認します。既存のビルドが一致すれば再利用します。
4. `M-x wnn-sync-setup`で準備を確認し、元の設定へ戻して`M-x wnn-sync-mode`で有効にします。必要なら`M-x wnn-sync-now`で認証し、health画面で次の同期成功を確認します。

パッケージのインストール成功と、稼働中Emacsでのコード切替や同期成功は別です。新版を入れた直後に旧版が動いているEmacsへ手作業でファイルを上書きしません。
コードの導入だけでは、辞書配置・認証・頻度参加・自動同期の開始は行いません。

## サーバー

同期サーバーとWeb UIはクライアントとは別に配置します。

```sh
python3 -m venv /path/to/venv
/path/to/venv/bin/pip install -r server/requirements.txt
```

[examples/sync.wsgi](examples/sync.wsgi)は受付APIの設定例です。公開する場合はApache等でHTTPSと認証を必須にし、`REMOTE_USER`を認証済みのWebサーバーから渡します。単にHTTPリクエストのヘッダーを信用して認証を代用しないでください。`SECRET_KEY`やDB、認証ファイルを公開ディレクトリへ置かないでください。

サーバーの初期化・辞書への適用・固定頻度の初期参加・Web UIの有効化は、それぞれ準備が必要です。設定例をコピーしただけで現用の辞書への書込みを有効にする構成にはしていません。Web UIの詳しい利用手順と新規環境の導入ガイドは今後整備します。

## 運用と制限

共通の初期化設定はSVN等で共有できますが、package.elの導入先、`.elc`、C補助、同期状態、旧版退避は各端末で管理します。コードは通常`~/.emacs.d/elpa/`、C補助は`~/.emacs.d/wnn-sync/build/`、同期状態は`~/.emacs.d/wnn-sync/`です。旧配置の退避は同ディレクトリの`installation/`へ保持できます。

辞書構成helper・辞書一覧・付属語辞書はWnnSyncとは別の設定です。パッケージ導入で`.eggrc`やjserver側の辞書・文法を上書きしません。

同期は通信できた時に順次そろいます。オフラインの端末へ即時に反映されるわけではありません。`done`はその周期で確認した範囲の完了で、固定辞書では残件を次周期へ持ち越す場合があります。状態確認には`M-x wnn-sync-health-status`を使います。

自動同期のアイドル時間と最短間隔は別の条件です。語彙は既定30秒アイドル・最短300秒、頻度系は既定30秒アイドル・最短900秒です。厳密にその時刻に動く保証ではありません。継続した入力中は延期されます。

学習はFreeWnnの圧縮された頻度値を扱うため、単純な使用回数の共有ではありません。共有済みの増分を毎回加算し直さないよう、参加ID・要求ID・観測基準・累積を保持します。回復できない不一致は記録を残して停止します。状態ファイルや停止印の削除による初期化は、回復方法として案内していません。

固定辞書の版と語番号は重要です。同じ名前の辞書でも、別内容へ再生成した場合に既存の頻度をそのまま流用できるとは限りません。付属語・品詞・基本辞書を一体で更新する機能も、現在は照合した版同士に限定しています。辞書の汎用インストーラーは本パッケージに含めません。

WnnSyncの説明先は[WnnSyncの記事](https://www.sakaki.works/doku/doku.php?id=wnnsync)です。導入・運用の詳しい記事は順次整備します。FreeWnnの構成・辞書・付属語の説明は[FreeWnnの記事](https://www.sakaki.works/doku/doku.php?id=freewnn)にまとめています。Mozc/UT辞書の変換は別プロジェクト[mozcdic-to-freewnn](https://github.com/realskk/mozcdic-to-freewnn)、独立した辞書操作コマンドは[freewnn-tools](https://github.com/realskk/freewnn-tools)を参照してください。

## 開発・リリース

```sh
python3 tools/build-release.py --output /path/to/new-output
python3 -m unittest discover -s tests -p 'test_*.py'
```

出力先には新しいディレクトリを指定します。クライアントtar、ソースtar.gz、SHA256SUMSを生成します。生成物には個人の辞書・台帳・認証情報を含めません。ビルドはサービスの起動・停止や現用ファイルへの配置を行いません。

## ライセンスと謝辞

コードはGPL-2.0-or-laterです。全文は[COPYING](COPYING)、出典と元の著作権表示は[NOTICE](NOTICE)を参照してください。FreeWnn本体や辞書データの利用条件を、このコードのライセンスで置き換えるものではありません。

FreeWnn、Tamago/EGGと、それらの辞書・ツール・文書を開発・維持されてきた方々に感謝します。本ソフトウェアは無保証です。
