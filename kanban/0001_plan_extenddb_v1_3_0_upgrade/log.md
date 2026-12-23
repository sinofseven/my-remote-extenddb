# 作業ログ
開始 2026-12-23T11:49:22+09:00

## タスク概要
## 要望
`tmp/backups/` にある現行の設定とバックアップを参照し、v1.1.0 から v1.3.0 までの変更点と照らし合わせて、以下をまとめる。

- 現行環境に影響する互換性の問題と、設定変更やデータ移行の要否
- 事前準備、更新作業、更新後の動作確認を行う順序
- 問題が発生した場合にバックアップから元の環境に戻す手順と注意点

今回は調査と手順の整理までとし、実環境の更新は行わない。

## 調査結果
- 起票ファイルに目的・要望があり、完了サマリーなし。git status は kanban/ が未追跡。
- find で tmp/backups/ の ZIP と展開済み extenddb-backup/ 以下の SQLite と TOML を確認。
- rg で quadlet/extenddb-app.container の sqlite-release:1.1.0、extenddb-cloudflared.container の 2026.12.2、Makefile の Image 読み出し、既存ファイルがある場合の初期化拒否とリージョン設定を確認。
- architecture.md の管理 CLI、初期化、バックアップ、受入条件は 1.1.0 の運用を前提とする。backup/backup.sh は .backup と TOML コピー後に同一世代として公開する。

## プランニング経緯と会話
ユーザーは v1.1.0 から v1.3.0 への更新の懸念と資料の場所を提示。起票後、実行の問いに「はい」。以下の初回計画を提示し「進めてください」と承認された。修正なし。

## 実装プラン
1. v1.1.0 から v1.3.0 までの公式リリースノートとソースコードを調査。破壊的変更、非推奨設定、段階的なアップグレードの必要性を確認。
2. extenddb.toml の設定互換性、SQLite のスキーマ変更とマイグレーションの要否、認証、IAM、TLS、管理 CLI への影響、コンテナイメージ、Quadlet、Makefile、バックアップ処理の変更要否を調査。
3. 更新前の準備とバックアップ、更新作業と動作確認、障害発生時のロールバック手順を整理。
4. 必須作業、推奨作業、変更不要な項目、未確認事項を区別して upgrade-guide.md にまとめる。実環境更新・原本変更・コミットなし。

## 編集ファイル・実行コマンド・判断・問題

### 現状調査と配布物
- cat、sed、rg で Quadlet のマウント、TLS secret、Makefile の deploy による両サービス再起動と backup ターゲットを照合。Python tomllib、zipfile、SQLite immutable 接続で ZIP と展開済みの両ファイルが一致、integrity_check が ok。user_version は 0 だが extenddb_migrations は 1〜12。tables 0、accounts 3、iam_users 3、access_keys 2、iam_sessions と backups は各 0。個別レコードは記載しない。
- Web で v1.3.0 ページを開けず、curl の DNS エラー後、承認付き GitHub API で v1.2.0 と v1.3.0 のリリース取得。codeload の両端タグを一時領域に展開。公式アップグレード手順、設定仕様、SQLite 移行15と manage_http.rs の diff を照合。管理接続の IPv6 括弧対応は現行 IPv4 に影響なし。
- イメージ用リポジトリの短縮名は 404。architecture.md の正式な名前から Dockerfile と GHCR マニフェストを確認。匿名 pull で linux/amd64 と arm64 を確認。podman machine list はサンドボックス内で失敗、承認付きで起動済みと確認。digest 指定で podman run --rm --network=none … --version は 1.3.0、SQLite migration 15、test-hooks disabled。

### 一時コピーによる実機検証
- Python TemporaryDirectory に TOML と DB をコピー。openssl req で検証用証明書を生成。Podman の --network=none、keep-id、UID/GID 65532 で実行。migrate は 3、migrate --yes は 0、自動退避 1495040 bytes、verify は Current 15 で 0、再プレビューは 0。SQLite 再検査で integrity_check ok、13 と 14 は not_applicable、15 は applied、追加列あり、accounts・iam_users・access_keys の件数不変。
- macOS 共有ディレクトリの起動試験では自動削除後 inspect 不能。ログを取得し直すと SQLite code 14 が一度発生し次は起動。podman healthcheck run は定義なしで 125。検証用スクリプトの sed 構文と作業ディレクトリの誤りを修正し、tar と podman volume import で一時専用ボリュームへ複製。移行の終了値は同じ。コンテナを作り直して同一ボリュームで二度起動し、両方 running true、podman exec によるバイナリの healthcheck はともに 0。一時コンテナ・専用ボリュームとコピーを破棄した。共有ディレクトリでのエラー原因は未確定。

### 成果物と最終確認
upgrade-guide.md に必須変更と維持する設定、停止・退避・移行・受入・復旧手順、参照資料と未検証範囲を記載。Python zipfile で原本再照合、bash -n で掲載シェルブロックの構文を確認。git status で変更範囲を確認。実環境の更新やコミットは行っていない。

完了 2026-12-23T11:54:37+09:00

### 追加作業 2026-12-23T12:00:41+09:00

ユーザーから 1.1.0 に戻す手順を本番の更新手順と同様に書くよう依頼。Makefile の prepare・deploy・backup-enable、backup/backup.sh の ACL、バックアップユニット、旧版の verify 仕様を照合した。upgrade-guide.md に更新前の配備ファイル・イメージ ID・タイマー状態・チェックサムの保存を追加。切り戻しはプレビューのみと適用開始後で分け、退避、復元、旧版検証、再配備、受入判定を記載した。全 Bash ブロックを bash -n で確認し、一時コピーで sqlite3 -readonly 単独は code 14。静止済みの .backup 単体に限定して immutable=1 を指定するよう修正。提供世代で掲載 SQL を再実行し ok、12、0 件。VPS の停止、ファイル交換、再配備は実行していない。
