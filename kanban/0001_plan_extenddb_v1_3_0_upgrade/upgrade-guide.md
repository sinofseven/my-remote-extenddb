# ExtendDB SQLite 版を 1.1.0 から 1.3.0 に更新する

**1.2.0 を経由せずに移行できる。** ただし、イメージを差し替えて `make deploy` するだけでは起動できない。書き込みを止め、復元用の世代を確保し、1.3.0 の一時コンテナで一度だけ `migrate --yes` を実行する。**旧版に戻すには移行前の DB が必要**。切り戻し判断まで通常の書き込みを再開しない。

## この環境での判断

|区分|対象|対応|
|---|---|---|
|必須|SQLite|履歴 12 → 15。13 は PostgreSQL 用、14 は Cassandra 用で SQLite では両方とも対象外として記録。15 は `tables.table_class_updates` を追加する非互換変更。テーブルが 0 件でも必要。手動 SQL は不要。|
|必須|Quadlet|移行成功後に `quadlet/extenddb-app.container` の Image 末尾を `:1.3.0` に変更。運用時に architecture.md の対象版と定義例も同期する。旧定義と旧イメージを保管する。|
|変更不要|TOML と TLS|提供された設定のまま検証成功。IPv4 全アドレス、既定ポート 18443、ap-northeast-1、証明書・鍵、SQLite のマウント先を維持。1.2.0 で追加された foreground はイメージの --foreground で指定済み。catalog_upgrade は既定の refuse を維持。1.3.0 の追加設定なし。|
|変更不要|Makefile・バックアップ|Makefile は Quadlet からイメージ名を取得。初期化用の `make init` は実行しない。現行の .backup と TOML コピーを継続。1.2.0 の内蔵バックアップ機能の既定化に伴う切替は不要。Podman secrets は別管理。|
|要確認|クライアント|既存の SigV4、IAM、TLS 検証を維持。管理 CLI の IPv6 表記修正は現行 IPv4 接続に影響しない。削除済みロールセッションでの署名は拒否される。必要時は再取得。認証エラーの全文一致テストも見直す。|

利用している場合は、SQLite の並列 Scan を移行前に完了するか、移行後に先頭からやり直す。セグメント割当が変わる。Streams の旧イテレータは最終処理済み番号から AFTER_SEQUENCE_NUMBER で再取得する。バッチの未処理分の再試行、数値・真偽値・NULL に対する size() の拒否、30 日間に 2 回までのテーブルクラス変更も確認する。バイナリキーに IAM の LeadingKeys を使う場合は表記差による判定を[公式の挙動変更一覧](https://github.com/ExtendDB/extenddb/blob/v1.3.0/docs/manuals/07-upgrade-manual.md#behavior-changes-by-release)で確認する。

## 2026-12-23 の検証範囲

ZIP と展開済みの SQLite・TOML は各々バイト一致。SQLite の integrity_check は ok。**提供世代のユーザーテーブルは 0 件**。アカウント 3、IAM ユーザー 3、アクセスキー 2 の件数は移行前後で一致した。業務データがある想定なら、対象インスタンスとバックアップ世代を照合するまで中止する。ファイルには認証関連の情報が含まれるため Git に追加しない。

公開イメージの検証時のマルチアーキテクチャ digest は `sha256:b31f1020033a99992ae5c4dcea7ea37552471289562ef54a42d2488b857dd915`。ローカル Podman でネットワークを遮断し、複製と試験証明書を使用。下記の移行、verify、再プレビュー、整合性確認に成功。macOS 共有ディレクトリでは起動時に一度 SQLite code 14 が発生し、原因未確定。専用ボリュームでは再作成を含む 2 回の起動と CLI healthcheck が成功した。VPS の実マウント、実証明書、Tunnel、認証、データ入りテーブル、旧版への復元は未検証。

## 本番の手順

### 1. 停止前に準備する

VPS の管理ユーザーでリポジトリ直下から実施。以下は同じ Bash で段階ごとに実行し、期待と異なる結果なら次に進まない。現行の `make status`、テーブル一覧、代表データ、管理 CLI の読み取り結果を控える。旧イメージと Quadlet の実配備版、別保管の TLS 鍵・証明書と Tunnel トークンの復旧可否を確認。検証用に新しいバックアップを別ディレクトリへ復元し、下記の移行と旧版復旧を予行する。DB の自動コピーと手動バックアップ、WAL、退避用の空き容量を確保する。

```bash
base=/home/svc-extenddb/extenddb
data=$base/data
image=ghcr.io/luciferous-container-images/extenddb-sqlite-release:1.3.0
svc_podman() {
  sudo -H -u svc-extenddb sh -c 'cd "$HOME" && exec env XDG_RUNTIME_DIR=/run/user/$(id -u) podman "$@"' sh "$@"
}
svc_podman pull "$image"
svc_podman image inspect "$image" --format '{{.Digest}} {{.Config.User}} {{.Config.Cmd}}'
svc_podman run --rm --network=none "$image" --version
```

1.3.0、SQLite migration 15、UID/GID 65532 と foreground 起動を確認。digest が異なる場合は配布元と差分を再確認する。

切り戻し用に実配備中の 3 ファイルとタイマー状態を管理ユーザー専用の場所に保存する。表示された絶対パスと稼働中のイメージ ID を作業記録に残す。旧タグが別の ID を指す場合は更新前に解消する。

```bash
rollback=$(mktemp -d "$HOME/extenddb-rollback.XXXXXXXX")
printf '%s\n' "$rollback"
units=/etc/containers/systemd/users/$(id -u svc-extenddb)
cp "$units"/{extenddb-app.container,extenddb-app.network,extenddb-cloudflared.container} "$rollback/"
sudo systemctl --user --machine=svc-extenddb@.host show extenddb-backup.timer \
  -p UnitFileState -p ActiveState > "$rollback/timer.txt"
svc_podman inspect --format '{{.Image}}' extenddb > "$rollback/image-id"
cat "$rollback/timer.txt" "$rollback/image-id"
svc_podman image inspect "$(sed -n 's/^Image=//p' "$rollback/extenddb-app.container")" --format '{{.Id}}'
```

### 2. 停止して復元点を確保する

外部アクセスをメンテナンス状態に保つ。`make deploy` は Tunnel も再起動するため、テスト担当者のみ接続できるよう事前に制限する。タイマーの元の有効状態を記録し、有効なら `make backup-disable`。実行中のバックアップ完了を待つ。

```bash
make stop
svc_podman ps
sudo test -e "$data/sqlite/extenddb.sqlite.lock" &&
  sudo flock -w 90 "$data/sqlite/extenddb.sqlite.lock" true
```

両コンテナ停止とロック解放を確認。ロックファイルがなければ停止後 90 秒待ち、DB 使用プロセスがないことを確認。ロック取得失敗なら中止。ファイルを削除して回避しない。

バックアップサービス導入済みなら `make backup`。未導入なら先にセクション 10 に従い導入する。新規の `data/backups/<世代>/` にある SQLite と TOML をセットで別の安全な場所へ保全。管理ユーザーで `(cd "$generation" && sqlite3 -readonly 'file:extenddb.sqlite?immutable=1' 'PRAGMA integrity_check; SELECT max(id) FROM extenddb_migrations;')` を実行し、ok と 12 を確認する（generation は保全した世代の絶対パス）。停止中の TOML と一致することも確認。自動生成される DB 単体のコピーには TOML が含まれない。

`immutable=1` は .backup で作成した静止済みの単体 DB に限って使う。稼働中の DB や WAL を伴うコピーには使わない。保全した世代を明示的に指定し、更新前の照合用にチェックサムを保存する。世代のパスも作業記録に残す。

```bash
read -r -p '保全した更新直前の世代の絶対パス > ' generation
sudo cmp "$generation/extenddb.toml" "$data/config/extenddb.toml" &&
  (cd "$generation" && sha256sum extenddb.sqlite extenddb.toml) > "$rollback/files.sha256"
```

### 3. 旧サービス停止中に 1.3.0 で移行する

```bash
catalog_tool() {
  svc_podman run --rm --network=none \
    -v "$data/config:/var/lib/extenddb" \
    -v "$data/sqlite:/var/lib/extenddb-sqlite" \
    --secret extenddb_tls_cert,type=mount,target=/var/lib/extenddb/.extenddb/tls/cert.pem,uid=65532,gid=65532,mode=0444 \
    --secret extenddb_tls_key,type=mount,target=/var/lib/extenddb/.extenddb/tls/key.pem,uid=65532,gid=65532,mode=0400 \
    "$image" "$@" --config /var/lib/extenddb/extenddb.toml
}
rc=0
catalog_tool migrate || rc=$?
printf 'preview exit=%s\n' "$rc"
```

**初回は終了値 3 と Pending 13・14・15 が正常**。他の履歴や異常があれば中止。復元点の確認後にだけ次を実行する。

```bash
catalog_tool migrate --yes &&
  catalog_tool verify &&
  catalog_tool migrate
```

すべて終了値 0、Current 15、未適用なしを確認。DB の隣に pre-migration コピーができるため保護する。失敗時は旧サービスを起動せず、下記の復旧判断へ進む。

### 4. デプロイと受入判定

1. Image を準備済みの 1.3.0 に変更し、`make deploy`、`make status`、`make logs` を順に確認。再起動ループや DB・TLS エラーがないこと。コンテナの自動ヘルスチェック定義には依存しない。
2. `svc_podman exec extenddb /usr/local/bin/extenddb healthcheck --config /var/lib/extenddb/extenddb.toml` の成功を確認。
3. クライアント Tunnel 経由で `aws --profile extenddb dynamodb list-tables` と代表データの読み取りを比較。同じ接続で `aws --profile extenddb dynamodb list-tables --no-sign-request` が認証拒否されることも確認。TLS 検証は有効のまま、権限外操作の拒否と管理 CLI のログインも確認する。
4. 専用テストデータを書き、`make restart` 後に読み戻して片付ける。再度バックアップし、別環境で同世代の TOML と DB の復元を確認。元が有効なら `make backup-enable` でタイマーを戻す。定期実行の次世代も確認する。
5. [受入チェックリスト](../../architecture.md)のセクション 11 と照合し、合格してから書き込みを再開する。

## 失敗時に 1.1.0 へ戻す

**復元点より後の書き込みや IAM の変更は復元先に反映されない。** 書き込みを再開済みなら、まず流入を止める。下記の退避後、差分の回収・再投入方針が決まるまで旧版を公開しない。移行済み DB に 1.1.0 を接続したり、履歴を手動で書き換えたりしない。

### 1. 旧イメージと復元元を特定する

VPS の管理ユーザーでリポジトリ直下から実施する。新しい Bash の場合は「本番の手順」1 の `base`、`data` と `svc_podman` 関数を再定義する。以降は同じ Bash で実行し、各ブロックが失敗したら停止する。移行後のバックアップが混ざるので、最新世代の自動選択は避ける。

```bash
read -r -p '更新前に保存した rollback の絶対パス > ' rollback
read -r -p '保全した更新直前の世代の絶対パス > ' generation
old_image=$(sed -n 's/^Image=//p' "$rollback/extenddb-app.container")
(
  set -eu
  test "$old_image" = ghcr.io/luciferous-container-images/extenddb-sqlite-release:1.1.0
  test "$(svc_podman image inspect "$old_image" --format '{{.Id}}')" = "$(cat "$rollback/image-id")"
  svc_podman run --rm --pull=never --network=none "$old_image" --version
  svc_podman secret inspect extenddb_tls_cert extenddb_tls_key extenddb_tunnel_token >/dev/null
  cat "$rollback/timer.txt"
  test -s "$rollback/files.sha256"
  cd "$generation"
  sha256sum -c "$rollback/files.sha256"
  sqlite3 -readonly 'file:extenddb.sqlite?immutable=1' 'PRAGMA integrity_check; SELECT max(id) FROM extenddb_migrations; SELECT count(*) FROM tables;'
)
```

1.1.0、両ファイルの照合成功、整合性 ok、履歴 12、更新前と同じテーブル数を確認。旧イメージがローカルにない場合は保管先から復旧し、ID を再照合する。復元点が不明なら作業を止める。

### 2. 外部接続・定期処理・両サービスを止める

更新時と同じ外部アクセス制限を維持する。タイマーが現在有効または稼働中なら `make backup-disable`。バックアップと移行コンテナの終了を待つ。

```bash
sudo systemctl --user --machine=svc-extenddb@.host show \
  extenddb-backup.timer extenddb-backup.service -p Id -p ActiveState
make stop
svc_podman ps
if sudo test -e "$data/sqlite/extenddb.sqlite.lock"; then
  sudo flock -w 90 "$data/sqlite/extenddb.sqlite.lock" true
else
  sleep 90
fi
```

タイマーとジョブが inactive、両サービスと DB 使用プロセスが停止、ロック解放済みであることを確認する。ロック取得に失敗したら中止する。

**プレビューだけで中止した場合**は、現行 DB の整合性 ok・履歴 12、TOML が更新前と一致することを次のコマンドで確認し、手順 4 へ進む。`migrate --yes` を開始した場合や変更の有無が不明な場合は手順 3 を実施する。

```bash
svc_podman unshare sqlite3 -readonly "$data/sqlite/extenddb.sqlite" \
  'PRAGMA integrity_check; SELECT max(id) FROM extenddb_migrations;'
sudo cmp "$generation/extenddb.toml" "$data/config/extenddb.toml"
```

### 3. 復元用のファイルを用意し、移行後の DB と入れ替える

同一ファイルシステム内に退避先を作る。既存の SQLite ディレクトリは WAL・SHM・ロックファイルごと移動し、復元先にはバックアップの DB 本体だけを配置する。設定ディレクトリ内の他のファイルは維持する。

```bash
rescue=$(sudo mktemp -d "$data/rollback.XXXXXXXX")
printf '退避先 %s\n' "$rescue"
(
  set -eu
  test -n "$rescue"
  test -n "$data"
  (cd "$generation" && sha256sum -c "$rollback/files.sha256")
  sudo install -d -m 0700 "$rescue/restored"
  sudo install -m 0600 "$generation/extenddb.sqlite" "$rescue/restored/extenddb.sqlite"
  sudo install -m 0600 "$generation/extenddb.toml" "$rescue/restored.toml"
  sudo cmp "$generation/extenddb.sqlite" "$rescue/restored/extenddb.sqlite"
  sudo cmp "$generation/extenddb.toml" "$rescue/restored.toml"
  sudo chown --reference="$data/sqlite" "$rescue/restored" "$rescue/restored/extenddb.sqlite"
  sudo chown --reference="$data/config" "$rescue/restored.toml"
  sudo mv -T "$data/sqlite" "$rescue/previous-sqlite"
  sudo mv -T "$data/config/extenddb.toml" "$rescue/previous.toml"
  sudo mv -T "$rescue/restored" "$data/sqlite"
  sudo mv -T "$rescue/restored.toml" "$data/config/extenddb.toml"
  svc_podman unshare stat -c '%u:%g %a %n' "$data/sqlite" "$data/config" \
    "$data/sqlite/extenddb.sqlite" "$data/config/extenddb.toml"
)
```

退避先を記録する。所有者は Podman 名前空間内で 65532:65532、ディレクトリは 700、復元ファイルは 600 が期待値。途中で失敗したら再実行せず、停止状態で `sudo ls -la "$rescue" "$data" "$data/config"` を使って移動済みのファイルを特定する。退避物は復旧確認と差分回収が済むまで保護する。

### 4. 1.1.0 で検証し、旧 Quadlet を再配備する

「本番の手順」3 の `catalog_tool` 関数定義だけを使う。新しい Bash では関数を再定義する。次のサブシェル内だけ旧イメージを指定する。

```bash
(
  set -eu
  image=$old_image
  catalog_tool verify
  for file in extenddb-app.container extenddb-app.network extenddb-cloudflared.container; do
    diff -u "quadlet/$file" "$rollback/$file" || test "$?" -eq 1
  done
)
```

verify が成功し、履歴が 12 であることを確認。差分に別作業の変更が含まれる場合は上書きせず、旧定義を配備する専用の作業コピーを用意する。`make deploy` はリポジトリから 3 ファイルを再インストールし、Tunnel も起動する。外部制限を維持したまま実施する。

```bash
(
  set -eu
  cp "$rollback"/{extenddb-app.container,extenddb-app.network,extenddb-cloudflared.container} quadlet/
  make deploy
  make status
  make logs
  test "$(svc_podman inspect --format '{{.Image}}' extenddb)" = "$(cat "$rollback/image-id")"
  svc_podman exec extenddb /usr/local/bin/extenddb --version
  svc_podman exec extenddb /usr/local/bin/extenddb healthcheck --config /var/lib/extenddb/extenddb.toml
)
```

### 5. 復旧を判定してアクセスと定期処理を戻す

両サービスが稼働し、1.1.0 のヘルスチェックが成功したら、許可したクライアントから TLS 検証を有効にして順番に実行する。

```bash
aws --profile extenddb dynamodb list-tables
aws --profile extenddb dynamodb list-tables --no-sign-request
```

最初は更新前の一覧と一致し、次は署名なしのため認証拒否となること。接続障害や TLS エラーは不合格。管理 CLI、代表データ、権限外操作の拒否、テストデータの `make restart` 後の読み戻しも確認する。異常時は公開せず `make stop` してログと退避物を調べる。

更新前が enabled・active の場合のみ VPS で以下を実行する。無効だったタイマーは無効のままにする。

```bash
make backup-enable
sudo systemctl --user --machine=svc-extenddb@.host list-timers extenddb-backup.timer
```

新規世代の SQLite と TOML、履歴 12、次回実行時刻を確認する。差分の処理と受入確認が完了したら外部制限を解除する。次回の配備で 1.3.0 に戻らないよう、配備元の Image も確認する。

## 根拠

- [1.2.0 リリース](https://github.com/ExtendDB/extenddb/releases/tag/v1.2.0)・[1.3.0 リリース](https://github.com/ExtendDB/extenddb/releases/tag/v1.3.0)
- [公式移行・切り戻し手順](https://github.com/ExtendDB/extenddb/blob/v1.3.0/docs/manuals/07-upgrade-manual.md)・[設定仕様](https://github.com/ExtendDB/extenddb/blob/v1.3.0/docs/configuration.md)
- [SQLite 移行 15 の実装](https://github.com/ExtendDB/extenddb/blob/v1.3.0/crates/storage-sqlite/src/migrations/m0015_table_class_updates.rs)・[配布イメージの Dockerfile](https://github.com/luciferous-container-images/extenddb-sqlite-release/blob/master/Dockerfile)
