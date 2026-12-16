# WnnSync

FreeWnnのユーザー辞書と学習頻度を、複数の端末で共有するためのEmacsクライアントと集約サーバーです。

Tamago/EGGのWnn接続を利用して単語の登録・削除を記録し、HTTPS経由で共有します。ユーザー辞書の頻度に加え、固定辞書の外部頻度にも対応しています。別のIMEが同じjserver・外部頻度に保存した学習も、Emacs側から観測する構成です。

## 現在の位置付け

**0.11.0は初回公開のプレビュー版です。** FreeBSDとUbuntu/WSL1の既存3端末で使ってきた実装を、配布可能なソース一式として整理しました。

コードをインストールすることと、端末を同期へ参加させることは別です。特に固定辞書の初期参加・更新器には、検証環境の辞書構成、環境名、既存記録を前提とした検査が残っています。任意の新規マシンにコピーするだけで全機能が動く汎用インストーラーではありません。既存の参加IDや学習記録を他端末へコピーしないでください。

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

GitHub Releasesから`wnn-sync-0.11.0.tar`を取得し、`M-x package-install-file`で選択します。GNU ELPA/MELPAへの登録はまだ行っていません。

ソースをそのまま使う場合は、`client/`を`load-path`へ加えます。

```elisp
(add-to-list 'load-path "/path/to/wnn-sync/client")
(require 'wnn-sync)
```

C補助は端末ごとに生成します。自動同期を有効にする前に`M-x wnn-sync-build-helpers`を実行してください。専用バッファでコンパイル結果を確認できます。辞書RPC・HTTP・認証取得は行いません。ユーザー所有の書込可能なパッケージ配置先を使ってください。

設定項目の入口は[examples/client.el](examples/client.el)です。これは接続先等を指定する例で、初期参加の記録を作るものではありません。まずTamagoで日本語変換を確定してWnn接続を用意します。認証は`auth-source`等から取得し、パスワードを設定ファイルへ直接書きません。

既存の通常導入済み端末向けには`client/install.el`と`M-x wnn-sync-install-client`があります。この更新器は既存の手動配置先を更新するものです。**package.elで管理するディレクトリへ、この更新器を重ねて使わないでください。**

## サーバー

同期サーバーとWeb UIはクライアントとは別に配置します。

```sh
python3 -m venv /path/to/venv
/path/to/venv/bin/pip install -r server/requirements.txt
```

[examples/sync.wsgi](examples/sync.wsgi)は受付APIの設定例です。公開する場合はApache等でHTTPSと認証を必須にし、`REMOTE_USER`を認証済みのWebサーバーから渡します。単にHTTPリクエストのヘッダーを信用して認証を代用しないでください。`SECRET_KEY`やDB、認証ファイルを公開ディレクトリへ置かないでください。

サーバーの初期化・辞書への適用・固定頻度の初期参加・Web UIの有効化は、それぞれ準備が必要です。設定例をコピーしただけで現用の辞書への書込みを有効にする構成にはしていません。Web UIの詳しい利用手順と新規環境の導入ガイドは今後整備します。

## 運用と制限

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
