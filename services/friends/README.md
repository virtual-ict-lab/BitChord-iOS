# BitChord Friends API v1

フレンド申請、再生中の曲、パーティー招待、共有ミックスを扱う、小規模グループ向けのセルフホスト用サーバーです。Python 3.10以降と標準ライブラリのSQLiteを使用します。BitChordの各端末に同じフレンドサーバーのベースURLを設定します。パーティーの音声同期には、各招待リンクに含まれるパーティーサーバーを使います。

## ローカルで起動する

このフォルダーで実行します。

```sh
python -B server.py --bind 127.0.0.1 --port 8765
```

既定のデータベースは実行ユーザーのホームディレクトリにある `.bitchord-friends.sqlite3` です。`--db /path/to/friends.sqlite3` で変更できます。保存先には専用の非公開ディレクトリを用意してください。データを残して同じファイルを指定すれば、再起動後もフレンド関係とミックスが復元されます。

公開設定に進む前に、別のポートと一時データベースでHTTPテストを実行できます。テストには外部サービスや実アカウントを使いません。

```sh
python -B -m unittest discover -s . -v
```

## 所有するHTTPSサイトに接続する

同じマシンのHTTPSリバースプロキシからループバックアドレスに転送します。たとえば管理者が所有するサイト上で `/friends/` を使う場合、既存のCaddyサイトブロック内の設定例は次のとおりです。

```caddyfile
handle_path /friends/* {
    reverse_proxy 127.0.0.1:8765
}
```

アプリには実際の `https://自分のホスト名/friends` を入力します。アプリが末尾に `/v1` を追加し、プロキシが `/friends` を取り除きます。静的ファイル配信専用のホスティングでは、このAPIを動かすPythonプロセスと書き込み可能な永続ディスクを別途用意します。

HTTPSを終端するプロキシも認証情報を扱います。`Authorization` ヘッダーやリクエスト本文をログに記録しない設定にしてください。バックエンドの制限は直接の接続元IPで数えるため、プロキシ経由では複数端末が同じ枠を共有します。公開範囲が広い場合はプロキシ側でも実際の接続元を基準に制限してください。SQLiteのバックアップは稼働中ならSQLiteのバックアップ機能を使います。停止してコピーする場合は関連するWALファイルも保護し、バックアップに同じアクセス制限を適用してください。

## R330の専用VMで常駐させる

Debian・Ubuntu系のゲストOSでsystemdとPython 3.10以降を使う構成です。以下はVM内で `server.py` と `bitchord-friends.service` を同じ作業ディレクトリに置いて実行します。OSにPython 3がなければ `sudo apt-get update`、`sudo apt-get install python3` を実行し、`python3 --version` で確認します。PyPIのパッケージは不要です。

```sh
sudo install -d -m 0755 -o root -g root /opt/bitchord-friends
sudo install -m 0644 -o root -g root server.py /opt/bitchord-friends/server.py
sudo install -m 0644 -o root -g root bitchord-friends.service /etc/systemd/system/bitchord-friends.service
sudo systemd-analyze verify /etc/systemd/system/bitchord-friends.service
sudo systemctl daemon-reload
sudo systemctl enable --now bitchord-friends.service
sudo systemctl status --no-pager bitchord-friends.service
curl -sS -i http://127.0.0.1:8765/v1/me
```

最後の確認は未認証のため、サービスが応答すれば401と `{"error":"unauthorized"}` が返ります。アカウントやトークンを作らずに疎通を確かめられます。設定例ではHTTPSプロキシも同じVMで稼働し、ポート8765は外部に公開しません。プロキシが別のマシンにある場合は、そのマシンの `127.0.0.1` に向けると届かないため、VM側のプロキシまたは認証済みトンネルを用意します。

systemdが起動時に専用の一時UIDと永続ディレクトリ `/var/lib/bitchord-friends` を管理します。データディレクトリは0700、SQLiteとそのWAL・SHMの新規ファイルは所有者限定です。アプリケーション本体とunitファイルはroot所有で、サービスから上書きできません。更新時は新しいコードを同じ所有者・モードで配置し、`sudo systemctl restart bitchord-friends.service` を実行します。一時UIDを調べてファイル所有者に固定する必要はありません。[systemdのDynamicUserとStateDirectory](https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html)

小規模グループ用の制限は、直接の接続元ごとに、登録8回／10分、その他240回／分です。同じプロキシを通る利用者は合算されます。クライアントが送る `X-Forwarded-For` は信用しません。別のプロキシまで経路を広げる際は、境界で認証、接続元制限とアクセスログの権限を見直してください。

### 稼働中のバックアップ

VM内で管理者がSQLiteのオンラインバックアップを作成する例です。SQLiteがコミット済みのWALも含む一貫した状態を、新しい1個のファイルに書き出します。出力先はrootのみ読み書きできるフォルダーです。

```sh
sudo install -d -m 0700 /var/backups/bitchord-friends
sudo python3 - <<'PY'
import os, sqlite3, tempfile
from contextlib import closing
os.umask(0o077)
fd, target = tempfile.mkstemp(prefix="friends-", suffix=".sqlite3", dir="/var/backups/bitchord-friends")
os.close(fd)
with closing(sqlite3.connect("file:/var/lib/bitchord-friends/friends.sqlite3?mode=ro", uri=True)) as source:
    with closing(sqlite3.connect(target)) as backup:
        source.backup(backup)
        assert backup.execute("PRAGMA quick_check").fetchone() == ("ok",)
print(target)
PY
```

復旧前はサービスを停止して、現在のデータベースと同じディレクトリ内の `-wal`・`-shm` をひとまとめに退避します。確認済みバックアップを `friends.sqlite3` として置き、既存の永続ディレクトリの所有者とグループに合わせ、モード0600にしてから起動します。古いデータベースのWAL・SHMを別世代のバックアップと一緒に戻すと、復旧結果を損なうおそれがあります。[SQLiteオンラインバックアップAPI](https://sqlite.org/backup.html)

## データと公開範囲

- 初回登録時にニックネーム、フレンドコード、認証トークンを発行します。サーバーはトークンのSHA-256だけを保存します。コードを伝えても、相手が申請を承認するまでは再生状態を読めません。
- 再生状態は最後の更新から100秒で表示が消えます。招待は受取人だけが閲覧でき、10分で期限切れになります。サーバーは期限切れを読み取り時に除外し、約1分ごとに保存データを掃除します。パーティーリンクを受け取ってルームにアクセスしたり、新しいルームを作ったりする処理はありません。
- ミックスには各自が共有用に選んだ最大20曲を使います。双方が1曲以上を提供すると、作成者側から交互に選び、同じYouTube動画IDを除いた最大40曲を固定します。元の選曲リストは相手に返しません。作成済みミックスでは二人とも曲名・歌手名と収録順を確認できます。
- フレンドを解除すると、その二人の招待とミックスは双方の一覧から消えます。古い通信の再送による復活を防ぎ、作成件数を数えるため、再送記録にはリクエストID、送受信者のID、作成時刻だけを残します。旧版が再送記録に残した削除済みミックスのタイトルは更新後の起動時に消去します。アカウントを削除すると、そのアカウントに関連する申請・関係・招待・ミックス・再送記録も削除されます。すでに別の端末に取り込んだ曲やプレイリストの削除は各端末で行います。

## API

各パスは `/v1` からの相対パスです。登録以外は `Authorization: Bearer <token>` を送ります。本文にはJSONオブジェクトと `Content-Type: application/json` を使用します。重複した認証ヘッダーやJSONキー、指定されたバイト数に満たない本文は400で拒否します。登録は201、それ以外の成功は200です。更新結果は原則 `{"ok":true}`、失敗は `{"error":"コード"}` です。

| メソッドとパス | 入力・結果 |
| --- | --- |
| `POST /accounts` | `nickname` を送り、`id, nickname, code, token` を取得 |
| `GET /me` | 自分の `id, nickname, code`、承認済みの `friends`、受け取った `requests, invites`、共有 `mixes` |
| `POST /requests` | 相手の `code` で申請 |
| `POST /requests/{id}/accept`・`/decline` | 申請者のアカウントIDを指定して受取人が操作 |
| `DELETE /friends/{id}` | フレンド関係を解除 |
| `PUT /presence` | `{"track":曲}`。停止時は `{"track":null}` |
| `PUT /taste` | `{"tracks":[...]}` で共有用の選曲を置換、空配列で取り下げ |
| `POST /friends/{id}/party` | `{"link":"bitchord://party/ABC123?server=..."}` で招待 |
| `DELETE /invites/{id}` | 受取人が招待を閉じる |
| `POST /friends/{id}/mix` | `request_id` と任意の `title` を送り、`id, title, from_name, tracks` を取得 |
| `DELETE /account` | 自分のアカウントを削除 |

`GET /me` は再生中のフレンドに `presence_expires_in`、招待に `expires_in` を返します。どちらもサーバーで有効な残り秒数です。読み取りや同一の招待の再送で期限は延びません。端末はオフラインでも期限を過ぎた表示を消します。旧サーバーで残り秒数がない場合には、最後の取得から再生状態は最大100秒、招待は最大600秒で表示を消します。

曲は `id`（11文字のYouTube動画ID）、`title`、`artist`、任意の `thumbnail_url` です。ローカルファイルのパス、認証付き画像URLなどはアルバム画像として共有しません。ミックスを新規作成する操作ごとにUUIDを1個生成し、タイムアウト後の再送では同じ `request_id`・相手・タイトルを使います。別目的への使い回しは409 `request_id_conflict`、取り下げ済みのミックスは410 `mix_removed`、どちらかの選曲が空なら409 `taste_required` です。

フレンドは最大50人、申請は送受信それぞれ最大50件です。ミックスは送信者ごとに24時間で20件まで新しく作成できます。既存のリクエストIDでの再送はこの枠を消費しません。`GET /me` は最新8件を返します。`next_mixes_before` が整数のときは `GET /me?mixes_before=<値>` で次のページを取得できます。認証失敗は401、フレンド以外への送信は403、コード不一致は404、レート超過は429です。
