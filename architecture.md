# ExtendDB セルフホスト構成・運用設計

- 更新日：2026-12-03
- 対象：Ubuntu 24.04 / Rootless Podman / ExtendDB 1.1.0（SQLite）/ Cloudflare Tunnel
- 方針：ExtendDBとcloudflaredは初回起動からQuadletで運用する。配布用ファイルはリポジトリに置く。VPSでの結合検証は今後行う。

## 1. 目的と採用方針

VPS上にDynamoDB互換のKVSを常駐させ、Cloudflare Workersから利用する。管理端末のAWS CLI・Boto3、および必要に応じて外部サーバーからも接続できるようにする。業務用WARPと個人環境を混在させないため、個人用WARPへの登録や設定変更は行わない。

| 項目 | 採用方針 |
|---|---|
| データベース | ExtendDB SQLite backend（単一インスタンス） |
| コンテナ | ExtendDBとcloudflaredを同じRootless Podmanユーザー・専用ネットワークで運用 |
| 実行ユーザー | `svc-extenddb`（対話ログイン無効、linger有効） |
| サービス管理 | Quadlet + systemd user service |
| 外部公開 | ホストへのポート公開なし。AWS CLIとBoto3でHTTPS公開ホスト名を1つ共用 |
| TLS | Cloudflare Origin CA（ECC）、証明書の完全検証を維持 |
| Workers | VPC Service Bindingを第一候補。VPC Network Bindingも選択可 |
| 管理端末 | AWS CLI v2の専用設定とプラグイン + HTTPS公開URL + Access Service Token |
| 外部のBoto3 | 同じHTTPS公開URL + Access Service Token |
| 認証 | すべての経路でExtendDBのSigV4・権限チェックを維持 |
| Secrets | Podman Secrets（`file` ドライバー、コンテナにはファイルとしてマウント） |
| 永続化 | ホストの専用データディレクトリに保存 |

**注意：** ExtendDB公式はSQLiteバックエンドを開発・CI用途として位置付けている。業務上の重要データに使用する場合は耐障害性、同時書き込み性能、バックアップ・復元を検証し、必要ならPostgreSQLバックエンドへ変更する。DynamoDBとの完全互換性も前提にしない。

## 2. 全体構成

```mermaid
flowchart TD
    W[Cloudflare Workers] --> V[Workers VPC Binding]
    A[AWS CLI 管理端末] -->|HTTPS / SigV4| G[Cloudflare Access / CLI用Service Token]
    B[外部 Boto3] -->|同じHTTPS公開URL| X[Cloudflare Access / Service Token]
    V --> T[Cloudflare Tunnel]
    G --> T
    X --> T
    subgraph VPS[Ubuntu VPS / svc-extenddb / Rootless Podman]
        subgraph NET[専用コンテナネットワーク]
            C[cloudflared] -->|HTTPS 18443| E[ExtendDB]
        end
        E --> D[(SQLite / 永続ストレージ)]
        S[Origin CA 証明書・秘密鍵] --> E
        K[Tunnel Token] --> C
    end
    T --> C
```

| 経路 | 接続先の例 | TLSを検証する主体 | Cloudflare側の許可条件 |
|---|---|---|---|
| Workers VPC | `https://internal.extenddb.vps.example.com:18443` | Workers VPC | 不要（公開Accessを経由しない） |
| AWS CLI | `https://extenddb.vps.example.com` | クライアントはEdge証明書、cloudflaredはOrigin CA | プラグインで付与するAccess Service Token |
| 外部Boto3 | `https://extenddb.vps.example.com` | クライアントはEdge証明書、cloudflaredはOrigin CA | Access Service Token |

AWS CLIと外部Boto3は `extenddb.vps.example.com` を共用する。WorkersはVPC Serviceを通じて内部ホスト名へ接続する。各経路でExtendDBのSigV4認証と権限チェックを適用する。本文のホスト名はサンプル。配布用設定、証明書のSAN、Cloudflare設定、クライアント設定には実環境の名前を揃えて指定する。Tunnel IDとVPC Service IDは作成時に取得した値を使う。

## 3. OSユーザーとファイル配置

### サービスユーザーの作成

VPSの管理ユーザーがリポジトリルートで `make create-user` を実行する。新規環境では、専用グループとホームディレクトリを持つ `svc-extenddb` を作成する。ログインシェルは `/usr/sbin/nologin` にする。UID/GIDはOSに割り当てさせる。既存の `svc-extenddb` がある場合は `make create-user` が既存ユーザーのUID/GIDを表示する。

```fish
make create-user
```

手動で作成する場合は以下を実行する。

```bash
sudo useradd --create-home --home-dir /home/svc-extenddb \
    --user-group --shell /usr/sbin/nologin svc-extenddb
```

Ubuntuの標準的なファイルベースの割り当てでは、`useradd` がRootless Podman用のsubuid/subgidを割り当てる。ホームディレクトリとログインシェル、実際のUID/GID、subuid/subgidの範囲を確認する。 [Ubuntu 24.04 useradd(8)](https://manpages.ubuntu.com/manpages/noble/man8/useradd.8.html)

```bash
getent passwd svc-extenddb
id svc-extenddb
sudo grep '^svc-extenddb:' /etc/subuid /etc/subgid
```

確認済みの環境ではUIDは1001、subuid/subgidはそれぞれ `165536:65536`。新規環境では割り当てられた値を使う。Rootless Podman用に各割り当てで65,536個確保されていることを確認する。コンテナ内のUID/GIDに合わせて所有権を変更する操作は `podman unshare` 内で行う。

#### subuid/subgidの重複確認

割り当ての書式は `ユーザー名またはUID:開始ID:個数` で、範囲の末尾は「開始ID + 個数 − 1」。たとえば `165536:65536` は165536〜231071を表す。重複は `/etc/subuid` と `/etc/subgid` の各ファイル内で独立に判定する。両ファイルで同じ数値範囲を使ってよい。 [Ubuntu 24.04 subuid(5)](https://manpages.ubuntu.com/manpages/noble/man5/subuid.5.html) · [Ubuntu 24.04 subgid(5)](https://manpages.ubuntu.com/manpages/noble/man5/subgid.5.html)

以下をBashで実行する。`svc-extenddb` の全範囲を他ユーザーの全範囲と比較し、重複があれば相手の割り当て行を表示する。両ファイルが「重複なし」になれば確認完了。

```bash
(
    set -e
    service_uid=$(id -u svc-extenddb)
    result=0
    for file in /etc/subuid /etc/subgid; do
        sudo awk -F: -v user=svc-extenddb -v uid="$service_uid" '
        NF == 3 && $2 ~ /^[0-9]+$/ && $3 ~ /^[1-9][0-9]*$/ {
            start = $2 + 0
            end = start + $3 - 1
            if ($1 == user || $1 == uid) {
                own_start[++own] = start
                own_end[own] = end
            } else {
                other_start[++other] = start
                other_end[other] = end
                other_entry[other] = $0
            }
        }
        END {
            if (!own) {
                print FILENAME ": svc-extenddb の割り当てなし"
                exit 1
            }
            for (i = 1; i <= own; i++) {
                for (j = 1; j <= other; j++) {
                    if (own_start[i] <= other_end[j] && other_start[j] <= own_end[i]) {
                        print FILENAME ": 重複あり: " other_entry[j]
                        overlap = 1
                    }
                }
            }
            if (!overlap) print FILENAME ": 重複なし"
            exit overlap
        }' "$file" || result=1
    done
    exit "$result"
)
```

lingerはセクション5.1の `make prepare` で有効にする。手動でセットアップする場合は `sudo loginctl enable-linger svc-extenddb` を実行する。

### 管理用fish関数

管理ユーザー（`ubuntu`）の `~/.config/fish/config.fish` に追加する。

```fish
function podman-extenddb
    sudo -H -u svc-extenddb \
        env XDG_RUNTIME_DIR=/run/user/(id -u svc-extenddb) \
        podman $argv
end

function systemctl-extenddb
    sudo systemctl --user --machine=svc-extenddb@.host $argv
end
```

Podmanに渡すホスト側のファイルやディレクトリは絶対パスで指定する。実行元のディレクトリに `svc-extenddb` がアクセスできない場合は、`cannot chdir` が発生することがある。

```fish
podman-extenddb info
podman-extenddb unshare cat /proc/self/uid_map
podman-extenddb unshare cat /proc/self/gid_map
```

#### ExtendDB CLIを実行する

VPSの管理ユーザーで、`make prepare` の後にリポジトリルートから次を実行する。Cloudflare Origin ECCのルートCAを取得し、コンテナにマウントされる設定ディレクトリへ配置する。

```fish
make download-origin-ca
```

次の関数を管理ユーザーの `~/.config/fish/config.fish` に追加する。同じファイルで `set -g EXTENDDB_MANAGE_HOST <内部ホスト名>` を設定する。内部ホスト名には、稼働中のQuadletで `--network-alias` に指定した実際の名前を使う。ルートCAをPodman secretとして別途マウントしている場合は、`ca_path` をそのマウント先に変更する。

```fish
function extenddb --description 'Run the ExtendDB CLI in the running container'
    set -l service_uid (id -u svc-extenddb); or return
    set -l runtime_dir /run/user/$service_uid
    set -l exec_opts --interactive
    set -l sudo_opts -H -u svc-extenddb

    if isatty stdin; and isatty stdout
        set -a exec_opts --tty
    end

    if test "$argv[1]" = manage
        and not contains -- --help $argv
        and not contains -- -h $argv
        and not test "$argv[2]" = help
        if not set -q EXTENDDB_MANAGE_HOST[1]; or test -z "$EXTENDDB_MANAGE_HOST"
            printf '%s\n' 'Set EXTENDDB_MANAGE_HOST to the deployed Quadlet network alias.' >&2
            return 2
        end
        set -l endpoint "https://$EXTENDDB_MANAGE_HOST:18443"
        set -l ca_path /var/lib/extenddb/origin-ca-ecc.pem
        set -a exec_opts --env EXTENDDB__SERVER__TLS__CERT_PATH=$ca_path

        if not set -q EXTENDDB_PASSWORD[1]; or test -z "$EXTENDDB_PASSWORD"
            if not isatty stdin
                printf '%s\n' 'Set EXTENDDB_PASSWORD for non-interactive use.' >&2
                return 2
            end
            read --silent --function --export --prompt-str 'ExtendDB admin password: ' EXTENDDB_PASSWORD; or return
            test -n "$EXTENDDB_PASSWORD"; or return 2
        else
            set -fx EXTENDDB_PASSWORD "$EXTENDDB_PASSWORD"
        end
        set -a sudo_opts --preserve-env=EXTENDDB_PASSWORD
        set -a exec_opts --env EXTENDDB_PASSWORD

        set argv manage --config /var/lib/extenddb/extenddb.toml \
            --endpoint $endpoint $argv[2..-1]
    end

    sudo $sudo_opts /bin/sh -c 'cd "$HOME" && exec "$@"' sh \
        env XDG_RUNTIME_DIR=$runtime_dir \
        podman exec $exec_opts extenddb /usr/local/bin/extenddb $argv
end
```

`manage` はパスワードが未設定なら非表示入力を求め、関数内の環境変数として子プロセスに渡す。非対話実行では `EXTENDDB_PASSWORD` をあらかじめ設定する。CAの上書きはCLIプロセスにだけ適用する。 [ExtendDB 1.1.0の管理CLI実装](https://github.com/ExtendDB/extenddb/blob/v1.1.0/crates/app/src/manage_http.rs)

```fish
source ~/.config/fish/config.fish
extenddb manage --user admin list-accounts
```

### ファイル構成案

```text
管理ユーザーのGitリポジトリ（秘密情報なし）
├── Makefile                      # 必須。VPSでのセットアップ・運用の入口
├── quadlet/
│   ├── extenddb-app.container
│   ├── extenddb-cloudflared.container
│   ├── extenddb-app.network
│   ├── extenddb-backup.service
│   └── extenddb-backup.timer
└── backup/
    └── backup.sh

/home/svc-extenddb/extenddb/      # 実行環境（Git管理外）
├── backup.sh                     # make backup-enable で配置
└── data/
    ├── config/
    │   └── extenddb.toml
    ├── sqlite/
    │   └── extenddb.sqlite
    └── backups/                  # 定期ジョブが世代別に保存

svc-extenddb のRootless Podmanのsecretストア（fileドライバー）
├── extenddb_tls_cert
├── extenddb_tls_key
└── extenddb_tunnel_token

/etc/containers/systemd/users/<UID>/  # Quadlet配置先。UIDは id -u svc-extenddb で確認
```

Gitリポジトリをサービスユーザーに直接見せる必要はない。`sudo install` で設定を配布する。管理者はroot権限を持つため、サービスユーザー分離は管理者からの秘密保護ではなく、他の非特権サービスからの分離を目的とする。

## 4. Cloudflare Origin CA証明書

この構成では、ExtendDBが提示するCloudflare Origin CA証明書に **ECC** を採用する。 [Cloudflare Origin CA](https://developers.cloudflare.com/ssl/origin-configuration/origin-ca/)

Cloudflareの対象ゾーンで **SSL/TLS → Origin Server → Create Certificate** を開く。Cloudflareで秘密鍵を生成する場合は **Private key type** に **ECC** を選び、証明書と秘密鍵をPEM形式で保存する。実際に使うホスト名をSANに含める。

- `internal.extenddb.vps.example.com`（Workers VPC）
- `extenddb.vps.example.com`（AWS CLI・外部Boto3のHTTPS公開URL）

Workers VPC用の内部ホスト名はPodmanネットワーク内のエイリアスで解決する。公開DNSに登録するのはAWS CLI・外部Boto3用のホスト名だけとする。秘密鍵は暗号化した保管場所に保存し、証明書の有効期限と更新手順を管理する。

Workers VPCは2026-02-13からOrigin CAをサポートしている。VPC ServiceのTLS設定は `verify_full` のままとし、独自CAの追加登録は不要。AWS CLIと外部Boto3はCloudflareのEdge証明書を標準のCAバンドルで検証する。

管理CLIがExtendDBへ直接HTTPS接続する場合は、Cloudflare Origin ECCのルートCAを信頼元に指定する。公式のPEMは `make download-origin-ca` で取得し、VPSの `/home/svc-extenddb/extenddb/data/config/origin-ca-ecc.pem` に配置する。ダウンロードしたファイルの保存先は `ORIGIN_CA_FILE` で変更できる。既定値は `origin-ca-ecc.pem`。 [Cloudflare Origin CAのルート証明書](https://developers.cloudflare.com/ssl/origin-configuration/origin-ca/troubleshooting/#the-issuer-of-this-certificate-could-not-be-found)

```fish
make download-origin-ca ORIGIN_CA_FILE=/absolute/path/to/origin-ca-ecc.pem
```

## 5. 初回セットアップ

### 5.1 ディレクトリ作成とsecretの登録

VPS上で管理ユーザーとしてGitリポジトリのルートから `make` を実行する。VPSにGNU Makeを用意する。証明書・秘密鍵・Tunnel Tokenの元ファイルはGit管理外の管理ユーザーだけが読める場所に置く。

```fish
make prepare
make secrets \
    TLS_CERT=/absolute/path/to/cert.pem \
    TLS_KEY=/absolute/path/to/key.pem \
    TUNNEL_TOKEN_FILE=/absolute/path/to/tunnel_token
```

`make prepare` はlingerを有効にし、`user@<UID>.service` の起動を待ってから永続ディレクトリを作成する。Makefile内のPodmanは、`svc-extenddb` に切り替えたあと、そのホームディレクトリから実行する。管理ユーザーのリポジトリをサービスユーザーに公開する必要はない。`make secrets` は管理ユーザーが読み取ったファイルの内容をパイプで標準入力に渡し、未登録のsecretを `svc-extenddb` のRootless Podmanに登録する。登録済みのsecretはそのまま使用する。

`file` ドライバーはsecretをPodmanのストアにファイルとして保存する。保存時に暗号化しないため、ストアはユーザー分離とアクセス権限で保護し、復元用の元ファイルは暗号化して保管する。

イメージの実行UID/GIDは両方とも65532を想定する。cloudflaredの検証時に `podman image inspect` で確認する。上記はデフォルトのユーザー名前空間を前提としており、`keep-id` 等を使う場合は再検討する。

### 5.2 ExtendDBの初期化

Quadletの初回起動前に `make init` で一時コンテナを実行する。使用するイメージタグは `quadlet/extenddb-app.container` から読み取る。セクション5.1で登録した証明書と秘密鍵を、初期化時とQuadletでの稼働時に同じ既定パスへマウントする。このイメージのホームディレクトリは `/var/lib/extenddb`。

| Podman secret | コンテナ内のマウント先 |
|---|---|
| `extenddb_tls_cert` | `/var/lib/extenddb/.extenddb/tls/cert.pem` |
| `extenddb_tls_key` | `/var/lib/extenddb/.extenddb/tls/key.pem` |

```fish
make init
```

初期化は新規環境で一度だけ行い、表示された管理者情報を安全に保存する。`init` はマウント済みの証明書と秘密鍵を使い、次のパスを持つ `data/config/extenddb.toml` を生成する。生成したTOMLは初回起動にそのまま使える。

```toml
[server.tls]
cert_path = "/var/lib/extenddb/.extenddb/tls/cert.pem"
key_path = "/var/lib/extenddb/.extenddb/tls/key.pem"

[storage.sqlite]
path = "/var/lib/extenddb-sqlite/extenddb.sqlite"
```

待受先は `0.0.0.0:18443`。ExtendDB 1.1.0の `init` にはリージョン引数がないため、`make init` が初期化直後にTOMLの `[server].region` を `ap-northeast-1` に設定する。 [ExtendDB 1.1.0の設定生成処理](https://github.com/ExtendDB/extenddb/blob/v1.1.0/crates/app/src/init_helpers.rs)初期化が完了したらセクション9の手順で起動する。管理用のアカウント、IAMユーザー、最小権限のポリシー、アクセスキーは公式Getting Startedの手順で発行する。

Rootless PodmanでExtendDB 1.1.0を使用し、検証用ECC証明書と一時ボリュームを使って確認した。初期化用と稼働用の両コンテナを `podman run` で実行し、TOMLを編集せずに、証明書とホスト名の検証を有効にしたHTTPSの `/health` が `healthy` を返した。VPSのホストディレクトリをバインドマウントする構成とQuadletでの起動は実機未検証。

イメージにはhealthcheckが定義されている。Origin CAへの変更後も正常判定できるかを確認する。healthcheck固有の問題が出た場合は実装に合わせて修正し、通常のクライアント側TLS検証は無効化しない。

## 6. Cloudflare Tunnelとアクセス制御

Remotely-managed Tunnelを1つ作成し、Tunnel Tokenをcloudflaredにファイルで渡す。既存Tunnelを使う場合、他のレプリカからも同じホスト名・ポートに到達できることが必要。異なる場所のコネクタを共用して到達性を保証できない場合は、ExtendDB専用Tunnelに分離する。

### 6.1 AWS CLIとBoto3のHTTPS公開URL

AWS CLIと外部Boto3向けに、Cloudflareで管理しているドメインにHTTPS公開ルートを1つ追加する。公開ホスト名 `extenddb.vps.example.com` はセクション4のOrigin CA証明書のSANに含めておく。公開ルートを保存する前に、同じホスト名に対するAccessの設定を完了する。

#### エッジ証明書を用意する

公開DNSゾーンの **Advanced Certificate Manager** を使い、例では多階層の公開名 `extenddb.vps.example.com` をカバーする。 [Cloudflare Advanced Certificate Manager](https://developers.cloudflare.com/ssl/edge-certificates/advanced-certificate-manager/#multi-level-subdomain-support)

1. Cloudflareダッシュボードで **example.com → SSL/TLS → Edge Certificates** を開く。公開名をカバーする証明書がすでに **Active** であれば、その証明書を使う。
2. 該当する証明書がなければ **Order Advanced Certificate** を選ぶ。**Certificate hostnames** にゾーン頂点の `example.com` と公開名の `extenddb.vps.example.com` を含める。認証局、ドメイン検証方式、有効期間を選択して **Save** を押す。
3. 画面に案内されたドメイン検証を完了し、**Edge Certificates** で公開名をカバーする証明書が **Active** になったことを確認する。AWS CLIとBoto3はこのエッジ証明書を検証する。セクション4のECC Origin CA証明書はExtendDBに配置する。 [Cloudflare Advanced Certificateの発行手順](https://developers.cloudflare.com/ssl/edge-certificates/advanced-certificate-manager/manage-certificates/)

#### Accessアプリケーションを作成する

1. Cloudflareダッシュボードの **Zero Trust → Access controls → Service credentials → Service Tokens** を開く。**Create Service Token** でAWS CLI用の名前と有効期間を指定し、**Generate token** を選ぶ。発行されたClient IDと、その場でだけ表示されるClient Secretを安全に保管する。外部Boto3も使う場合は、別のトークンを発行する。 [Cloudflare Service tokens](https://developers.cloudflare.com/cloudflare-one/access-controls/service-credentials/service-tokens/)
2. **Zero Trust → Access controls → Applications** で **Create new application → Self-hosted and private → Add public hostname** を選ぶ。サブドメインに `extenddb.vps`、ドメインに `example.com` を指定し、パスは空欄にしてホスト名全体を保護する。
3. **Access policies** に下表のポリシーを追加し、**Create** で保存する。 [Cloudflare 公開ホスト名のAccess設定](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/self-hosted-public-app/)

| 用途 | Action | Include | 値 |
|---|---|---|---|
| AWS CLI | **Service Auth** | **Service Token** | AWS CLI専用トークン。 |
| 外部Boto3を使う場合 | **Service Auth** | **Service Token** | 外部Boto3専用トークン。 |

公開ルートでは、Cloudflare AccessがクライアントのService Tokenを検証し、ExtendDBがSigV4署名と操作権限を検証する。AWS CLI用プラグインはセクション8.1で設定する。

#### Tunnelに公開ルートを追加する

1. Cloudflareダッシュボードの **Networking → Tunnels** を開き、この構成で使用するTunnelを選ぶ。新規の場合は **Create a tunnel** から名前を指定して作成し、コネクタのセットアップ画面で表示されるTunnel Tokenをセクション5.1の手順でPodman secretに登録する。cloudflaredはセクション9のQuadletで起動し、一覧でTunnelが **Healthy** になることを確認する。 [Cloudflare Tunnelの作成と公開ルート](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/create-remote-tunnel/)
2. 対象Tunnelの **Routes → Add route → Published application** を開き、次の値を入力する。**Additional application settings** を展開し、TLSとHTTPの項目も確認してから保存する。 [Cloudflare Tunnelのオリジン設定](https://developers.cloudflare.com/tunnel/reference/origin-parameters/)

| ダッシュボード項目 | 値 |
|---|---|
| Subdomain / Domain | `extenddb.vps` / `example.com` |
| Path | 空欄 |
| Service URL | `https://extenddb:18443` |
| Origin Server Name | `extenddb.vps.example.com` |
| HTTP Host Header | 空欄（上書きしない） |
| CA Pool | 通常は空欄（cloudflaredはOrigin CAを信頼）。必要時は正しいルートCAを指定 |
| No TLS Verify | OFF |

保存後は、有効なService TokenとSigV4署名で接続できること、トークンなしや無効なトークンがCloudflareで拒否されることをセクション8と11に沿って確認する。APIキャッシュは無効化し、SigV4が署名するHost・パス・クエリ・ヘッダー・本文を途中で変更しない。管理コンソール等の不要な公開も制限する。

## 7. Workersからの接続

### 7.1 第一候補：VPC Service Binding

ExtendDBのみが接続対象なので、固定ホスト・ポートに限定できるVPC Serviceを優先する。

Cloudflareダッシュボードの **Workers VPC → Services → Create** を開き、以下の値を指定する。 [Cloudflare Workers VPCの作成手順](https://developers.cloudflare.com/workers-vpc/get-started/#3-create-a-vpc-service)

| VPC Serviceの入力項目 | この構成で指定する値 |
|---|---|
| Service name | `extenddb` |
| Tunnel | 同じCloudflareアカウントで稼働中のExtendDB用Tunnelを選ぶ |
| Host or IP address | `internal.extenddb.vps.example.com`。スキーム、ポート、パスを付けず、実環境のQuadletのネットワークエイリアスと揃える |
| Service type（表示される場合） | **HTTP**。HTTPSの接続先もこの種別で設定する |
| Ports | **Use default ports** をオフにし、カスタムポートを選ぶ |
| HTTP port | 空欄。平文HTTPは使わない |
| HTTPS port | `18443` |
| DNS Resolver | **Use tunnel as resolver**。VPS側のcloudflaredがPodmanネットワーク内の名前を解決する |
| Custom resolver IP | 空欄。**Custom resolver** を選んだ場合だけ入力する項目 |
| TLS certificate verification | **Full verification**（`verify_full`） |
| Custom certificate authority | 未選択。Workers VPCはCloudflare Origin CAを信頼する |
| Client certificate | 未選択。ExtendDBへの接続でmTLSを使う場合だけ指定する |

**Create service** が無効のままなら、TunnelとDNS Resolverの選択、ホスト欄の書式、カスタムポート欄のエラーを確認する。Tunnelが選べない場合は、アカウントと権限（**Connectivity Directory Admin**）を確認する。画面がHTTPポートの入力を求める場合は、WranglerでHTTPSポートだけを指定して作成できる。 [VPC ServiceのポートとTLS設定](https://developers.cloudflare.com/workers-vpc/configuration/vpc-services/) · [必要な権限](https://developers.cloudflare.com/workers-vpc/get-started/#required-roles)

```bash
npx wrangler vpc service create extenddb \
  --type http \
  --tunnel-id '<TUNNEL_UUID>' \
  --hostname internal.extenddb.vps.example.com \
  --https-port 18443 \
  --cert-verification-mode verify_full
```

作成後に表示される **Service ID** を、以下の `service_id` に指定する。

`wrangler.jsonc` の抜粋：

```jsonc
{
  "vpc_services": [
    {
      "binding": "EXTENDDB",
      "service_id": "<VPC_SERVICE_UUID>",
      "remote": true
    }
  ]
}
```

```typescript
const response = await env.EXTENDDB.fetch(
  "https://internal.extenddb.vps.example.com:18443/health"
);
```

VPC Serviceでは接続先ホスト・ポートはServiceの設定で決まり、URLのホスト名はHTTP HostとTLS SNIに使用される。上の例は通信確認であり、DynamoDB APIにはSigV4署名が必要。

### 7.2 VPC Network Bindingを使う場合

```jsonc
{
  "vpc_networks": [
    {
      "binding": "EXTENDDB_NETWORK",
      "tunnel_id": "<TUNNEL_UUID>",
      "remote": true
    }
  ]
}
```

```typescript
const response = await env.EXTENDDB_NETWORK.fetch(
  "https://internal.extenddb.vps.example.com:18443/health"
);
```

複数サービスへの動的な接続を必要とする場合に採用する。VPC Networkは対象Tunnelから到達可能な範囲が広くなるため、BindingとTunnelの権限を管理する。Tunnelへ直接BindingするためにConnectivity Directory Adminロールが必要。Workers VPCは公式資料上ベータであり、GA時の仕様・料金変更を確認する。

### 7.3 DynamoDB APIを呼び出す場合

AWS SDK for JavaScript v3等でExtendDB専用の認証情報を使用し、SigV4署名したリクエストをVPC Bindingの `fetch()` へ渡す。通常のグローバル `fetch()` に任せるとVPC経由にならない。SDKのカスタムrequest handler等による連携は実装・検証が必要。

- Workers SecretsにアクセスキーID・秘密アクセスキーを登録する。
- 署名対象のHost・ポート・パス・本文と送信内容を一致させる。
- 公開AccessのService Tokenはprivate経路では不要。
- Workerに管理者キーを渡さない。必要なテーブル・操作に限定する。

## 8. AWS CLI / Boto3からの接続

### 8.1 AWS CLI v2のプラグインで公開HTTPSに接続する

AWS CLIには `https://extenddb.vps.example.com` をDynamoDBの接続先として指定する。プラグインがSigV4署名後にAccessヘッダーを付与する。AWS CLIはCloudflareのEdge証明書を標準のCAバンドルで検証する。

AWS CLI v2のプラグイン機能は暫定サポート。動作を確認したバージョンを固定し、更新前にプラグインの読み込みと接続を再検証する。プラグインは `AWS_CONFIG_FILE` で指定するExtendDB専用設定から読み込む。 [AWS CLI v2のプラグイン設定](https://docs.aws.amazon.com/cli/latest/topic/config-vars.html#plugins)

#### 専用プラグインを配置する

たとえば管理端末の `~/.config/extenddb-aws/plugins/extenddb_access.py` に以下を置く。実際の公開ホスト名に合わせて `ACCESS_HOST` を変更する。プラグインはDynamoDBの送信直前イベントに登録し、HTTPS・接続先ホスト・ポートを検査してからヘッダーを追加する。

```python
import os
from urllib.parse import urlsplit

ACCESS_HOST = "extenddb.vps.example.com"


def add_access_headers(request, **kwargs):
    target = urlsplit(request.url)
    if target.scheme != "https" or target.netloc.lower() not in {
        ACCESS_HOST,
        f"{ACCESS_HOST}:443",
    }:
        raise RuntimeError("Unexpected ExtendDB endpoint")

    client_id = os.environ.get("CF_ACCESS_CLIENT_ID")
    client_secret = os.environ.get("CF_ACCESS_CLIENT_SECRET")
    if not client_id or not client_secret:
        raise RuntimeError("ExtendDB Access Service Token is missing")

    request.headers["CF-Access-Client-Id"] = client_id
    request.headers["CF-Access-Client-Secret"] = client_secret


def awscli_initialize(event_hooks):
    event_hooks.register("before-send.dynamodb", add_access_headers)
```

#### 専用設定で起動する

`~/.config/extenddb-aws/config` に次を設定する。`cli_legacy_plugin_path` はプラグインを置いたディレクトリの実際の絶対パスに置き換える。リージョンは作成したテーブル・ポリシーに合わせる。

```ini
[plugins]
cli_legacy_plugin_path = /absolute/path/to/extenddb-aws/plugins
extenddb_access = extenddb_access

[profile extenddb]
region = ap-northeast-1
output = json
services = extenddb-services

[services extenddb-services]
dynamodb =
  endpoint_url = https://extenddb.vps.example.com
```

`~/.config/extenddb-aws/credentials` にExtendDB用のSigV4資格情報を設定し、権限を `0600` にする。

```ini
[extenddb]
aws_access_key_id = <EXTENDDB_ACCESS_KEY_ID>
aws_secret_access_key = <EXTENDDB_SECRET_ACCESS_KEY>
```

セクション6.1で作ったCLI専用のService Tokenを、Secrets管理機能から `CF_ACCESS_CLIENT_ID` と `CF_ACCESS_CLIENT_SECRET` としてプロセスに渡す。認証ヘッダーが出力され得るため、有効なトークンを使った実行では `--debug` を使わない。

```bash
AWS_CONFIG_FILE="$HOME/.config/extenddb-aws/config" \
AWS_SHARED_CREDENTIALS_FILE="$HOME/.config/extenddb-aws/credentials" \
aws --profile extenddb dynamodb list-tables
```

正常な資格情報で `list-tables` が成功することを確認する。トークン未設定時はCLIが送信前にエラーになり、無効なトークンではCloudflareが拒否する。有効なトークンでも、SigV4資格情報が無効ならExtendDBが拒否する。別ホストを `--endpoint-url` で指定した場合は、プラグインが送信前にエラーにする。

### 8.2 公開URL + Access Service Token（外部Boto3）

Access Service Tokenの認証とExtendDBのSigV4認証は別物。Access用の2つのヘッダーをSigV4署名後に追加する。

```python
import os
import boto3

client = boto3.client(
    "dynamodb",
    endpoint_url="https://extenddb.vps.example.com",
    region_name="ap-northeast-1",
    aws_access_key_id=os.environ["EXTENDDB_ACCESS_KEY_ID"],
    aws_secret_access_key=os.environ["EXTENDDB_SECRET_ACCESS_KEY"],
)

def add_access_headers(request, **kwargs):
    request.headers["CF-Access-Client-Id"] = os.environ["CF_ACCESS_CLIENT_ID"]
    request.headers["CF-Access-Client-Secret"] = os.environ["CF_ACCESS_CLIENT_SECRET"]

client.meta.events.register("before-send.dynamodb.*", add_access_headers)
print(client.list_tables())
```

例では環境変数から取得しているが、実運用では利用環境のSecrets管理機能を用いる。デバッグログ等に認証ヘッダーを記録しない。公開URLではOrigin CAのCAバンドルは指定しない。

## 9. Quadletの配置と起動

セクション5で初期化した `data/` と登録済みのsecretを使用する。

Quadlet定義は `quadlet/extenddb-app.network`、`quadlet/extenddb-app.container`、`quadlet/extenddb-cloudflared.container` に置く。`PodmanArgs=--network-alias=…` はWorkers VPCの接続先と揃える。Ubuntu 24.04標準のPodman 4.9ではQuadletの `NetworkAlias=` が未対応のため、`PodmanArgs=` でPodmanに渡す。以下のサンプルでは `internal.extenddb.vps.example.com` を使う。

```fish
make deploy
make status
```

`make deploy` は永続データと3つのsecretの存在を確認し、Quadlet定義を配置してユーザーunitを再読み込みする。配置後は `extenddb-app.service` と `extenddb-cloudflared.service` を起動し、すでに稼働中なら再起動する。旧名で配備済みの環境では、旧サービスを停止して旧ファイルを配置先から外し、旧バックアップタイマーを無効化してから切り替える。

Quadletの自動起動は `[Install] WantedBy=default.target` とlingerで設定する。生成された一時的なsystemdサービスを通常のunitのように `enable` する必要はない。使用中のPodmanバージョンが各Quadletキーをサポートするか `man podman-systemd.unit` で確認する。

更新をロールバックする場合は対象サービスを停止し、以前のQuadlet定義を配置してdaemon-reloadした後、起動する。DBスキーマを変更した場合は互換性を確認し、必要に応じて更新前のバックアップから復元する。

### `quadlet/extenddb-app.network`

```ini
[Network]
NetworkName=extenddb-network
Driver=bridge
```

### `quadlet/extenddb-app.container`

```ini
[Unit]
Description=ExtendDB (SQLite)

[Container]
Image=ghcr.io/luciferous-container-images/extenddb-sqlite-release:1.1.0
ContainerName=extenddb
Network=extenddb-app.network
PodmanArgs=--network-alias=internal.extenddb.vps.example.com
Volume=/home/svc-extenddb/extenddb/data/config:/var/lib/extenddb
Volume=/home/svc-extenddb/extenddb/data/sqlite:/var/lib/extenddb-sqlite
Secret=extenddb_tls_cert,type=mount,target=/var/lib/extenddb/.extenddb/tls/cert.pem,uid=65532,gid=65532,mode=0444
Secret=extenddb_tls_key,type=mount,target=/var/lib/extenddb/.extenddb/tls/key.pem,uid=65532,gid=65532,mode=0400

[Service]
Restart=always
RestartSec=5s
TimeoutStartSec=180

[Install]
WantedBy=default.target
```

### `quadlet/extenddb-cloudflared.container`

```ini
[Unit]
Description=Cloudflare Tunnel for ExtendDB
After=extenddb-app.service
Wants=extenddb-app.service

[Container]
Image=docker.io/cloudflare/cloudflared:2026.11.2
ContainerName=extenddb-cloudflared
Network=extenddb-app.network
Secret=extenddb_tunnel_token,type=mount,target=tunnel_token,uid=65532,gid=65532,mode=0400
Exec=tunnel --no-autoupdate run --token-file /run/secrets/tunnel_token

[Service]
Restart=always
RestartSec=5s
TimeoutStartSec=180

[Install]
WantedBy=default.target
```

## 10. 日常運用・更新

```fish
make status
make logs
```

イメージ更新はGit上の `Image=` を検証済みタグに変更し、`make backup` でバックアップを取得してから `make deploy` を実行する。データベースのバージョン更新はマイグレーション要件を事前に確認する。タグを固定し、意図しない自動更新を避ける。

Tunnel Tokenとアクセスキーは定期更新する。Tunnel TokenのPodman secretを更新したら、`make restart` でコンテナを再作成して反映を確認する。Tunnel TokenとAccess Service Tokenは異なる資格情報として管理する。

### 10.1 Quadlet構成の定期バックアップ

`svc-extenddb` のsystemdユーザータイマーで、ホスト時刻の毎日03:00に実行する。1回の実行で `extenddb.sqlite` と `extenddb.toml` を同じ世代ディレクトリに保存する。SQLite CLIの `.backup` を使用するため、ExtendDBは稼働したままでよい。Podman secretの証明書・秘密鍵・Tunnel Tokenは対象外とし、別環境での復元時はセクション5.1の手順で用意する。

VPSでバックアップを読む管理ユーザー（例 `ubuntu`）としてリポジトリルートで実行する。既存環境でも同じ手順で更新できる。`make` 自体には `sudo` を付けない。

```fish
sudo apt update
sudo apt install -y sqlite3 acl
make backup-enable
```

`make backup-enable` は実行ユーザーのUIDをユーザーunitの `@READER_UID@` に埋め込み、バックアップスクリプトとunitを配置する。初回バックアップに成功したらタイマーを有効化する。SQLiteとTOMLの取得には `podman unshare` を使い、読み取り用ACLはホスト側の `svc-extenddb` が設定する。

管理ユーザーには親ディレクトリの通過、`backups/` と各世代の一覧表示・通過、両ファイルの読み取りを許可する。既存世代と今後の手動・定期バックアップが対象となる。稼働中の `data/sqlite/` と `data/config/` の権限は変更しない。次のコマンドで `sudo` なしで確認できる。

```fish
ls -lhR /home/svc-extenddb/extenddb/data/backups/
```

`make prepare` を再実行すると親ディレクトリの権限が再設定されるため、同じ管理ユーザーで `make backup-enable` を再実行する。別ユーザーでの再設定やタイマーの停止では、既存のACLは削除されない。

定期実行を停止するには `make backup-disable` を使う。タイマーを停止・無効化した後も、実行中のバックアップは完了まで続き、`make backup` で手動実行できる。

両ファイルの取得が成功した世代をVPS外に暗号化して保管し、定期的に復元試験を行う。

#### `backup/backup.sh`

```sh
#!/bin/sh
set -eu
umask 077

reader=${1:?Missing backup reader UID}
data=/home/svc-extenddb/extenddb/data
backups=$data/backups
mkdir -p "$backups"

grant_read() {
    for file in "$1/extenddb.sqlite" "$1/extenddb.toml"; do
        if [ ! -f "$file" ] || [ -L "$file" ]; then
            echo "Invalid backup file: $file" >&2
            exit 1
        fi
    done
    setfacl -m "u:$reader:r--" "$1/extenddb.sqlite" "$1/extenddb.toml"
    setfacl -m "u:$reader:r-x" "$1"
}

if [ "${2:-}" = --grant-existing ]; then
    setfacl -m "u:$reader:r-x" "$backups"
    for generation in "$backups"/????????T??????Z-??????; do
        [ -d "$generation" ] && [ ! -L "$generation" ] || continue
        grant_read "$generation"
    done
    exit 0
fi

stage=$(mktemp -d "$backups/.backup-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
trap 'rm -rf -- "$stage"' EXIT

/usr/bin/podman unshare /usr/bin/sqlite3 -batch -bail -readonly -cmd '.timeout 5000' \
    "$data/sqlite/extenddb.sqlite" ".backup '$stage/extenddb.sqlite'"
/usr/bin/podman unshare cp -- "$data/config/extenddb.toml" "$stage/extenddb.toml"
grant_read "$stage"
mv -T -- "$stage" "$backups/${stage##*/.backup-}"
trap - EXIT
```

#### `quadlet/extenddb-backup.service`

```ini
[Unit]
Description=Back up ExtendDB SQLite and configuration

[Service]
Type=oneshot
ExecStart=/bin/sh /home/svc-extenddb/extenddb/backup.sh @READER_UID@
```

#### `quadlet/extenddb-backup.timer`

```ini
[Unit]
Description=Run the ExtendDB backup daily

[Timer]
OnCalendar=*-*-* 03:00:00
Persistent=true

[Install]
WantedBy=timers.target
```

### 10.2 Origin CA証明書の更新

セクション4の手順で、Workers VPC用と公開HTTPS用のホスト名をSANに含む新しいECC証明書と秘密鍵を発行する。VPSに `openssl` を用意し、管理ユーザーから新しいPEMの絶対パスを渡す。接続確認が終わるまで、従来のPEMも安全に保管する。

```fish
make rotate-tls \
    TLS_CERT=/absolute/path/to/new-cert.pem \
    TLS_KEY=/absolute/path/to/new-key.pem
```

`make rotate-tls` は証明書が期限切れでないことと秘密鍵が一致することを確認し、同名のPodman secretを両方更新して `extenddb-app.service` だけを再起動する。更新または再起動コマンドが失敗した場合は、権限を制限した一時ディレクトリに控えた旧secretへの復帰を試みる。VPSのPodmanで `secret inspect --showsecret` と `secret create --replace` が利用できることが前提。 [Podman secret inspect](https://docs.podman.io/en/latest/markdown/podman-secret-inspect.1.html) · [Podman secret create](https://docs.podman.io/en/latest/markdown/podman-secret-create.1.html)

再起動後にWorkers VPC経由の疎通と、公開HTTPS経由の `aws --profile extenddb dynamodb list-tables` を確認する。接続確認で問題が見つかった場合は、まだ有効な旧証明書と旧秘密鍵を同じコマンドに渡して戻す。公開HTTPSのエッジ証明書はCloudflare Advanced Certificate Managerの自動更新を使用する。

## 11. 完了判定チェックリスト

- [ ] `svc-extenddb` でRootless Podmanが動作し、subuid/subgid範囲が他ユーザーと重複しない。
- [ ] 3つのsecretが `file` ドライバーで登録され、各サービスが必要なファイルを読める。
- [ ] QuadletでExtendDBとcloudflaredを初回起動でき、両コンテナが正常状態になる。
- [ ] ExtendDBがコンテナネットワーク内で18443を待ち受け、ホストへポート公開されていない。
- [ ] cloudflaredのネットワーク名前解決とOrigin CAによるTLS完全検証が成功する。
- [ ] Workers VPCのHTTPS接続とSigV4署名付きDynamoDB API呼び出しが成功する。
- [ ] プラグイン付きAWS CLIから公開HTTPSの `list-tables` が成功する。トークン未設定または別の宛先では送信前に失敗し、無効なトークンはCloudflareで拒否される。
- [ ] 外部Boto3を使う場合、専用Service TokenとSigV4で接続できる。
- [ ] 有効なService Tokenでも、不正なSigV4や権限外の操作はExtendDBで拒否される。
- [ ] Conditional Putなど実際に使用するAPIをSQLiteバックエンドで検証する。
- [ ] ExtendDBサービスの再起動後にテーブルとデータが保持される。
- [ ] VPS再起動後、SSHログインなしでQuadletが正常起動する。
- [ ] 管理ユーザーが `sudo` なしで既存世代と新規世代の両ファイルをコピーでき、元のファイルと世代ディレクトリには書き込めない。
- [ ] 定期ジョブで同じ世代にSQLiteと `extenddb.toml` が保存され、その世代から別環境へ復元できる。
- [ ] 証明書やTokenの更新とコンテナ再作成が問題なく実施できる。

## 12. 未確定事項・設計上の制約

- Tunnel UUIDとVPC Service IDは未指定。
- WorkersはVPC Serviceを第一候補とする。AWS CLI v2の採用バージョンは、プラグインの動作と接続を確認してから固定する。
- 同一Tunnelの共用は、全コネクタの名前解決・到達性が揃う場合に限る。
- Ubuntu標準Podmanのバージョン差、Origin CA使用時のhealthcheck、VPC/SDK連携、公開HTTPS経由のAWS CLIプラグイン・Access Service Token認証・SigV4通信は実機未検証。
- SQLiteは単一VPSの障害で停止する。高可用性・自動フェイルオーバーは本設計の対象外。
- Cloudflare Workers VPCはベータのため、提供条件・料金の確定後に運用コストを再確認する。

## 13. Makefileの案と解説

VPSの管理ユーザーが、リポジトリルートから `make` でExtendDBとcloudflaredをセットアップ・運用する。管理ユーザーは証明書などの元ファイルを用意する。初回に生成される `extenddb.toml` は、初期化と稼働で同じsecretマウント先を使うため、そのまま使用できる。Makefileは、実行ユーザーの切り替え、必要なファイルの配置、サービスの起動や確認を受け持つ。

リポジトリには配布元のQuadlet定義とバックアップファイルを置く。稼働中の設定とSQLiteはVPS上の `/home/svc-extenddb/extenddb/data/` に置き、証明書・秘密鍵・Tunnel Tokenは `svc-extenddb` のPodman secretストアに登録する。以降のサービス管理はQuadletとsystemdが行う。

### 13.1 新規VPSでの実行順序

1. `make create-user` を実行し、セクション3に沿って割り当てを確認する。次に `make prepare` を実行する。`svc-extenddb` に対してlingerを有効にし、ログインなしでユーザーサービスを動かせるようにする。続いて `data/config/` と `data/sqlite/` を作り、コンテナ内のUID/GID 65532が書き込める所有権にする。
2. `make secrets` に、管理ユーザーが読める証明書・秘密鍵・Tunnel Tokenの絶対パスを指定する。Makefileは3ファイルを事前に検査し、まだないsecretだけを `file` ドライバーで登録する。引数に渡すのはファイルのパスで、内容は標準入力からPodmanに渡す。

   ```fish
   make secrets \
       TLS_CERT=/absolute/path/to/cert.pem \
       TLS_KEY=/absolute/path/to/key.pem \
       TUNNEL_TOKEN_FILE=/absolute/path/to/tunnel_token
   ```

3. `make init` を一度実行する。Quadlet定義と同じExtendDBイメージを一時コンテナで実行し、`data/config/extenddb.toml` と `data/sqlite/extenddb.sqlite` を生成する。どちらかがすでに存在する場合は初期化を中止する。表示された管理者情報を保存する。TLSとSQLiteの参照先はセクション5.2のとおり初期化時に決まる。
4. `make deploy` を実行する。TOML、SQLite、3つのsecretの存在を確認してから、`quadlet/` のコンテナ定義とネットワーク定義を `/etc/containers/systemd/users/<UID>/` に配置する。systemdに定義を再読み込みさせ、ExtendDBとcloudflaredを起動する。同じコマンドを再デプロイ時に使うと、稼働中の両サービスが再起動する。
5. `make backup-enable` を実行する。バックアップスクリプトとユーザーunitをVPSに配置し、SQLiteとTOMLを同じ世代に保存するジョブを一度実行する。初回ジョブに成功したら定期タイマーを有効にする。

各ステップでエラーが出た場合は、その原因を解消してから次へ進む。`make help` はコマンド一覧を表示し、`make status` と `make logs` は起動状態やログを確認する。`make backup` は定期タイマーと同じジョブをその場で実行し、`make stop` は両サービスを停止し、`make restart` は配置済みのQuadlet定義を `daemon-reload` で再読み込みし、両サービスを再起動する。リポジトリで変更した定義をVPSの配置先へ反映するときは `make deploy` を使う。バックアップタイマーはサービスの停止中も有効。

### 13.2 Makefile全文

以下はリポジトリルートの [Makefile](Makefile) の全文。冒頭の変数に実行ユーザーと配置先をまとめ、`podman` と `systemctl` の変数経由で各ターゲットが `svc-extenddb` の環境を使う。レシピ内でシェルに渡すドル記号は、Makefileでは `$$` と書く。

すでに配置済みのTOMLがTLS証明書と秘密鍵を `/run/secrets/` から参照している場合は、`make deploy` の前に `make edit-config` で参照先を5.2節のパスに更新する。既存のSQLiteはそのまま使う。

```makefile
.DEFAULT_GOAL := help

service_user := svc-extenddb
service_home := /home/$(service_user)
base := $(service_home)/extenddb
backup_reader := $(shell id -u)
service_uid = $$(id -u $(service_user))
quadlet_dir = /etc/containers/systemd/users/$(service_uid)
user_unit_dir := $(service_home)/.config/systemd/user

podman = sudo -H -u $(service_user) /bin/sh -c 'cd "$$1" && shift && exec "$$@"' sh \
  "$(service_home)" env XDG_RUNTIME_DIR=/run/user/$(service_uid) podman
systemctl = sudo systemctl --user --machine=$(service_user)@.host
extenddb_image = $(shell sed -n 's/^Image=//p' quadlet/extenddb-app.container)
services := extenddb-app.service extenddb-cloudflared.service

ORIGIN_CA_FILE ?= origin-ca-ecc.pem
export TLS_CERT TLS_KEY TUNNEL_TOKEN_FILE ORIGIN_CA_FILE

.PHONY: help create-user prepare download-origin-ca secrets init edit-config deploy status stop restart logs rotate-tls backup-enable backup-disable backup

help:
	@printf '%s\n' \
	  'make create-user    Create the service user if it does not exist' \
	  'make prepare        Enable linger and prepare data directories' \
	  'make download-origin-ca  Download and install the Cloudflare Origin ECC root CA' \
	  'make secrets        Register missing Podman secrets from TLS_CERT, TLS_KEY, TUNNEL_TOKEN_FILE' \
	  'make init           Initialize a new SQLite deployment' \
	  'make edit-config    Edit the generated ExtendDB config' \
	  'make deploy         Install Quadlet units and start or restart services' \
	  'make status         Check service and container status' \
	  'make stop           Stop both services' \
	  'make restart        Reload installed Quadlet definitions and restart both services' \
	  'make logs           Show recent logs from both containers' \
	  'make rotate-tls     Replace the Origin CA pair from TLS_CERT and TLS_KEY, then restart ExtendDB' \
	  'make backup-enable  Install the backup job, run it once, and enable its timer' \
	  'make backup-disable Stop and disable the backup timer' \
	  'make backup         Run the installed backup job now'

create-user:
	@if ! getent passwd $(service_user) >/dev/null; then \
	  sudo useradd --create-home --home-dir $(service_home) \
	    --user-group --shell /usr/sbin/nologin $(service_user); \
	fi
	id $(service_user)

prepare:
	sudo loginctl enable-linger $(service_user)
	sudo systemctl start user@$(service_uid).service
	sudo install -d -o $(service_user) -g $(service_user) -m 0700 $(base) $(base)/data
	$(podman) unshare mkdir -p -m 0700 $(base)/data/config $(base)/data/sqlite
	$(podman) unshare chown 65532:65532 $(base)/data/config $(base)/data/sqlite

download-origin-ca:
	@set -eu; \
	test -n "$$ORIGIN_CA_FILE"; \
	test ! -d "$$ORIGIN_CA_FILE"; \
	temp=$$(mktemp -- "$$ORIGIN_CA_FILE.XXXXXX"); \
	trap 'rm -f -- "$$temp"' EXIT; \
	curl --fail --silent --show-error --location --proto '=https' \
	  --output "$$temp" https://developers.cloudflare.com/ssl/static/origin_ca_ecc_root.pem; \
	openssl x509 -in "$$temp" -noout; \
	mv -- "$$temp" "$$ORIGIN_CA_FILE"; \
	sudo install -o root -g root -m 0644 -- "$$ORIGIN_CA_FILE" "$(base)/data/config/origin-ca-ecc.pem"; \
	printf 'Installed Cloudflare Origin ECC root CA at %s\n' "$(base)/data/config/origin-ca-ecc.pem"

# Podman 4.9 requires a pipe when reading secret data from stdin.
secrets rotate-tls: SHELL := /bin/bash

secrets:
	@set -euo pipefail; \
	for file in "$$TLS_CERT" "$$TLS_KEY" "$$TUNNEL_TOKEN_FILE"; do \
	  case "$$file" in /*) ;; *) printf '%s\n' 'Set TLS_CERT, TLS_KEY and TUNNEL_TOKEN_FILE to absolute paths.' >&2; exit 1;; esac; \
	  test -f "$$file" && test -r "$$file" && test -s "$$file" || { printf 'Unreadable or empty secret file: %s\n' "$$file" >&2; exit 1; }; \
	done; \
	set -- extenddb_tls_cert "$$TLS_CERT" extenddb_tls_key "$$TLS_KEY" extenddb_tunnel_token "$$TUNNEL_TOKEN_FILE"; \
	while [ "$$#" -gt 0 ]; do \
	  if ! $(podman) secret inspect "$$1" >/dev/null 2>&1; then \
	    cat -- "$$2" | $(podman) secret create --driver=file "$$1" -; \
	  fi; \
	  shift 2; \
	done
	$(podman) secret ls

init: quadlet/extenddb-app.container
	@sudo test ! -e $(base)/data/config/extenddb.toml -a ! -e $(base)/data/sqlite/extenddb.sqlite || { printf '%s\n' 'Existing config or database found. Initialization stopped.' >&2; exit 1; }
	$(podman) run --rm --network=none \
	  -v $(base)/data/config:/var/lib/extenddb \
	  -v $(base)/data/sqlite:/var/lib/extenddb-sqlite \
	  --secret extenddb_tls_cert,type=mount,target=/var/lib/extenddb/.extenddb/tls/cert.pem,uid=65532,gid=65532,mode=0444 \
	  --secret extenddb_tls_key,type=mount,target=/var/lib/extenddb/.extenddb/tls/key.pem,uid=65532,gid=65532,mode=0400 \
	  $(extenddb_image) init --backend sqlite --bind-addr 0.0.0.0 \
	  --sqlite-path /var/lib/extenddb-sqlite/extenddb.sqlite
	sudo sed -i '/^\[server\]$$/,/^\[/s/^# region = "us-east-1"/region = "ap-northeast-1"/' \
	  $(base)/data/config/extenddb.toml
	@sudo grep -q '^region = "ap-northeast-1"' $(base)/data/config/extenddb.toml

edit-config:
	sudoedit $(base)/data/config/extenddb.toml

deploy: quadlet/extenddb-app.network quadlet/extenddb-app.container quadlet/extenddb-cloudflared.container
	sudo test -s $(base)/data/config/extenddb.toml -a -s $(base)/data/sqlite/extenddb.sqlite
	$(podman) secret inspect extenddb_tls_cert extenddb_tls_key extenddb_tunnel_token >/dev/null
	sudo install -d -o root -g root -m 0755 $(quadlet_dir)
	sudo install -C -o root -g root -m 0644 \
	  quadlet/extenddb-app.network quadlet/extenddb-app.container quadlet/extenddb-cloudflared.container $(quadlet_dir)/
	$(systemctl) daemon-reload
	$(systemctl) restart $(services)
	$(systemctl) --no-pager status $(services)

status:
	$(systemctl) --no-pager status $(services)
	$(podman) ps

stop:
	$(systemctl) stop $(services)

restart:
	$(systemctl) daemon-reload
	$(systemctl) restart $(services)

logs:
	$(podman) logs --tail 100 extenddb
	$(podman) logs --tail 100 extenddb-cloudflared

rotate-tls:
	@set -euo pipefail; \
	for file in "$$TLS_CERT" "$$TLS_KEY"; do \
	  case "$$file" in /*) ;; *) printf '%s\n' 'Set TLS_CERT and TLS_KEY to absolute paths.' >&2; exit 1;; esac; \
	  test -f "$$file" && test -r "$$file" && test -s "$$file" || { printf 'Unreadable or empty TLS file: %s\n' "$$file" >&2; exit 1; }; \
	done; \
	umask 077; \
	work=$$(mktemp -d); \
	trap 'rm -f -- "$$work/cert.pem" "$$work/key.pem"; rmdir -- "$$work"' EXIT; \
	openssl x509 -in "$$TLS_CERT" -checkend 0 -noout; \
	cert_public=$$(openssl x509 -in "$$TLS_CERT" -pubkey -noout); \
	key_public=$$(openssl pkey -in "$$TLS_KEY" -passin pass: -pubout); \
	test "$$cert_public" = "$$key_public" || { printf '%s\n' 'TLS certificate and private key do not match.' >&2; exit 1; }; \
	$(podman) secret inspect --showsecret --format '{{.SecretData}}' extenddb_tls_cert > "$$work/cert.pem"; \
	$(podman) secret inspect --showsecret --format '{{.SecretData}}' extenddb_tls_key > "$$work/key.pem"; \
	openssl x509 -in "$$work/cert.pem" -noout; \
	openssl pkey -in "$$work/key.pem" -passin pass: -noout; \
	restart_attempted=no; \
	if cat -- "$$TLS_CERT" | $(podman) secret create --replace --driver=file extenddb_tls_cert - >/dev/null \
	    && cat -- "$$TLS_KEY" | $(podman) secret create --replace --driver=file extenddb_tls_key - >/dev/null; then \
	  restart_attempted=yes; \
	  if $(systemctl) restart extenddb-app.service; then exit 0; fi; \
	fi; \
	printf '%s\n' 'TLS rotation failed. Restoring the previous secrets.' >&2; \
	restored=yes; \
	cat -- "$$work/cert.pem" | $(podman) secret create --replace --driver=file extenddb_tls_cert - >/dev/null || restored=no; \
	cat -- "$$work/key.pem" | $(podman) secret create --replace --driver=file extenddb_tls_key - >/dev/null || restored=no; \
	if [ "$$restored" = yes ] && [ "$$restart_attempted" = yes ]; then \
	  $(systemctl) restart extenddb-app.service || restored=no; \
	fi; \
	if [ "$$restored" = no ]; then printf '%s\n' 'Automatic rollback failed. Restore both secrets from the previous PEM files.' >&2; fi; \
	exit 1

backup-enable: backup/backup.sh quadlet/extenddb-backup.service quadlet/extenddb-backup.timer
	@test -x /usr/bin/sqlite3 && test -x /usr/bin/setfacl || { echo 'Run: sudo apt install sqlite3 acl' >&2; exit 1; }
	@test "$(backup_reader)" -gt 0 || { echo 'Run make backup-enable without sudo' >&2; exit 1; }
	sudo -H -u $(service_user) setfacl -m u:$(backup_reader):--x $(service_home) $(base) $(base)/data
	sudo -H -u $(service_user) /bin/sh -s -- $(backup_reader) --grant-existing < backup/backup.sh
	sudo install -o root -g root -m 0644 backup/backup.sh $(base)/backup.sh
	sudo -H -u $(service_user) mkdir -p $(user_unit_dir)
	sed 's/@READER_UID@/$(backup_reader)/g' quadlet/extenddb-backup.service | sudo -H -u $(service_user) tee $(user_unit_dir)/extenddb-backup.service >/dev/null
	sudo -H -u $(service_user) tee $(user_unit_dir)/extenddb-backup.timer < quadlet/extenddb-backup.timer >/dev/null
	$(systemctl) daemon-reload
	$(systemctl) start extenddb-backup.service
	$(systemctl) enable --now extenddb-backup.timer
	$(systemctl) list-timers extenddb-backup.timer

backup-disable:
	$(systemctl) disable --now extenddb-backup.timer

backup:
	$(systemctl) start extenddb-backup.service
```

## 14. 参考資料

### ExtendDB

- [extenddb-sqlite-release — GitHub](https://github.com/luciferous-container-images/extenddb-sqlite-release)
- [extenddb-sqlite-release — Dockerfile](https://github.com/luciferous-container-images/extenddb-sqlite-release/blob/master/Dockerfile)
- [ExtendDB v1.1.0 — README](https://github.com/ExtendDB/extenddb/blob/v1.1.0/README.md)
- [ExtendDB v1.1.0 — Getting Started](https://github.com/ExtendDB/extenddb/blob/v1.1.0/docs/getting-started.md)

### Cloudflare

- [Cloudflare Origin CA](https://developers.cloudflare.com/ssl/origin-configuration/origin-ca/)
- [Origin CA certificate support for Workers VPC — 2026-02-13](https://developers.cloudflare.com/changelog/post/2026-02-13-origin-ca-certificate-support/)
- [Custom CA and client certificates (mTLS) for Workers VPC — 2026-11-18](https://developers.cloudflare.com/changelog/post/2026-11-18-custom-ca-mtls/)
- [Workers VPC — VPC Services](https://developers.cloudflare.com/workers-vpc/configuration/vpc-services/)
- [Workers VPC — VPC Networks](https://developers.cloudflare.com/workers-vpc/configuration/vpc-networks/)
- [Workers VPC — Troubleshoot and debug](https://developers.cloudflare.com/workers-vpc/reference/troubleshooting/)
- [Cloudflare Tunnel — Routing](https://developers.cloudflare.com/tunnel/concepts/routing/)
- [cloudflared — Access command source (Service Token environment variables)](https://github.com/cloudflare/cloudflared/blob/master/cmd/cloudflared/access/cmd.go)
- [Cloudflare Tunnel — Tunnel run parameters](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/configure-tunnels/run-parameters/)
- [Cloudflare Tunnel — Configuration](https://developers.cloudflare.com/tunnel/configuration/)
- [Cloudflare Tunnel — Troubleshoot HTTPS origins](https://developers.cloudflare.com/tunnel/troubleshooting/https-origins/)
- [Cloudflare Access — Service tokens](https://developers.cloudflare.com/cloudflare-one/access-controls/service-credentials/service-tokens/)
- [cloudflared — Dockerfile](https://github.com/cloudflare/cloudflared/blob/master/Dockerfile)
- [cloudflared — Cloudflare CA implementation](https://github.com/cloudflare/cloudflared/blob/master/tlsconfig/cloudflare_ca.go)

### Podman

- [podman-systemd.unit — Quadlet](https://docs.podman.io/en/stable/markdown/podman-systemd.unit.5.html)
- [podman-secret-create](https://docs.podman.io/en/latest/markdown/podman-secret-create.1.html)
- [podman-create — Secret options](https://docs.podman.io/en/latest/markdown/podman-create.1.html)

### AWS / Boto3

- [AWS CLI — Configuration and credential file settings](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-files.html)
- [AWS CLI — Using endpoints](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-endpoints.html)
- [Boto3 — Configuration](https://docs.aws.amazon.com/boto3/latest/guide/configuration.html)
- [Boto3 — Extensibility guide](https://docs.aws.amazon.com/boto3/latest/guide/events.html)
- [Boto3 — Session reference](https://docs.aws.amazon.com/boto3/latest/reference/core/session.html)
