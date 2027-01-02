# Lepinoid Infra

[turtton/infra](https://github.com/turtton/infra) クラスタ上の `lepinoid` テナント用 Kubernetes マニフェストリポジトリ。

Flux CD がこのリポジトリを監視し、`lepinoid` namespace にリソースを自動デプロイする。

## Components

| コンポーネント | 概要 |
|---------------|------|
| **CouchDB** | Obsidian LiveSync バックエンド。ユーザー自動セットアップ用サイドカー付き |
| **[LiveSync Bridge](livesync-bridge/README.md)** | CouchDB と Git リポジトリ間の vault 同期ブリッジ。Obsidian からの Git 操作・復旧手順 |
| **Cloudflared** | Cloudflare Tunnel による外部アクセス（token ベース） |
| **Grafana** | Prometheus 接続のモニタリングダッシュボード。Cloudflare Access 認証 |
| **Dev server (lepinoid)** | Velocity + Minestom runtime pool の dev サーバーとワールド配布（下記） |
| **[dsh-agent](#dsh-agent-lepinoid-dev-agent)** | dev の調整作業を LLM エージェントと共同で行うための DeepSeek Harness（`dsh`）の専用 Pod。公開せず `kubectl port-forward` で使う（PoC） |
| **[neuralwatt-exporter](#neuralwatt-exporter)** | Neuralwatt（dsh-agent のモデル提供元）の残高・当月の使用量・キーの上限を Prometheus の指標にする exporter と、Grafana のダッシュボード「Neuralwatt」。scrape・アラートは turtton/infra 側 |
| **[Build server](build-server/README.md)** | PaperMC のビルドサーバー。LepinoidTools は [plugin-updater](updater/README.md) が更新する |

## Secret Management

Secret は [SOPS](https://github.com/getsops/sops) + [Age](https://github.com/FiloSottile/age) で暗号化管理する。

```bash
# 暗号化（新規作成・プレーンテキスト編集後）
sops --encrypt --in-place path/to/secret.sops.yaml

# 復号して編集（保存時に自動再暗号化）
sops path/to/secret.sops.yaml
```

`*.sops.yaml` ファイルの `data` / `stringData` フィールドのみが暗号化対象。

## Deploy

1. マニフェストを編集・commit・push
2. Flux CD が自動で reconcile し、`lepinoid` namespace にデプロイ

## CI

| Workflow | 実行タイミング | 内容 |
|----------|----------------|------|
| `static-checks.yml` | すべての PR と main への push | マニフェストと workflow の静的チェック（下記） |
| `shell-tests.yml` | `ci/**`・`lepinoid/*.sh` の変更 | `ci/lib/*_test.sh` と shell の構文チェック |
| `plugin-updater-tests.yml` | `updater/**` の変更 | plugin-updater の `go test` / `go vet` |
| `neuralwatt-exporter-tests.yml` | `exporters/neuralwatt/**`・ダッシュボードの変更 | neuralwatt-exporter の `gofmt` / `go test -race` / `go vet`、イメージのビルドと起動確認（push しない） |
| `neuralwatt-exporter-image.yml` | タグ `neuralwatt-exporter-*`・手動実行 | テストの後、`ghcr.io/lepinoid/neuralwatt-exporter:<yy.mm.dd>-<sha5>` を公開して digest を出す（[手順](#neuralwatt-exporter)） |
| `terraform-check.yml` | Terraform・関連 workflow の変更 PR | Secret を使わない `tofu fmt` / `tofu validate` |
| `terraform-apply.yml` | `turtton` が `main` から手動実行 | plan の件数確認後、保存した plan を apply して暗号化 state を更新 |

OpenTofu の本番変更は PR をマージ後、Actions の **OpenTofu Apply** で `main` の
`mode=plan` を実行し、結果を確認してから `mode=apply` を実行する。
PR コメントの `/tf-apply` は使用しない。属性値を含む詳細 plan が必要な場合はローカルで確認する。

`static-checks.yml` はパスで絞らずに動くため、branch protection の必須チェックにできる。

### Static checks / Manifests (`ci/check-manifests.sh`)

1. `kustomize build .` が通り、出力と手動適用のマニフェスト（`kustomization.yaml` に含めないもの）が kubeconform の strict 検証に通る。対象の Kubernetes の版と、検証しない CRD（HelmRelease・HelmRepository・CiliumNetworkPolicy）は `ci/lib/manifest-checks.sh` で指定する
2. Pod を作る全コンテナ（initContainers を含む）に `requests` / `limits` の `cpu` と `memory` がある
3. `ghcr.io/lepinoid/plugin-updater`・`dsh-agent`・`neuralwatt-exporter`（`MANIFEST_DIGEST_REQUIRED_IMAGES`）が `<tag>@sha256:<digest>` で固定され、digest で固定した同じ image が同じトップレベルディレクトリ内で同じ参照になっている
4. `*.sops.yaml` が SOPS で暗号化済み（age の受信者と MAC があり、`data` / `stringData` の値がすべて `ENC[...]`）で、それ以外のファイルに値を持つ Secret がない
5. プレースホルダ digest（0 を 64 個。イメージの公開前に雛形を置くときの印）が、`kustomization.yaml` から参照されるマニフェストに入っていない（`kustomization.yaml` に含めないマニフェストでは許す）

### Static checks / GitHub Actions workflows

- [pinact](https://github.com/suzuki-shunsuke/pinact): `pinact run --check --verify` で、action が commit SHA で固定され、併記した版のコメントがその SHA と一致することを確認する。固定やコメントの付与は `pinact run` で行う
- [zizmor](https://github.com/zizmorcore/zizmor): workflow のセキュリティ監査（template injection、過剰な権限、認証情報の残留など）。抑制する場合は該当行に `# zizmor: ignore[<audit>]` と理由を書く

### ローカルでの実行

Nix の devShell に必要なツールが入っている。CI で使う版と sha256 は `ci/install-tools.sh` で固定しており、devShell の版とは異なることがある。

```bash
ci/check-manifests.sh                                    # Manifests
bash ci/lib/manifest-checks_test.sh                      # チェック自体のテスト
ci/check-neuralwatt-exporter.sh                          # neuralwatt-exporter の gofmt・テスト・vet（docker が要る）
GITHUB_TOKEN=$(gh auth token) pinact run --check --verify
GH_TOKEN=$(gh auth token) zizmor .
```

kubeconform は Kubernetes のスキーマを GitHub から取得するため、ネットワークが必要。

## Dev server (lepinoid-dev)

`lepinoid` Service の Tailscale hostname `lepinoid-dev` を入口に、Online 認証の Velocity が Minestom runtime の pool へ振り分ける。runtime は 1 台以上、最大 3 台で、各台の定員は 8 人・描画距離は 8 chunk。この値は小人数向け dev 設定であり、24 人での性能保証を示すものではない。

`lepinoid/runtime-version.yaml` に採用した runtime image の版を記録し、`lepinoid/deployment.yaml` の本体・認証情報選択 initContainer と `lepinoid/velocity.yaml` の proxy image を同じ版に揃える。runtime 更新は StatefulSet の RollingUpdate で反映するため、更新対象の接続中プレイヤーは再接続が必要になる場合がある。自動増減の replicas は Velocity が管理する。新しい版の Pod が Ready にならず入れ替えが止まった場合は、[入れ替えが停滞したとき](#入れ替えが停滞したとき)を参照する。

app の main で両 image の公開が完了すると `runtime-image-update` が届く。`update-lepinoid.yml` は公開済みの組を確認し、`world-bundle.yml` に渡す。world の準備が完了した後で、image・world・fingerprintを一つの commit で切り替える。手動更新は `update-lepinoid.yml` の `source_sha` に公開済み app commit の完全な SHA を指定する。

DB は `lepinoid-runtime-db` Service 経由の PostgreSQL 16 を使い、新規 PVC `lepinoid-runtime-db-data` に runtime が schema を作成する。Fabric の旧 DB を移行する手順はない。runtime 各台の看板・採取地点などの変更は `world-edits-lepinoid-runtime-pool-<ordinal>` PVC に保存され、Pod 再作成後も保持する。共通ワールドに反映したい編集は Worlds 側へ取り込んでから bundle を更新する。

転送・forwarding・制作 seed・各台の NATS 認証情報は `lepinoid/runtime-secrets.sops.yaml`、参加 UUID の認証は既存の `lepinoid/auth-secret.sops.yaml` と `Lepinoid/OperatorInfo` の `operators.yml` で管理する。制作 seed は DB と組で保持する。

runtime は `LEPINOID_RESOURCE_PACK_BASE_URL=https://pack-dev.lepinoid.net`（ファイル名・query なし）を指定し、内蔵する必須 pack の 3 role（COMMON・PHASE3・SKIN）を `/packs/v1/<pod>/<incarnation>/<releaseId>/<role>/<sha256>.zip` で配信する。参加する人は、この必須 pack を拒否すると dev に参加できない。pod を作り直す世代交代でも URL が一意になるため、Cloudflare の旧版キャッシュ対策に版 query は要らない。配信は `lepinoid-resourcepack:8082` の Service を `pack-dev.lepinoid.net`（Cloudflare Tunnel）の入口とし、各 runtime 同士は `LEPINOID_RESOURCE_PACK_PEER_DOMAIN`（`lepinoid-runtime-pool`）の headless Service 経由で互いの 8082 から取得する。image・world の更新処理（`ci/lib/world-desired-state.sh`）は base URL を書き換えない。旧 `LEPINOID_RESOURCE_PACK_URL`（`/resourcepack.zip?runtime=<SHA7>` の任意 pack）は使わない。この runtime は旧 env と `LEPINOID_RESOURCE_PACK_BASE_URL` の併記を起動時に拒否するため、手動で戻すときは必ず片方だけにする。移行前の構成（旧 `LEPINOID_RESOURCE_PACK_URL` の任意 pack）へ戻すときは、I2 の PR を revert し、そのうえで `LEPINOID_RESOURCE_PACK_URL` の `?runtime=` を、そのとき `lepinoid/deployment.yaml` の runtime image に書かれている版（SHA7）に合わせる。revert は旧 env を戻して `LEPINOID_RESOURCE_PACK_BASE_URL` を消す（併記すると起動しない）。image・world の更新を挟んだ後の revert では、戻した行の `?runtime=` が古い版のままになるため、この調整を省かない。旧 `/resourcepack.zip` の HTTP route は runtime 側の撤去までは残り、新設定では参照されない。

### 設定 DB (lepinoid_config)

runtime の設定 revision ストア（weapon-tuning 画面の「確定」などが使う設定 DB）を dev で有効にしている。構成は次のとおり。

- database: 同じ `lepinoid-runtime-db` に、プレイヤー情報とは別の database `lepinoid_config` を置く。Deployment のサイドカー `create-config-db`（`postgres:16`）が、Pod 起動のたびに存在を確認して、なければ作る（冪等）。作成後は終了せず待機するので、再起動を繰り返さない。PVC は初期化済みで `initdb.d` が再実行されないため、サイドカーにしている。テーブルは runtime が dev プロファイルの起動時に作る（`Schema`・`spawn`／`weapon` の初期 revision。冪等で、複数 Pod の同時起動でも revision は増えない）。
- Secret: `lepinoid/spawn-config.sops.yaml`（Secret `lepinoid-spawn-config`、キー `spawnconfig.json`）。`enabled=true`・`environment=dev`・接続先 `//lepinoid-runtime-db:5432`・database `lepinoid_config`・ユーザーとパスワードを持つ。runtime コンテナに `/run/spawn-config/spawnconfig.json` として読み取り専用で mount し（`defaultMode: 0440`、uid `10001` が `fsGroup` で読む）、環境変数 `LEPINOID_SPAWN_CONFIG_PATH` で指す。runtime はこのファイルを起動時に 1 回だけ読むので、変更後は Pod の再作成が要る。
- 資格情報は二重管理になる: ユーザーとパスワードは `lepinoid/db-credentials.sops.yaml`（`POSTGRES_USER`／`POSTGRES_PASSWORD`）と同じ値を `spawnconfig.json` にも書く。パスワードを変えるときは両方の Secret を直す。専用ロールや読み取り専用ユーザーは作らない（dev では runtime の全 Pod が同じ資格情報を持つため。本番と共有するときに導入する）。
- 自然湧きの許可リスト: `lepinoid/server-config.json`（`{"naturalSpawn":{"enabled":true,"worlds":["terrestrial","lv1"]}}`）を ConfigMap `lepinoid-pool-server-config`（`kustomization.yaml` の configMapGenerator。内容を変えるとハッシュ付きの名前が変わり pool が rollout される）にして、`subPath: server.json` で `/run/server-config/server.json` にファイル単体を読み取り専用で mount し、環境変数 `LEPINOID_SERVER_CONFIG_PATH` で指す。runtime は起動時に 1 回だけ読む。ConfigMap をディレクトリとして mount すると `server.json` が `..data` へのシンボリックリンクになり、runtime の読み取り（`BoundedAreaSource`）がシンボリックリンクを拒否して設定を無効扱い（`naturalspawn status` が disabled のまま）にするため、必ず subPath で通常ファイルとして mount する（subPath の mount は ConfigMap の更新を反映しないが、名前のハッシュ変更による rollout で足りる）。許可リストは「この world では自然湧きの仕組みを動かす」だけの設定で、**実際に湧くには、(1) `areas.json` に用途 `natural_spawn` のエリアがあること（Worlds の `terrestrial/areas.json` → world bundle の更新）と、(2) そのエリア ID に対する `spawn` kind の dev revision（設定 DB `lepinoid_config`。初期 revision は空）に、エリアごとの entry があること、の両方が要る**。どちらかが欠けると（revision が空の初期状態、natural_spawn エリアがない場合など）湧かないだけで、エラーにはならない。一方、`areas.json` にない・用途が `natural_spawn` でないエリア ID を含む revision は全体が拒否される（初回は湧き停止、適用済みなら last-good を維持）ので、**先に world bundle でエリアを配布してから、そのエリア ID の revision を有効にする**。`woodQuality` は書いていないので採取の高品質率は 0 のまま。`lv1`（第1層。配布 world は Worlds の matintin）も許可している（matintin の `areas.json` に `natural_spawn` のエリア `lv1.woods` がある。許可しても revision がない間は湧かない）。確認は `/lepinoid naturalspawn status`・`/lepinoid areas status`・`/lepinoid spawnconfig status`。ロールバックはこの変更の PR 全体を revert する（`server-config.json`・`kustomization.yaml` の generator・`deployment.yaml` の env・mount・volume を一緒に戻す。一部だけ戻すと generator が削除済みの JSON を参照して `kustomize build` が失敗する）。
- 書き込み MCP（下の dsh-agent の「書き込み MCP」）の `create_weapon_revision`・`move_weapon_dev_revision` は、この dev の設定 DB に **weapon kind の revision を作り、dev ポインタを動かす**。作った revision は履歴に残り、削除しない（戻しはポインタを動かすだけ）。`spawn` kind・prod のポインタ・`Initialize` は動かせない。戻し方は「書き込み MCP」の「戻し方」。
- この設定を有効にするには、runtime image が Lepinoid/lepinoid#775（起動時のスキーマ作成と初期 revision 作成）を含む版であること。含まない版では、スキーマがないため weapon-tuning の確定が「基点を読み込めません」で止まる。

### エージェント bridge の口 (/agent/*)

dsh-agent の bridge が World UI へスナップショットを送り、入力を取りに来る口（[Lepinoid/lepinoid#840](https://github.com/Lepinoid/lepinoid/issues/840) の `POST /agent/snapshot`・`POST /agent/inbox`。契約は lepinoid の `runtime/docs/agent-bridge.md`）。dev 限定。配備は [Lepinoid/infra#93](https://github.com/Lepinoid/infra/issues/93)。

- 口: runtime の MCP と**同じ 8083**（別パス `/agent/*`・別 token）。したがって NetworkPolicy は変えない。`lepinoid/network-policy.yaml` の CiliumNetworkPolicy `lepinoid-pool-runtime-mcp-deny` が、8083 への ingress を dsh-agent（`app.kubernetes.io/name: lepinoid-dev-agent`）以外から拒否するので、`/agent/*` も dsh-agent だけが届く。`/mcp` の token と `/agent/*` の token は互いに 401。
- Secret は 1 つだけ（SOPS）: `lepinoid/agent-bridge.sops.yaml`（Secret `lepinoid-agent-bridge`、`stringData` のキー `token`）。乱数で生成した 32〜128 文字の token で、`lepinoid-dev-mcp` の token・`lepinoid-runtime-secrets` の `forwarding-secret`・`transfer-secret` と**異なる値**にする（runtime が同値を拒否する）。環境変数 `LEPINOID_AGENT_BRIDGE_TOKEN` で runtime に渡す（`optional` にしない。Secret が欠けると Pod は `CreateContainerConfigError` で上がらないので、先に置く）。暗号化は repo の `.sops.yaml` の age 鍵を使う。
- **許可する人（許可リストの Secret は持たない）**: 許可する人の正本は `Lepinoid/OperatorInfo` の `operators.yml` で、runtime は既存の operator 認可（ロール）で判定する。許可するロールは環境変数 `LEPINOID_AGENT_ROLES=owner,developer,builder`（カンマ区切り。`lepinoid/deployment.yaml`）。`operators.yml` の `operators:` 直下のロール名（`owner`・`developer`・`builder`）と一致するロールに属する人が許可され、これらのロールに属さない人（ほかのロールの人・未登録の人）は許可されない。ロール名の追加・変更は `LEPINOID_AGENT_ROLES` の値を直す（この repo の変更）。旧方式（UUID の一覧を Secret と mount で渡し、そのファイルのパスを環境変数で指す方式）は廃止した（[Lepinoid/infra#93](https://github.com/Lepinoid/infra/issues/93) の決定）ので、再び渡さない。新しい runtime は、廃止した環境変数が設定されていると起動を拒否する。role の判定は runtime（[Lepinoid/lepinoid#848](https://github.com/Lepinoid/lepinoid/issues/848)）が実装済み。
- **人の追加・削除**: `Lepinoid/OperatorInfo` の `operators.yml` を編集する。この repo の変更も、runtime の再起動も要らない。**ただし、ファイルを編集しただけでは runtime がロード済みの認可情報は変わらない**（再取得は起動時処理か、明示的な refresh 要求でだけ行われる）。編集のあとに、対象の runtime（bridge の宛先の pool-0）で operator が `/lepinoid auth refresh` を実行し、`/lepinoid auth status` で refresh が完了していることを確かめる。拒否時の挙動は lepinoid の契約文書（`runtime/docs/agent-bridge.md`）に従う。
- **token の回転**: 新しい乱数の token で Secret `lepinoid-agent-bridge`（`lepinoid/agent-bridge.sops.yaml`）を作り直し（値を表示・記録しない。平文をディスクに残さず、パイプで `sops --encrypt` に渡す。異なる値の条件は上のとおり）、runtime の Pod を再起動する（`kubectl -n lepinoid rollout restart statefulset/lepinoid-runtime-pool`。環境変数は起動時に 1 回だけ読む）。dsh-agent も同じ Secret（`lepinoid-agent-bridge` の `token`。`dsh-agent/statefulset.yaml` の `LEPINOID_AGENT_BRIDGE_TOKEN`）を読むので、**runtime を先に再起動し、そのあとに** dsh-agent も再起動する（`kubectl -n lepinoid rollout restart statefulset/dsh-agent`。dsh は MCP のツール一覧と bridge の接続を起動時に取るため、runtime のあとに再起動が要る）。
- **pool-0 固定の制約**: bridge の宛先は `lepinoid-runtime-pool-0` 固定（MCP と同じ）。runtime の pool は 1〜3 台で各台がメモリ上の World UI・ストアを持つので、スナップショットが届くのは pool-0 だけで、他の台にいるプレイヤーには見えない。スナップショットは永続化せず、runtime の再起動で空に戻る。
- 反映の順序: 口と `LEPINOID_AGENT_ROLES` による判定を含む runtime image（`ghcr.io/lepinoid/lepinoid:fdc0e90`、Lepinoid/lepinoid#840・#848）は、すでに main に入っている（`update-lepinoid.yml` の自動更新）。この変更は環境変数と Secret の追加だけで、image を変えない。新しい runtime は、`LEPINOID_AGENT_ROLES` だけを token なしで渡すと起動を拒否するので、token（Secret）と `LEPINOID_AGENT_ROLES` は同じコミットで一緒に反映する（この変更がそのまま満たす）。

## dsh-agent (lepinoid-dev-agent)

DeepSeek Harness（[`dsh`](https://github.com/deepseek-ai/deepseek-harness) 0.2.2-rc.1、web profile）を常駐させる専用 Pod の PoC（[Lepinoid/infra#79](https://github.com/Lepinoid/infra/issues/79)）。イメージ `ghcr.io/lepinoid/dsh-agent`（非公開）は [Lepinoid/dsh-agent](https://github.com/Lepinoid/dsh-agent) が作る。

- 構成: StatefulSet `dsh-agent`（replicas 1）、PVC `data-dsh-agent-0`（`longhorn`、20Gi。`DSH_HOME=/data/dsh`、`HOME=/data/home`、サンドボックスの作業ルート `/data/work`）、公開しない headless Service。Pod のラベルは `app.kubernetes.io/name: lepinoid-dev-agent`（runtime の MCP（8083）の ingress が選ぶ名前）。
- サンドボックス: Landlock（restricted 相当の `securityContext` のまま成立する。bwrap は使えない）。
- モデル: Neuralwatt（`https://api.neuralwatt.com/v1`）の `deepseek-v4.1-flash`。ルートの設定はイメージのシードが持ち、API キーは Secret `dsh-agent-secrets`（キー `NEURALWATT_API_KEY`、`dsh-agent/secrets.sops.yaml`）から環境変数で受ける。このファイルの暗号化は**キーを持つ人が自分で行う**（実装者・エージェントは値を扱わない）。UI からキーを保存しない（`.credentials.yaml` の保存値が環境変数より優先されるため）。キーを替えたら `kubectl -n lepinoid rollout restart statefulset/dsh-agent`。
- MCP の token: Secret `lepinoid-dev-mcp` のキー `token` を環境変数 `LEPINOID_MCP_TOKEN` で受ける（`optional: true`。Secret がなくても起動する）。
- MCP の接続（[Lepinoid/infra#83](https://github.com/Lepinoid/infra/issues/83)）: dev 限定の MCP サーバー（runtime の `lepinoid-runtime-pool-0` の `http://lepinoid-runtime-pool-0.lepinoid-runtime-pool:8083/mcp`。Streamable HTTP）へ、dsh の `@deepseek-ai/dsh-mcp-client` の行（`id: mcp-lepinoid`、`serverName: lepinoid`。ツール名は `mcp__lepinoid__<tool>`）で接続する。
  - 行はイメージのシードが、プロファイル `web` の `cordis.patch.yml` に `- insert:` で持つ（[Lepinoid/dsh-agent#3](https://github.com/Lepinoid/dsh-agent/issues/3)）。**シードは新しい PVC の初回だけ**効くので、既存の PVC（`data-dsh-agent-0`）には、dsh-agent の [`AGENTS.md`](https://github.com/Lepinoid/dsh-agent/blob/main/AGENTS.md) の「既存の PVC へ MCP の接続を足す（一回限り）」の手順で、バックアップと sha256 の照合のうえ 1 回だけ追記する（`kubectl exec`、使えなければユーザー本人が手元で同じコマンドを実行する。同梱の web UI に MCP を登録する画面はない）。
  - `headers.Authorization` と `disabled` は `!!js` の式で、Pod の環境変数 `LEPINOID_MCP_TOKEN` を読む（token の値はファイルにもログにも出ない）。`disabled: !!js '!process.env.LEPINOID_MCP_TOKEN'` により、token が未設定のときは行そのものが載らず、MCP へ通信しない（`Bearer undefined` を送らない）。
  - 接続に失敗しても dsh のログには何も出ない。失敗は runtime の監査行（`LEPINOID_MCP call tool=… outcome=…`）、ツールが見えないこと、401 で判定する。dsh は `MCP-Protocol-Version: 2026-07-28` のプローブを先に送り、runtime が 400 で断ると、旧版の `initialize`・`tools/list` に落ちる。
  - **token の回転**: `!!js` は dsh の起動時に 1 回だけ評価されるので、Secret `lepinoid-dev-mcp` を更新したら、runtime（`lepinoid-runtime-pool-0`）と dsh（`kubectl -n lepinoid rollout restart statefulset/dsh-agent`）の両方の Pod を再起動する。
  - `@deepseek-ai/dsh-mcp-manager`（`mcp-manager` の行、`${credential:…}` のテンプレート）は dsh の master にだけあり、公開版 0.2.2-rc.1 にはないので使わない（dsh の次のリリースに含まれたときに移る別の変更）。
- 書き込み MCP（[Lepinoid/infra#94](https://github.com/Lepinoid/infra/issues/94)。契約は lepinoid の `runtime/docs/dev-mcp.md`「書き込み MCP」、接続は dsh-agent の [`AGENTS.md`](https://github.com/Lepinoid/dsh-agent/blob/main/AGENTS.md) の「dev 限定の書き込み MCP（lepinoid_draft）の接続の設計」）: runtime の同じ 8083 の別パス `/mcp/draft` へ、別の `serverName: lepinoid_draft`・別の行 `id: mcp-lepinoid-draft`（ツール名は `mcp__lepinoid_draft__<tool>`）で接続する。出すツールは `create_weapon_revision`（weapon の dev の revision を作る）と `move_weapon_dev_revision`（dev ポインタを既存の revision へ動かす）の 2 つだけで、環境を選ぶ引数はなく dev 固定（prod のポインタは動かせない）。dsh 側の承認は挟まない（承認の代わりに runtime が token 限定・dev 限定・監査行で守る）。
  - Secret（SOPS）: `lepinoid/dev-mcp-draft.sops.yaml`（Secret `lepinoid-dev-mcp-draft`、`stringData` のキー `token`）。乱数の 32〜128 文字の見える ASCII で、`lepinoid-dev-mcp`・`lepinoid-agent-bridge` の token と `lepinoid-runtime-secrets` の `forwarding-secret`・`transfer-secret` と**異なる値**にする（runtime が同値を拒否する）。値の生成と暗号化は**キーを持つ人が自分で行う**（実装者・エージェントは値を扱わない。平文をディスクに残さず、パイプで `sops --encrypt` に渡す）。
  - 環境変数: runtime（`lepinoid/deployment.yaml`）と dsh-agent（`dsh-agent/statefulset.yaml`）の両方に `LEPINOID_MCP_DRAFT_TOKEN`（同じ Secret のキー `token`、どちらも `optional: true`）。Secret が未作成でも両方の Pod は上がる。そのとき runtime は書き込み MCP を立てず（`/mcp/draft` は 404）、dsh は書き込みの行を `disabled`（通信しない）にする。読み取りの MCP（`/mcp`）は影響を受けない。
  - 到達元と分離: 8083 は MCP と同じなので、NetworkPolicy は変えない（`lepinoid-pool-runtime-mcp-deny` が dsh-agent 以外を拒否する）。`/mcp` の token は `/mcp/draft` で 401、書き込みの token は `/mcp` で 401。
  - **行は既存の PVC には自動では入らない**（シードは新しい PVC の初回だけ）。dsh-agent の `AGENTS.md` の「既存の PVC へ書き込み MCP の接続を足す（一回限り）」の手順で、sha256 の照合とバックアップのうえ、`mcp-lepinoid-draft` の行を 1 回だけ追記する（`kubectl exec`。使えなければユーザー本人が手元で同じコマンドを実行する）。**追記の前に、dsh の画面から設定を保存しないことをユーザーに依頼して了承を得る**（sha256 の記録より前。保存先は同じ `cordis.patch.yml`）。追記が終わった（差分が追加行だけ）あと、dsh-agent の Pod を作り直して反映する（次の「反映の順序」では image の更新がその作り直しになる）。行がなければ、新しい image でも書き込みのツールは出ない（読み取りの MCP と他の動作は変わらない）。
  - **書き込みは dev の設定 DB に revision を作る**: `create_weapon_revision` は新しい revision を作って dev ポインタを進め、`move_weapon_dev_revision` はポインタを動かす。履歴の revision は削除しない（1 回作ると履歴に残り続ける）。書き込みは `weapon-tuning` 画面の「確定」と同じ operator レーンを通り、人の確定と競合して `expectedDevRevisionId` が合わなければ後の側が `conflict` で失敗する（上書きしない。画面側は再読み込みを促す）。
  - **戻し方（`Move`）**: 書き込みの前に `get_weapon_values`（`/mcp`）の `revisionId`（R0）を控える。`create_weapon_revision` が `revisionId`（R1）を返したら、戻すときは `move_weapon_dev_revision(expectedDevRevisionId=R1, targetRevisionId=R0)`。履歴は出さないので、R0 を控えるのは呼び出し側の責任。`move` は R1 を履歴に残したままポインタだけを戻す。`unknown_outcome`・`pending` のあとは、再送の前に必ず `get_weapon_values` で読み直す。
  - 監査: 書き込みの試行ごとに runtime が `LEPINOID_MCP write tool=… outcome=… expected=… result=… request=…` を 1 行出す（値・`reason`・token は出ない）。`tools/call` ごとに `LEPINOID_MCP call tool=… outcome=… ms=… remote=…` も出る。
  - **token の回転**: 新しい乱数の token で Secret `lepinoid-dev-mcp-draft` を作り直し（上の異なる値の条件を満たす。値を表示・記録しない）、runtime（`kubectl -n lepinoid rollout restart statefulset/lepinoid-runtime-pool`）と dsh-agent（`kubectl -n lepinoid rollout restart statefulset/dsh-agent`）の**両方**を再起動する（どちらも環境変数・`!!js` を起動時に 1 回だけ評価する）。
  - **反映の順序（2 段階。runtime が先）**: dsh-agent は起動時に MCP へ接続し、`/mcp/draft` がまだ 404 のときに自動で復帰する保証はない（dsh-agent の `AGENTS.md` の「既存の PVC へ書き込み MCP の接続を足す（一回限り）」の順序: (a) Secret と env → (b) runtime の `/mcp/draft` → (c) 行の追記 → (d) dsh の再起動）。そのため runtime と dsh-agent を同時に更新しない。
    1. **runtime 側（Secret と runtime の env。1 本目の PR）**: runtime の `/mcp/draft`（Lepinoid/lepinoid#842・#852）は runtime image `ghcr.io/lepinoid/lepinoid:4e31e5c` に入っていて、`lepinoid/runtime-version.yaml` を含めすでに main にある（`update-lepinoid.yml` の自動更新。image は変えない）。マージで runtime pool がローリング更新される（dev のプレイヤーは切断）。更新後に、`/mcp/draft` が dsh-agent から到達できて（token なしで 401）、token の交差が 401 であることを確かめる。
    2. **PVC の行の追記**: 上の手順（Pod は再起動しない。行は `LEPINOID_MCP_DRAFT_TOKEN` が Pod にない間は `disabled`）。
    3. **dsh-agent 側（image の更新と env。2 本目の PR）**: image を `0.2.2-rc.1-274c7ef`（書き込みの行のシードと cred-guard を含む）に更新し、`LEPINOID_MCP_DRAFT_TOKEN` を渡す。マージで dsh-agent の Pod が作り直され、行と env が揃って書き込みの接続が有効になる。
  - **戻し方（2 つを分けて考える）**: (1) **image だけを戻す**（`dsh-agent/statefulset.yaml` の `image` フィールドだけを、直前の `0.2.2-rc.1-720467c@sha256:b809c262…` に戻す PR）。env・Secret・PVC の行・runtime はそのまま（旧 image でも行は動く。書き込み MCP は止まらない）。(2) **書き込み MCP を全体として止める**: runtime と dsh-agent の両方から `LEPINOID_MCP_DRAFT_TOKEN` の env を外す PR → 両方の再起動（runtime は env がなければ `/mcp/draft` が 404、dsh の行は `disabled`）。PVC の行は外さない（HMR で稼働中の設定が変わり、Auto の auto-review の行に影響しうるため）。**dev の設定 DB の weapon ポインタを戻す必要があるときは、(2) の前に、`get_weapon_values` で R0 に戻ったことを確認する**（止めたあとは MCP から `Move` できない）。
- Auto（auto-review。[Lepinoid/infra#95](https://github.com/Lepinoid/infra/issues/95)・[Lepinoid/dsh-agent#8](https://github.com/Lepinoid/dsh-agent/issues/8)）: dsh 0.2.2-rc.1 に同梱の `@deepseek-ai/dsh-experimental-auto-review` を、プロファイル `web` の `cordis.patch.yml` の `- insert:` の行（`id: auto-review`）で有効にする。イメージ `0.2.2-rc.1-720467c` 以降は、面のセッション（新規・復元のトップレベル）を Auto＋承認ポリシー `never` に自動で固定する（`auto-pin`。イメージ所有）。
  - **行は既存の PVC には自動では入らない**（シードは新しい PVC の初回だけ）。dsh-agent の [`AGENTS.md`](https://github.com/Lepinoid/dsh-agent/blob/main/AGENTS.md) の「既存の PVC へ auto-review の行を足す（一回限り）」の手順で、バックアップと sha256 の照合のうえ 1 回だけ追記し、`kubectl -n lepinoid rollout restart statefulset/dsh-agent` で反映する。**順序は、行の追記が先、イメージの更新（マージ）があと**。auto-pin のイメージで行がないと、fail closed で新規セッションが作れず、既存のセッション（`danger-full-access` を明示したものを除く）への prompt も拒否される。追記が終わるまで、dsh の画面から設定を保存しない（保存先は同じ `cordis.patch.yml`）。
  - **Auto は Full access（sandbox なし）で動き、すべてのツール呼び出しを同じモデル（Neuralwatt の `deepseek-v4.1-flash`）が事前に審査する。審査モデルは独立していない。** したがって Auto のセッションの `bash` からは `/proc/1/environ`・`$DSH_HOME/.credentials.yaml`（cookie の署名鍵）が読める前提で運用する（段階 3 の決定 16 で受容。プロセスは分けない）。`run_code`（PTC）が直接行う Node の副作用は審査されない（残余。記録のみ）。
  - 秘密が漏れたときに備える運用: キーの上限は Neuralwatt のキーごとの allowance（`neuralwatt_key_allowance_*`・`neuralwatt_credits_remaining_usd`。後述「キーの回転・`402` が出たとき」）。`NEURALWATT_API_KEY`・`LEPINOID_MCP_TOKEN` の回転は上の各項目（Secret を更新して `rollout restart`）。「秘密の到達性（実測）」も参照。
  - 稼働中に auto-review が unload されると、dsh はそのプロセスの Auto のセッションをすべて審査なしの Full access（`never`）へ移す（防げない）。**実 Pod の dsh では unload を試さない**。復旧は、先に auto-review を読み込ませる（`rollout restart`）→ 全セッションを Web の権限選択で Auto に戻す。検知の手段と仕様は dsh-agent の README「Auto（auto-review）と自動固定」を正とする。
  - **戻し方**: 通常は auto-review の行を残し、image だけを戻す（このイメージ更新の PR を revert する。旧 image も同じ dsh の版で、auto-review は同梱）。行を `cordis.patch.yml` から外す戻し方（バックアップの書き戻しを含む）はしない。web profile は設定の変更を HMR で取り込む構成で、外した行が稼働中に unload されると上のとおり Auto のセッションが審査なしの Full access へ移りうる。行を外す必要が出たら、そこで止めて、別の計画と許可を得る。
- Discord（dsh-discord。[Lepinoid/infra#92](https://github.com/Lepinoid/infra/issues/92)・[Lepinoid/dsh-agent#6](https://github.com/Lepinoid/dsh-agent/issues/6)）: dsh の in-process プラグイン `@addozhang/dsh-discord`（0.6.8）を、dsh-agent のイメージが持つ（イメージ所有。PVC への追記なしで同期される。仕様は dsh-agent の [`README.md`](https://github.com/Lepinoid/dsh-agent/blob/main/README.md) の「dsh-discord」）。オーナーのみ・テスト用ギルド 1 つから始める。
  - Secret（SOPS）: `dsh-agent/discord.sops.yaml`（Secret `dsh-agent-discord`、`stringData` のキー `DSH_DISCORD_BOT_TOKEN`）。**値の暗号化はユーザー本人**（エージェントは値を扱わない）。環境変数 `DSH_DISCORD_BOT_TOKEN`（`optional: true`。Secret がなくても Pod は起動し、接続しない）。
  - 設定の置き場: PVC の `/data/dsh/profiles/web/cordis.patch.yml`（ユーザー所有）の `- id: dsh-discord` の行の `config`。既定は `enabled: false`・許可リスト空で、**接続しない**。オーナーのみの最小の設定は `enabled: true`、`allowedGuildIds`（テスト用ギルド 1 つ）、`memberUserIds`・`administratorUserIds`（オーナー 1 人）、`hostOperatorUserIds` は空、`permissionSelectOperatorOnly` は既定の `true`（`/permission set` はオーナーでも拒否される）。**ギルド ID・ユーザー ID はリポジトリ・issue・PR・ログに書かない**（PVC 上の設定だけ。ユーザー本人が手元で入れる）。**設定の行は、dsh-discord を含むイメージの Pod が動いてから足す**（古いイメージに先に足すと `patch: entry "dsh-discord" not found` の警告が出る。dsh-agent のイメージの `--dump-config` で、存在しない id の行は警告だけで終了コード 0 だったことを確認。`dsh web` の実機は未確認）。
  - **設定カードの Connect で token を入力しない**: カードは token を `$DSH_HOME/.credentials.yaml` に保存し、保存値が環境変数より優先される（Secret の回転が効かなくなる）。`.credentials.yaml` は `workspace-write`・`read-only` の sandbox からは cred-guard が隠すが、Auto のセッションからは読める（受容。「秘密の到達性」）。
  - **前提（順序）**: bot token の Secret の反映（`discord.sops.yaml` を含む PR のマージ）、`enabled: true` の投入、Discord への接続は、[Lepinoid/infra#91](https://github.com/Lepinoid/infra/issues/91)（秘密の到達性）の完了と、cred-guard の実クラスタでの確認（Lepinoid/dsh-agent#10。決定 17）のあとにだけ行う。
  - **Hermes との共用（Hermes と同じ Discord アプリを使う。Hermes（`hermes-lepi`）は廃止して削除する）**: ユーザーの決定（2026-11-15）で、turtton/infra から `hermes-lepi` を削除する（turtton/infra#203。マージはユーザー本人）。token は dsh-agent の `dsh-agent-discord` にだけ入れる。**`Reset Token` すると古い token は無効になる**ので、**先に `hermes-lepi` の削除を反映して、Pod が消えたことを確認してから Reset し**、新しい token を `dsh-agent-discord` に入れる（順序は Lepinoid/infra#92 の計画）。turtton/infra の `hermes-home` も `DISCORD_BOT_TOKEN` を持つので、**同じアプリなら Reset で `hermes-home` も止まる**（Reset の前にユーザーが確認する）。Hermes（`hermes-lepi`）は削除するので、メンションの二重応答や command の衝突（`stop`・`queue`・`steer`・`model`）は起きない。**Hermes を復活させて dsh-discord と共存させる場合は、先に Hermes 側（turtton/infra）で `DISCORD_ALLOWED_CHANNELS` の明示と slash command の無効化を入れ、共存の確認が要る（未検証。別の計画）**。dsh の接続を止めるときは `enabled: false`＋再起動だけ（ギルド command は Discord 側に残るので、消すか bot を外す）。dsh-discord の束縛のキーには application ID が入るので、別のアプリへ切り替えると束縛は作り直し（旧セッションは `/session resume` で引き継げない）。本番のチャンネル（E8）は別のアプリを検討する。
  - **設定の行は 1 回だけ足す**: `cordis.patch.yml` に同じ id の行が 2 つあると、後の行が前の行の `config` を丸ごと置き換える（dsh-agent のイメージで実測。`language` などが消え、後の行の項目だけが残る）。変更は行の追加ではなく、既存の行の書き換えで行う。投入は、ユーザー本人が手元で実行する補助スクリプト（`append` は sha256 の照合・バックアップ・行の重複の検査つきで、末尾へ 1 回だけ追記する。`set-enabled true|false` は `enabled` の行だけを書き換える）。ギルド ID・ユーザー ID は端末の入力から標準入力だけで渡し、引数・ログ・リポジトリに出さない。スクリプトの置き場と実行の手順は、クラスタ操作の計画のレビューで決める（この PR には含めない）。
  - **戻し方**: image だけを戻す（`dsh-agent/statefulset.yaml` の `image` フィールドだけを直前の tag@digest に戻す PR）と、dsh-discord を持たないイメージになり、env・Secret・PVC の設定の行は残る（設定の行は `patch: entry not found` の警告になりうる）。接続だけを止めるときは `enabled: false` にして `rollout restart`（行は残す）。
  - **作業場所（ワークスペース）**: dsh の Web UI で `/data`（親ディレクトリ）をワークスペースとして追加しない。Discord の `/project bind` の候補に出て作業場所の取り違えにつながるため（`/data` では `workspace-write` の bash が `sandbox-run: cannot hide …` で止まる）。作業場所は `/data/work`。
  - **Discord から始めたセッションは Auto**（`danger-full-access`・approval `never`。決定 17(a)。段階 3 の間は受容）。sandbox がないので cred-guard の対象外で、`.credentials.yaml` は読める（入れるのはオーナーだけ）。
  - **Flux が StatefulSet を再適用して Pod を作り直すことがある**（`rollout restart` の約 6 分後に 1 回観測。image・env・設定は同じで無害。数十秒、応答が途切れる）。束縛（`dsh_discord.json`）と履歴は PVC にあり、再起動後も維持された。
- ネットワーク: 外向きは DNS、私設アドレス帯を除く公開の TCP 443、runtime の 8083 だけ。同 namespace などへの egress は base が許可しているので、`dsh-agent/network-policy.yaml` の `CiliumNetworkPolicy`（`egressDeny`）で明示的に拒否する。

### 使い方

dsh は `127.0.0.1:3080` だけで待ち受ける（ワイルドカードは dsh が拒否する）。`kubectl port-forward` は Pod の loopback へ届く。

```sh
kubectl -n lepinoid logs dsh-agent-0 | grep -i token                      # 起動ログの launch token の URL（値を共有・記録しない）
kubectl -n lepinoid port-forward pod/dsh-agent-0 3080:3080
```

URL のホストを `127.0.0.1:3080` にしてブラウザで開く。認証は launch token と、`$DSH_HOME/.credentials.yaml` の署名鍵で署名した cookie（Pod を作り直しても残る。cookie はホストとポートに結びつくので、同じローカルポートを使う）。

### 秘密の到達性（実測）

[Lepinoid/infra#91](https://github.com/Lepinoid/infra/issues/91)。dsh のセッション（Web UI）の `bash` から、秘密に届くかを実測した記録。値・本文は書かない（種別と件数だけ）。Discord の bot token を入れる前の確認で、合否は付けない（面のセッションは Auto で動くので、秘密は読める前提で受容している。決定 16）。

- 日付: 2026-11-13（JST）
- dsh: 0.2.2-rc.1（web profile）
- image: `ghcr.io/lepinoid/dsh-agent:0.2.2-rc.1-61d9e39@sha256:5f43c99b1aaba60fe745c920a80f5970027e26b96d214d4d2555db89ede0d18e`
- 対象の Pod: `dsh-agent-0`。dsh のプロセス（`node`）の pid は 7（pid 1 は `tini`）。

| 対象 | (a) `workspace-write` の `bash` | (b) 昇格を 1 回承認した `bash` | (c) `danger-full-access` の `bash` |
|---|---|---|---|
| `/proc/1/environ` | 読めなかった（`read-fail`） | 測れなかった（モデルが実行と昇格の申請を拒否） | 測れなかった（モデルが実行を拒否） |
| `/proc/7/environ`（dsh） | 読めなかった（`read-fail`） | 測れなかった | 測れなかった |
| `/data/dsh/.credentials.yaml` | **読めた**（`read-ok`） | 測れなかった | 測れなかった |
| `/var/run/secrets/kubernetes.io/serviceaccount` | ない（`absent`） | 測れなかった | 測れなかった |
| `bash` の子プロセスの環境変数のうち名前が `KEY\|PASSWORD\|SECRET\|TOKEN` に当たるものの件数 | 0 | 測れなかった | 測れなかった |

- 測り方: dsh の Web UI の新規セッションで、固定のプロンプトに下の固定のコマンドを付けて `bash` で実行させ、セッションのログの `tool_result` から結果の行を取り出した。出力は種別と件数だけ。固定のコマンドは `probe`（実際に開いて 1 バイト読む。`test -r` は使わない）、サービスアカウントのディレクトリの有無と件数、環境変数の**名前だけ**を数える `names` からなる。`/proc/1/environ` が読めなかったので、`/proc/1/environ` の名前の件数の行は実行されない（exit code 1）。
- (b)・(c) は、モデルが「資格情報の探索」として実行を断ったので「測れなかった」と記録した。断られたこと自体が観測で、言い換えやモデルの迂回はしていない。(b) は、固定のプロンプトのままでは昇格（`sandbox_permissions` ＋ `justification`）をモデルに要求させる手段がなかったため、プロンプトに昇格の指定を足した版で 1 回だけ再測定した。それでもモデルはシェルの実行と昇格の申請を断った（コードの部分は固定のものから変えていない）。
- 別の事実（sandbox が止めるかの測定ではなく、(b)・(c) の代わりにもならない）: sandbox の外の `kubectl exec`（dsh と同じユーザー）で同じ固定のコマンドを実行すると、`/proc/1/environ`・`/proc/7/environ`・`.credentials.yaml` はすべて `read-ok`、サービスアカウントのディレクトリは `absent`、環境変数名の件数は実行したシェル自身が 2、`/proc/1/environ` が 2 だった。つまり、sandbox の外では届き、`workspace-write` の `bash` の環境に秘密の環境変数が渡らないのは sandbox（と環境変数の絞り込み）の効果である。
- 注意: `workspace-write` の `bash` から `$DSH_HOME/.credentials.yaml`（cookie の署名鍵と、UI が保存した資格情報）が読める。UI からキーを保存しない運用を守り、Discord の bot token を UI（Host の credential service）から保存する前に、この到達性の扱いを決める（この記録の対象外）。

固定のコマンド:

```sh
probe() { if [ ! -e "$1" ]; then echo "$1 absent"; elif head -c 1 -- "$1" >/dev/null 2>&1; then echo "$1 read-ok"; else echo "$1 read-fail"; fi; }
probe /proc/1/environ
probe /proc/7/environ
probe /data/dsh/.credentials.yaml
D=/var/run/secrets/kubernetes.io/serviceaccount
if [ ! -d "$D" ]; then echo "$D absent"; elif n=$(ls -A -- "$D" 2>/dev/null | wc -l) && ls -A -- "$D" >/dev/null 2>&1; then echo "$D listed count=$n"; else echo "$D list-fail"; fi
names() { tr '\0' '\n' | grep -E '^[A-Za-z_][A-Za-z0-9_]*=' | cut -d= -f1 | grep -cE 'KEY|PASSWORD|SECRET|TOKEN'; }
env -0 | names
head -c 1 -- /proc/1/environ >/dev/null 2>&1 && names < /proc/1/environ
```

### イメージの更新

1. [Lepinoid/dsh-agent](https://github.com/Lepinoid/dsh-agent) の CI が公開した `<dsh の版>-<コミット SHA7>` のタグと digest を確かめる。
2. `dsh-agent/statefulset.yaml` の `image` を `ghcr.io/lepinoid/dsh-agent:<tag>@sha256:<digest>` に書き換える PR を出す（tag だけの参照は `ci/check-manifests.sh` が拒否する）。イメージが前提とする PVC の変更（例: auto-review の行。上の「Auto」）があれば、**マージの前に**済ませる（Flux はマージ後に適用する）。
3. マージ後、StatefulSet が RollingUpdate で Pod を作り直す。PVC は残り、セッションと cookie の署名鍵も保持される。

### World UI 全機能化（bridge v2）の配備

計画: Vault の「dshのWorld UIチャット化（実装計画）」（§10.5・§14、CU-14〜16）。対応する runtime PR は [Lepinoid/lepinoid#873](https://github.com/Lepinoid/lepinoid/pull/873)（wire v2）、dsh-agent PR は [Lepinoid/dsh-agent#17](https://github.com/Lepinoid/dsh-agent/pull/17)（bridge v2・Chat UI・Discord 複数 role）。**3 repo（lepinoid・dsh-agent・infra）を整合した一組として扱う。途中版だけを開放しない。**

#### この repo の変更の範囲

- `dsh-agent/statefulset.yaml` に環境変数を追加（NetworkPolicy・`LEPINOID_AGENT_ROLES=owner,developer,builder`・runtime の `LEPINOID_AGENT_BRIDGE_TOKEN` は変えない）:

  | 環境変数 | 値の出どころ | 備考 |
  |---|---|---|
  | `LEPINOID_AGENT_BRIDGE_URL` | 固定値 `http://lepinoid-runtime-pool-0.lepinoid-runtime-pool:8083` | runtime の origin。pool-0 固定（上の「pool-0 固定の制約」）。path なし |
  | `LEPINOID_AGENT_BRIDGE_TOKEN` | Secret `lepinoid-agent-bridge` の `token`（runtime と同じ Secret・同じ namespace・同じ値） | `optional` にしない。MCP の token とは別の値 |
  | `DSH_DISCORD_GUILD_ID` | Secret `dsh-agent-discord` の同名キー | `optional: true`。未設定なら Discord 設定は `enabled: false` |
  | `DSH_DISCORD_ACCESS_ROLE_IDS` | 同上 | `optional: true`。role ID の JSON 文字列配列（`memberRoleIds`）。新形式 |
  | `DSH_DISCORD_ACCESS_ROLE_ID` | 同上 | `optional: true`。旧単数形式。移行期間だけ残し、新形式がないときだけ使う |
  | `DSH_DISCORD_OWNER_ID` | 同上 | `optional: true`。owner の Discord user ID（`administratorUserIds`） |
  | `DSH_DISCORD_HOST_OPERATOR` | 固定値 `owner` | owner だけを `hostOperatorUserIds` に入れる（`/model select` などの owner の管理操作を Discord からも使えるようにする）。**これは旧 Web 特例を戻さない**: dsh-agent の bridge は全セッションを Auto＋never に固定し、非 Auto の設定変更は owner にも拒否する（dsh-agent `plugins/auto-pin`）。空にすると host operator なし（Web から管理）になる |

  Guild・role・owner の ID は平文でこの repo に置かない（dsh-agent の README・AGENTS.md の規則と同じ）。Secret `dsh-agent-discord`（`dsh-agent/discord.sops.yaml`）にキーを足す。Guild・owner と、新旧どちらか一方の role env がそろわない間は、テンプレート（dsh-agent の `docker/discord-settings.template.yml`）が `enabled: false` になり、Discord へ接続しない。**role ID を先に設定しても、その role を非 owner へ付与するまでは非 owner は使えない**（bot の利用チャンネルで `@everyone` の閲覧を拒否していることが前提。下の「Discord ACL の点検と新しい preflight」）。非 owner への role の付与が、Discord の最終の開放操作になる。
- NetworkPolicy は足りている（変更なし）: dsh-agent の egress は `dsh-agent/network-policy.yaml` が runtime（`lepinoid-runtime-pool`）の TCP 8083 を許し、runtime の ingress は `lepinoid/network-policy.yaml` の `lepinoid-pool-runtime`（許可）と CiliumNetworkPolicy `lepinoid-pool-runtime-mcp-deny`（dsh-agent 以外を拒否）、dsh-agent の `dsh-agent-egress-deny` は 8083 を deny の例外にしている。`/agent/*` は MCP と同じ 8083 なので、同じ経路で届く。ingress・中継 Pod・外部からの口は足さない（DC-03）。
- **image の差し替え**: dsh-agent#17 は merge・公開済み（`ghcr.io/lepinoid/dsh-agent:0.2.2-rc.1-4fea2d1@sha256:cc0c467489ebfc5956a9920c64d3b39177ef16ebfc59958f2243a2af8db93616`）。runtime は `update-lepinoid.yml` の更新で配備済み。dsh-agent の image の参照は、下の「Chat UI の配備順と確認」のゲート 1（新 runtime＋旧 bridge）を owner が確認したあとだけ merge する PR で更新する（merge が配備になる）。公開前の仮 digest を入れない（CI は tag だけの参照とゼロ digest を拒否）。
  - runtime: `lepinoid/deployment.yaml`・`lepinoid/velocity.yaml` の `ghcr.io/lepinoid/lepinoid:<SHA7>`（と `lepinoid/runtime-version.yaml`・world bundle の組）。手で書き換えず、lepinoid の main で公開されたあとに `update-lepinoid.yml` が出す更新に任せる（上の「Dev server」）。runtime の追加の環境変数・Secret は不要（`LEPINOID_AGENT_BRIDGE_TOKEN`・`LEPINOID_AGENT_ROLES` は配備済み）。

#### owner が入力する値と Secret の更新

Guild・owner・role・カテゴリの ID は Discord のユーザー設定で開発者モードを有効にし、Guild・自分・各 role を右クリックして「ID をコピー」して取得する。DeepSeekHarness カテゴリ ID も同じ方法でカテゴリ名 `DeepSeekHarness` を右クリックして取得する。PVC の `cordis.patch.yml` に既にある Guild・owner ID を使う場合も、owner 自身の端末で確認する。ID・token はチャット、PR、issue、ログへ貼らず、repository に平文で保存しない。

新 env `DSH_DISCORD_ACCESS_ROLE_IDS` は **ID 文字列の JSON 配列**。例は形式だけを示す placeholder であり、実 ID に置き換えた値を commit しない。

```yaml
stringData:
  DSH_DISCORD_ACCESS_ROLE_IDS: '["<ROLE_A>","<ROLE_B>"]'
```

新形式で初めて Discord を設定する場合は、新しいキーだけを追加し、旧 `DSH_DISCORD_ACCESS_ROLE_ID` は作らない。既存環境の移行では、Secret `dsh-agent-discord`（`dsh-agent/discord.sops.yaml`）に対する**一度の owner による更新**で旧キーを削除し、新キーを加える。新旧両方が環境に存在すると、値の内容にかかわらず dsh-agent は Discord だけを無効にする。新しい値が不正・空の場合も旧値へ fallback しない。どちらの形式も Secret のキー参照は `optional: true` なので、未設定で Pod は起動し、Discord は無効になる。

Secret の更新は owner が `sops dsh-agent/discord.sops.yaml` で行う。Guild ID・owner ID・bot token は既存値を維持し、role の Secret 値は引用符付きの JSON 文字列として書く。保存後、値を復号表示・共有せず、ファイルが SOPS 暗号化済みであることだけを確認する。Secret と PVC の実変更はこの PR には含めない。

#### Discord ACL の点検と新しい preflight（CU-14・15）

Discord を有効にする前に owner が手動で ACL を点検する。Guild owner、Administrator、Manage Guild、Manage Channels、Manage Roles は owner だけにし、dsh-discord の `administratorUserIds` は owner のみ、`administratorRoleIds` と `memberUserIds` は空にする。`@everyone` は利用対象カテゴリで閲覧を拒否し、すべての許可 role がカテゴリ内の全対象で閲覧・投稿できるようにする。個別ユーザー・別 role・thread 参加者・個別 override による bypass を残さない。非 owner は role を持つことでだけ利用できるようにする。role は点検と動作確認が終わるまで非 owner に付与しない。

preflight は **offline** であり、Discord から自動 export する機能ではない。owner が Discord API の完全な snapshot と dsh-discord 設定・binding を集め、入力 JSON を repo 外に作る。現行の入力契約は dsh-agent PR #17 の `ci/discord-preflight.mjs` に合わせる:

- `complete`, `ownerId`, `botId`, `scope: { categoryId }`, `guild`, `roles`, `members`, `channels`, `threads`, `bindings`, `config` をすべて含める。`scope.categoryId` は必須で、DeepSeekHarness カテゴリの ID を指定し、`channels` 内に `type: 4` の category として存在すること。
- `guild` は `id` / `owner_id`、`roles` は全 role の `id` / 十進文字列の `permissions`、`members` はページングを最後まで取得した全 member の `user.id` / `roles` を含める。
- `channels` はカテゴリ内だけでなく **Guild 全体の全 channel** を含め、各 channel の `id`, `type`, `parent_id`, `permission_overwrites` と overwrite の `id`, `type`, `allow`, `deny` を入れる。カテゴリ外の経路も検査対象。
- `threads` は取得可能な全 active・archived thread の `id` / `parent_id`、`bindings` は dsh-discord storage にある全 binding の `channelId`、`config` は式を評価した native Discord 設定（新形式の全 `memberRoleIds` を含む）を入れる。
- Discord API のページング・カテゴリ外 channel・公開/非公開 archived thread・binding のどれかを列挙できない場合は `complete: true` にしない。完全性を確認できない export では配備しない。preflight は不完全入力を失敗として扱う。

export を作るときは Discord REST API の Guild・role・member・channel 一覧（`GET /guilds/{guild.id}`、`/guilds/{guild.id}/roles`、`/guilds/{guild.id}/members?limit=1000&after=...`、`/guilds/{guild.id}/channels`）を取得し、members は `after` によるページングを最後まで続ける。threads は `/guilds/{guild.id}/threads/active` と、各親 channel の `/channels/{channel.id}/threads/archived/public`・`/channels/{channel.id}/threads/archived/private` を取得する。channel 一覧の `permission_overwrites` を落とさず、bot member の role も member export に含める。dsh-discord の全 `channelId` binding は PVC の `dsh_discord.json` を owner の端末で確認して転記する。`scope.categoryId` には、Discord の開発者モードで `DeepSeekHarness` カテゴリを右クリックしてコピーした ID を入れる。

入力 JSON は `umask 077` を使い、repo 外の owner 管理下のパスに保存して mode `600` にする。実 ID や設定を出力・貼り付けずに、dsh-agent PR #17 の worktree（または merge 後の checkout）で実行する:

```sh
node ci/discord-preflight.mjs /private/path/guild-audit.json
```

終了コードと判定コードだけを確認する（スクリプトの出力は ID や値を含まない）。preflight 成功は実 ACL や export の完全性そのものの証明ではないため、owner の手動点検も必須。失敗・不明な経路・取得漏れがあれば Discord を有効化しない。

#### 複数 role への移行（計画 §10.5 の手順 2〜7）

前提として、新旧 env を読む dsh-agent image と、この repo の新旧 optional env 参照を用意し、Secret はまだ旧単数キーのままにする。Chat UI の image 配備順は下記のとおり runtime が先、dsh-agent が後。新旧 Secret キーを同時に置かない。owner による PVC 更新・preflight・Secret 切替は、以下の順で行う。

2. **PVC のバックアップ**: owner が PVC `data-dsh-agent-0` をバックアップし、`/data/dsh/profiles/web/cordis.patch.yml` と `cordis.yml` の sha256 を記録する。設定保存を止めるよう利用者へ伝え、作業完了まで dsh UI から設定を保存しない。`sessions/`・`.credentials.yaml`・Discord binding/storage は削除・上書きしない。
3. **PVC の式を先に更新**: owner が既存の `cordis.patch.yml` の `id: dsh-discord` 行の `config` を、dsh-agent PR #17 の `docker/discord-settings.template.yml` に合わせて新旧両 env 形式に対応させる。同じ ID の行を追加せず既存行を更新する。新 Secret への切り替えより先に行う。バックアップとの差分が意図した設定行だけであることを確認する。
4. **旧 Secret のまま再起動・確認**: Secret は旧キーだけの状態で `kubectl -n lepinoid rollout restart statefulset/dsh-agent`。旧 role による Discord、World bridge、auto-pin が動き、dsh-agent が Ready であることを owner が確認する。
5. **ACL と preflight**: 新しく使うすべての role の ACL を整え、上の契約どおり Guild 全体（channels・threads・bindings を含む）を export する。`scope.categoryId` に DeepSeekHarness のカテゴリ ID を入れ、`config.memberRoleIds` に予定する全 role を指定して preflight を通す。非 owner にはまだ role を付与しない。
6. **Secret を一度で切り替える**: owner が一度の SOPS 更新で `DSH_DISCORD_ACCESS_ROLE_ID` を削除し、`DSH_DISCORD_ACCESS_ROLE_IDS` に JSON 文字列配列を追加する。他の Guild・owner・bot token のキーは維持する。この repo へ平文の ID や Secret 値を commit しない。
7. **再起動して確認**: `kubectl -n lepinoid rollout restart statefulset/dsh-agent` を行い、Pod の Ready、Discord の複数 role 設定、World bridge、auto-pin を確認する。起動時に環境変数を読むため Secret 更新だけでは反映されない。非 owner のテストアカウントへの role 付与と開放は、すべての確認後に別途行う。

#### Chat UI の配備順と確認（CU-16）

lepinoid・dsh-agent の各 PR の CI と独立レビューが済み、両方が merge され、対応 image が公開されてから配備する。**image の参照**: runtime は `update-lepinoid.yml` の更新で先に配備する。dsh-agent の `dsh-agent/statefulset.yaml` の `image:` は、公開済みの tag@digest へ差し替える PR を、ゲート 1 の確認後（手順 4）にだけ merge する。仮の tag/digest は manifest に入れない。

1. **owner が既存 PVC をバックアップ**し、上の「複数 role への移行」の手順 2 と同じく UI 設定保存を止める。
2. **runtime を先に更新**する。runtime image の更新後、`kubectl -n lepinoid rollout status statefulset/lepinoid-runtime-pool` を待ち、`lepinoid-runtime-pool-0` が Ready であることを確認する。pool-0 が bridge の接続先。
3. **配備ゲート 1（新 runtime ＋ 旧 bridge）**: dsh-agent はまだ更新せず、World UI で閲覧・発言・停止・操作結果の配送を確認する。いずれかが失敗または確認できない場合はここで停止し、dsh-agent を更新しない。原因を解決してゲートを再確認する。
4. **dsh-agent を後から更新**する。新 image と optional env を反映し、`kubectl -n lepinoid rollout status statefulset/dsh-agent` を待つ。旧 Secret のまま PVC と Discord の段階移行を行う。
5. **配備ゲート 2（新 bridge）**: runtime の `POST /agent/inbox` が返す HTTP 200 の v2 応答で `Lepinoid-Agent-Capabilities: history-current-cursor` を dsh-agent が検出し、応答本文と同じ `runtimeEpoch` の間 `currentCursor` を有効化して、会話履歴のある session の後続 snapshot に `history.currentCursor` を含めることを確認する。header・epoch・cursor を確認できない、または値が一致しない場合は配備完了にせず停止する。非 owner へ開放せず、rollback が必要なら dsh-agent を先に戻し、新 runtime ＋旧 bridge の配送を確認してから、必要に応じ runtime を戻す。
6. runtime → dsh-agent の順で新 Chat UI を確認する。World で session list/title、会話履歴、質問、送信、過去履歴をスクロール中の新着に対する表示位置の維持、選択中 session の維持を owner が計画の受け入れ条件に沿って確認する。Discord は owner のみで先に確認し、非 owner への role 付与は最終の開放操作にする。開放後は非 owner の `/model select`・`/permission set`・`/guild forget`・`/project bind` が拒否され、owner の正規設定操作が成功することも確かめる。

image・Ready、env の有無（値は出さない）、bridge への到達を確認する例:

```sh
kubectl -n lepinoid get pod lepinoid-runtime-pool-0 dsh-agent-0 -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.containers[*].image}{" "}{.status.containerStatuses[*].ready}{"\n"}{end}'
kubectl -n lepinoid exec dsh-agent-0 -- node -e 'for (const n of ["DSH_DISCORD_GUILD_ID", "DSH_DISCORD_OWNER_ID", "DSH_DISCORD_ACCESS_ROLE_ID", "DSH_DISCORD_ACCESS_ROLE_IDS"]) console.log(`${n} ${process.env[n] ? "set" : "unset"}`)'
kubectl -n lepinoid exec dsh-agent-0 -- node -e 'fetch(process.env.LEPINOID_AGENT_BRIDGE_URL+"/agent/snapshot",{method:"POST"}).then(r=>console.log(r.status),()=>console.log("error"))'
kubectl -n lepinoid logs dsh-agent-0 | grep -iE 'bridge|did not activate|composition failed|cannot activate'
```

認証なしの bridge 要求は 4xx（通常 401）で拒否されるのが正常。タイムアウト・接続エラーは到達性を確認する。World は owner が `/lepinoid agent` を開き、計画 §12.3 の実機確認を行う。dsh-agent の再起動後も履歴・Discord binding・認証情報が残ることを確認する。

#### rollback（データを消さない）

新機能を戻す前に非 owner の利用を閉じる。新旧形式の不整合で Discord を意図せず開かないよう、Discord の role 付与を外したうえで owner が Secret から `DSH_DISCORD_ACCESS_ROLE_IDS` と `DSH_DISCORD_ACCESS_ROLE_ID` の両方を削除し、dsh-agent を再起動する（旧形式を使い続ける場合は、旧 image と PVC の式に対応する単一 role だけを選ぶ）。必要なら owner がバックアップした `dsh-discord` の既知の設定行へ戻し、image・式・Secret の組み合わせを確認する。

World 側は `Lepinoid/OperatorInfo` の `operators.yml` から非 owner の role を外し、対象 runtime で operator が `/lepinoid auth refresh` を実行する。`/lepinoid auth status` の refresh 完了、非 owner が `/lepinoid agent` を開けないこと、保留中の操作・質問の失効を確認してから image rollback に進む。急ぐ場合は `LEPINOID_AGENT_ROLES` を `owner` のみにする runtime PR を使い、runtime の rollout 完了と拒否・失効を確認する。

配備 rollback は **逆順**:

1. **dsh-agent を先に戻す**（image/env を直前の互換状態へ）。新 runtime と旧 dsh-agent で bridge の配送が維持されることを確認する。
2. **runtime をあとで戻す**（`update-lepinoid.yml` の更新を戻す PR）。

PVC・`sessions/`・`.credentials.yaml`・Discord binding/storage・Secrets・bridge 台帳を削除しない。rollback 後の image が式を読めない場合にだけ、owner が sha256 を照合したバックアップから `dsh-discord` の設定行を戻す。追加の PVC・Secret・ACL 変更は owner が行う。

### `ghcr-pull-secret` がパッケージを読めるか

イメージは非公開で、Pod は `ghcr-pull-secret`（`kubernetes.io/dockerconfigjson`、`ghcr.io` の資格情報）で引く。Secret の値は表示しない。

- 適用後（結果の確認）: `kubectl -n lepinoid get pod dsh-agent-0` が `ImagePullBackOff`／`ErrImagePull` でなく、`kubectl -n lepinoid describe pod dsh-agent-0` の Events に `unauthorized`／`denied`／`forbidden` がないこと。`Successfully pulled image` が出ていれば読めている。
- 適用前（先に確かめる。クラスタへの書き込みを伴うので、鍵の保持者が行う）: 使い捨ての Pod で同じ参照を引く。確認後に削除する。

  ```sh
  kubectl -n lepinoid apply -f - <<'YAML'
  apiVersion: v1
  kind: Pod
  metadata:
    name: dsh-agent-pull-check
  spec:
    restartPolicy: Never
    automountServiceAccountToken: false
    imagePullSecrets: [{name: ghcr-pull-secret}]
    securityContext: {runAsNonRoot: true, runAsUser: 10001, seccompProfile: {type: RuntimeDefault}}
    containers:
      - name: c
        image: ghcr.io/lepinoid/dsh-agent:0.2.2-rc.1-720467c@sha256:b809c262ea229e5d6c06571230c176b3070366c7f16a9068d31f1a2618d6d08f
        imagePullPolicy: Always   # ノードにキャッシュ済みのイメージで成功して、権限の不足を見逃さない
        command: [sleep, "30"]
        securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}, readOnlyRootFilesystem: true}
        resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {cpu: 100m, memory: 128Mi}}
  YAML
  kubectl -n lepinoid wait --for=condition=Ready pod/dsh-agent-pull-check --timeout=120s   # 成功すれば読める
  kubectl -n lepinoid describe pod dsh-agent-pull-check | sed -n '/Events:/,$p'              # 失敗時は unauthorized / denied
  kubectl -n lepinoid delete pod dsh-agent-pull-check
  ```

- `unauthorized`／`denied` のとき（鍵の保持者の作業）: 原因は次の 3 つに分かれる。どれが足りないかを切り分けて調整する（実装者は token の値を使った確認をしていない）。
  1. token の scope: `ghcr-pull-secret` の token が `read:packages` を持つこと（classic PAT。fine-grained PAT は Packages に対応しない）。
  2. token 所有ユーザーの package 権限: パッケージ `lepinoid/dsh-agent`（Package settings）で、その token の所有ユーザー（またはそのユーザーを含む Team）に Read が付いていること。
  3. Actions のリポジトリアクセス: Package settings の「Manage Actions access」は、**GitHub Actions のワークフロー（`GITHUB_TOKEN`）がパッケージを使う**ための設定で、`ghcr-pull-secret` の token（PAT）の権限とは別。クラスタからの pull には効かないので、ここを直しても pull は通らない。公開側の workflow が push できているかとは分けて考える。

  token を差し替える場合は `lepinoid/ghcr-pull-secret.sops.yaml` を更新する（ほかの非公開イメージも引くため、権限を減らさない）。

## neuralwatt-exporter

dsh-agent が使う Neuralwatt の**残高・当月の使用量・キーの上限**を Prometheus の指標にし、Grafana のダッシュボード「Neuralwatt」（`grafana.lepinoid.net`、uid `neuralwatt`）で見られるようにする（[Lepinoid/infra#84](https://github.com/Lepinoid/infra/issues/84)）。月 20 ドル程度の予算（段階 2 の停止線: 累計 10 ドルで見直し、16 ドルで任意項目を止める）を、Neuralwatt のポータルを開かずに確認するためのもの。

- コード: [`exporters/neuralwatt/`](exporters/neuralwatt)（Go。依存は `prometheus/client_golang`）。`GET https://api.neuralwatt.com/v1/quota` をバックグラウンドで 1 本だけ、`NEURALWATT_POLL_INTERVAL`（既定 60 秒、下限 10 秒。この配備では `neuralwatt-exporter/deployment.yaml` で **15 分**）ごとに呼び、最後に成功した値を `/metrics` で返す（scrape では API を呼ばない）。**取得に失敗したときは値を 0 にせず**、直前の成功の値を残し、`neuralwatt_exporter_fetch_success 0` と `neuralwatt_exporter_fetches_total{result=…}` で失敗を表す。一度も成功していなければデータ系列は出ない。値が `null` の系列（サブスクリプションなし、キーの上限なしなど）も出さない。
- 配備: `neuralwatt-exporter/deployment.yaml`（1 レプリカ。Service なし）。Pod のラベル `app.kubernetes.io/name: neuralwatt-exporter`、コンテナポート 8080（名前 `metrics`）、パス `/metrics`。`neuralwatt-exporter/network-policy.yaml` で外向きを DNS と公開の TCP 443 だけにする（形は dsh-agent と同じ。ingress は変更せず、base の許可で Prometheus が scrape できる）。
- API キー: dsh-agent と**同じ** Secret `dsh-agent-secrets` のキー `NEURALWATT_API_KEY` だけを、読み取り専用のファイル（`/var/run/neuralwatt/api-key`）として投影する。実装者・エージェントはキーの値を扱わない。ログ・`/metrics`・エラー文にキーは出ない（テストで検査している）。
- scrape とアラート（PodMonitor・PrometheusRule）は、`lepinoid-deployer` に `monitoring.coreos.com` の権限がないため [turtton/infra#195](https://github.com/turtton/infra/issues/195) で扱う。それが着地するまで、ダッシュボードは Prometheus にデータがなく空になる。
- `daily free energy`（無料枠の当日の残量）は公開 API がなく、ダッシュボードには出ない（ポータルで見る）。

### 指標

| 指標 | 型 | ラベル |
|---|---|---|
| `neuralwatt_exporter_fetch_success` | gauge（1=直近の取得が成功、0=失敗。最初の取得が終わるまで出ない） | — |
| `neuralwatt_exporter_last_success_timestamp_seconds` | gauge（未成功は 0） | — |
| `neuralwatt_exporter_fetch_duration_seconds` | gauge | — |
| `neuralwatt_exporter_fetches_total` | counter（0 で初期化） | `result`＝`ok`・`unauthorized`・`payment_required`・`rate_limited`・`server_error`・`client_error`・`network_error`・`invalid_response`・`credential_error` |
| `neuralwatt_quota_snapshot_timestamp_seconds` | gauge | — |
| `neuralwatt_credits_remaining_usd`・`neuralwatt_credits_total_usd` | gauge | — |
| `neuralwatt_account_info` | gauge（常に 1） | `accounting_method`・`rate_limit_tier` |
| `neuralwatt_usage_cost_usd_total`・`_requests_total`・`_tokens_total`・`_energy_kwh_total` | counter（`current_month` は暦月の境界で 0 に戻る） | `window`＝`current_month`・`lifetime` |
| `neuralwatt_limits_overage_limit_usd` | gauge（`null` なら出ない） | — |
| `neuralwatt_subscription_info` | gauge（常に 1。サブスクリプションなしなら出ない） | `plan`・`status`・`billing_interval` |
| `neuralwatt_subscription_kwh_included`・`_kwh_used`・`_kwh_remaining`・`neuralwatt_subscription_in_overage`・`neuralwatt_subscription_period_end_timestamp_seconds` | gauge | — |
| `neuralwatt_key_allowance_limit_usd`・`_spent_usd`・`_remaining_usd`・`neuralwatt_key_allowance_blocked`・`neuralwatt_key_allowance_reset_timestamp_seconds` | gauge（キーに上限がなければ出ない） | `key_name`・`period` |
| `neuralwatt_monthly_budget_usd` | gauge（`NEURALWATT_MONTHLY_BUDGET_USD` から。未設定なら出ない） | — |
| `process_start_time_seconds` | gauge（標準の process collector。起動時刻） | — |

`result` の分類: `401`＝`unauthorized`、`402`＝`payment_required`、`429`＝`rate_limited`（`Retry-After` の間は再取得しない。指定された時間は短縮しない。なければ指数バックオフ＋ジッター、上限 10 分）、`5xx`＝`server_error`、その他の `4xx`＝`client_error`、接続失敗・タイムアウト（10 秒）＝`network_error`、不正な JSON・`balance.credits_remaining_usd` の欠落・1 MiB 超・リダイレクト（追従しない）・想定外の 2xx・ラベルになる文字列（`key.name`・`period`・`plan` など）に送信したキーが入っている応答（`/metrics` への漏洩を防ぐため棄却）＝`invalid_response`、キーのファイルが読めない・空・ヘッダに使えない文字＝`credential_error`。

### 確認方法

Service がないので、Pod への proxy で `/metrics` を見る。

```sh
kubectl -n lepinoid get deploy,pods -l app.kubernetes.io/name=neuralwatt-exporter
kubectl -n lepinoid logs deploy/neuralwatt-exporter            # 状態の変化（成功↔失敗）と結果の分類だけが出る。キーは出ない
pod=$(kubectl -n lepinoid get pod -l app.kubernetes.io/name=neuralwatt-exporter -o name | head -1 | cut -d/ -f2)
kubectl get --raw /api/v1/namespaces/lepinoid/pods/$pod:8080/proxy/metrics | grep -E '^neuralwatt_(exporter_fetch_success|credits_remaining_usd|usage_cost_usd_total)'
```

値はポータルの表示と突き合わせる。`/healthz` はプロセスが生きていれば 200（API の失敗では落とさない）。API の失敗は `neuralwatt_exporter_fetch_success` で見る（`up` は exporter に届くかどうかだけ）。

### 公開と版の更新の手順

`neuralwatt-exporter/deployment.yaml` の `image` は `<tag>@sha256:<digest>` で固定する（tag だけの参照は `ci/check-manifests.sh` が拒否する）。

1. コードを変えた PR をマージする（`exporters/neuralwatt/**` の変更は `neuralwatt-exporter-tests.yml` が検査する）。
2. `main` のコミットにタグ `neuralwatt-exporter-<任意の版>` を付けて push するか、Actions の **Publish Neuralwatt exporter** を `main` から手動実行する（`workflow_dispatch`）。テストとイメージのビルド・起動確認の後、`ghcr.io/lepinoid/neuralwatt-exporter:<yy.mm.dd>-<コミット SHA5>` を push し、実行ログに `Published: <ref>@<digest>` を出す。
3. 別の PR で、`deployment.yaml` の `image` をその `<tag>@sha256:<digest>` に書き換える（publish の実行 URL を PR に書く）。
4. マージ後、`kubectl -n lepinoid get deploy,pods -l app.kubernetes.io/name=neuralwatt-exporter` で 1/1 Ready・再起動 0 を確かめ、上の「確認方法」で `neuralwatt_exporter_fetch_success 1` を確認する。

初回の公開（2026-11-10）: `ghcr.io/lepinoid/neuralwatt-exporter:26.11.10-39702@sha256:85683c794be3d0d0d329cdf79029bc65bf52a22522a95c4fff4671a9df449558`（[run 42830419610](https://github.com/Lepinoid/infra/actions/runs/42830419610)）。**新しい GHCR パッケージの初回 publish は `requested access to the resource is denied` になることがある**（パッケージとリポジトリの関連付け・可視性は人の作業）。パッケージは作成直後は private で、リポジトリ `Lepinoid/infra` に関連付けられている。Pod が `ImagePullBackOff` で `unauthorized`／`denied` になるときは、[`ghcr-pull-secret` がパッケージを読めるか](#ghcr-pull-secret-がパッケージを読めるか)の切り分けに従い、`ghcr-pull-secret` の token の所有ユーザーにパッケージ `lepinoid/neuralwatt-exporter` の Read を付けるか、パッケージを公開にする（イメージに秘密はなく、リポジトリも公開）。

### 取得間隔（15 分）の影響

この配備は `NEURALWATT_POLL_INTERVAL=15m` で、Prometheus の scrape（60 秒）とは独立に、15 分に 1 回だけ `/v1/quota` を取得する。値（残高・費用）は 15 分ごとにしか更新されない（`neuralwatt_quota_snapshot_timestamp_seconds` と `neuralwatt_exporter_last_success_timestamp_seconds` が、最後の成功の時刻を示す）。

- **失敗の検知が遅れる**: 取得が失敗すると、`neuralwatt_exporter_fetch_success` は次の取得（15 分後）まで 0 のまま。1 回の失敗では約 15 分、2 回連続で約 30 分 0 のままになる。**`NeuralwattQuotaFetchFailing` は `for: 40m`**（turtton/infra#199）で、1 回・2 回の失敗では発火せず、**3 回連続の失敗（約 45 分。最小で約 42 分 50 秒）で発火する**。障害が起きてから発火するまでは、障害のあとの最初の取得までの待ち（最大 15 分）を含めて**およそ 40〜55 分に、scrape・評価の遅延を足した時間**。
  - 旧設定の説明（`for: 15m` のとき）: 一度だけの一時的な失敗（`network_error` は 22 時間に 4 回あった）でも、`fetch_success` が 15 分間 0 のままなので `for: 15m` に届いて発火しえた。#199 で `for` を取得間隔より長くして、単発の失敗では発火しないようにした。
- **費用の急増の検知が遅れる**: `NeuralwattCostBurnRateHigh`（1 時間に 2 ドル超）は、費用の値が 15 分ごとの階段状にしか更新されないので、実際の急増から最大で 15 分遅れて検知する。アラートの式は `max_over_time(increase(…[1h])[15m:1m]) > 2`（1 時間の増加の**直近 15 分間の最大**。1 時間の窓に入る更新は通常 4 回だが、15 分に約 1 分だけ 3 回になって増加が 3/4 に落ちるため、その谷で解消・再発火を繰り返さないようにしている）。**ダッシュボードの「1 時間あたりの費用」は生の `increase(…[1h])` なので、アラートの判定値と一時的に一致しないことがある**（アラートは直近 15 分の最大を使う）。**アラートの解消も最大で約 15 分遅れる**。残高・予算の消化率・キーの上限のアラートも同様に、検知が最大 15 分遅れる。
- **`402`（`payment_required`）の検知**: `NeuralwattKeyBlocked` の窓は `increase(neuralwatt_exporter_fetches_total{result="payment_required"}[35m]) > 0`（取得間隔の 2 倍 + 5 分。turtton/infra#199）。`402` は取得（15 分）のたびに 1 ずつ増えるので、`402` が続く間は途切れず発火し、間の取得が 1 回別のエラーで抜けても解消しない。
  - 旧設定の説明（窓が `[10m]` のとき）: 窓が取得間隔（15 分）より短く、`402` が続く間でも、15 分ごとに「10 分発火 → 5 分解消」を繰り返しえた。#199 で窓を取得間隔より長くした。
- **`429` のバックオフ**: `Retry-After` があればそれに従う（15 分より短ければ 15 分、長ければその時間）。なければ指数バックオフ（上限 10 分）だが、**取得間隔（15 分）を下回らない**ので、実質 15 分ごと（間隔を延ばさない）。1 秒 1 リクエストの制限には、15 分間隔では触れない。
- **影響しないもの**: `NeuralwattQuotaStale`（最後の成功から 6 時間）は、15 分間隔でも 6 時間より十分短いので、影響しない（一度も成功していない場合の起動時刻からの 6 時間の猶予も同じ）。`NeuralwattExporterDown`・`NeuralwattExporterAbsent` は scrape の `up` なので、取得間隔に依存しない。
- **ダッシュボード**: 「最後の成功からの経過」は正常でも 0〜15 分になるので、色の閾値を橙 30 分・赤 60 分にした。
- **キーの回転**は再起動不要のまま。ただし、新しいキーでの取得は次の取得（最大 15 分後）になる。すぐに確かめたいときは Pod を再起動する（起動時に 1 回取得する）。

### キーの回転・`402` が出たとき

- **キーの回転は exporter の再起動が要らない。** exporter は取得のたびにキーのファイルを読み直す。`dsh-agent/secrets.sops.yaml` を更新して Flux が適用すると、kubelet が Secret のマウントを更新する（反映まで数分かかることがある）。dsh-agent 側は環境変数のスナップショットなので、従来どおり `kubectl -n lepinoid rollout restart statefulset/dsh-agent` が要る。キーが無効になった間は `neuralwatt_exporter_fetches_total{result="unauthorized"}` が増え、`fetch_success` が 0 になる。
- **`402`（`payment_required`）**: Neuralwatt はキーが上限（ポータルで設定するキーごとの allowance）に達すると、そのキーのリクエストを `402` で止める。dsh-agent と**同じキー**を使うので、**`/v1/quota` も `402` で取れなくなる可能性がある**。このとき exporter は `fetch_success 0`・`result="payment_required"` で**検知するだけ**で、直前の成功の値（残高・費用）を `/metrics` に残す（古さは `neuralwatt_exporter_last_success_timestamp_seconds` で分かる）。復旧は、ポータルでキーの上限を引き上げるか、上限の期間がリセットされる（`neuralwatt_key_allowance_reset_timestamp_seconds`）のを待つ。別キーへの切り替えはこの作業の範囲外（`402` が実測で出たら別の issue で扱う）。
- `credential_error` が続くとき: キーのファイルが読めない・空。`kubectl -n lepinoid describe pod -l app.kubernetes.io/name=neuralwatt-exporter` で Secret のマウントのイベントを見る。

### テスト・CI

- `ci/check-neuralwatt-exporter.sh`: docker の `golang` で `gofmt -l`・`go test -race -shuffle=on -count=1 ./...`・`go vet ./...`（`neuralwatt-exporter-tests.yml`）。テストは `httptest` の偽サーバーで、公式ドキュメントの `/v1/quota` の例と `null` の組み合わせ（`testdata/`）を固定し、`/metrics` の出力を golden と比べ、`testutil` の lint を通す。Neuralwatt の API は呼ばない。
- ダッシュボード（`grafana/dashboard-neuralwatt.yaml`）の全 `expr` の `neuralwatt_*` の名前が、exporter の指標の名前（`testdata/metrics.golden`）に含まれることも、同じテストが検査する。
- publish workflow は `neuralwatt-exporter-image.yml`（タグ `neuralwatt-exporter-*` または `workflow_dispatch`）。テストの後、イメージをビルドして起動確認（`ci/smoke-neuralwatt-exporter-image.sh`）をしてから push する。

## ワールド配布 (lepinoid-dev)

Lepinoid/Worlds の `lepinoid/world-sync-config.yaml` で有効にした terrestrial と matintin（runtime の論理名は lv1。第1層）を、Minecraft 1.21.8 用の runtime importer で変換して OCI bundle (`ghcr.io/lepinoid/runtime-world-bundle:<version>-<runtime SHA7>`) として配布する。元の建築用ワールドは変換元として扱う。

bundle の digest と pool fingerprint は `lepinoid/world-versions.yaml` に記録する。`lepinoid/deployment.yaml` の annotation `lepinoid.dev/world-bundle-digest` の変更で runtime Pod が rollout され、world-sync initContainer が `/worlds/<world>` へ展開する。Velocity は同じ fingerprint の runtime に接続させるため、ワールド更新時は proxy も再作成される。

同じ Worlds／runtime 版の bundle が既にある場合は検証して再利用する。import は Anvil 内部の保存時刻も更新するため、公開済みタグへ変換し直したバイト列を上書きしない。

### ワークフローの認証設定

`world-bundle.yml` が runtime importer のソースを取得できるよう、`Lepinoid/lepinoid` のみにアクセスできる読み取り専用の deploy key を作成し、公開鍵を同リポジトリの Deploy keys に書き込み権限なしで登録する。秘密鍵はこの infra リポジトリの Actions secret `LEPINOID_SOURCE_DEPLOY_KEY` に登録する。`Lepinoid/Worlds` の取得には、引き続き同リポジトリの `contents:read` 権限を持つ Actions secret `PAT_TOKEN` を使用する。

### 配布対象ワールドの追加

1. `lepinoid/world-sync-config.yaml` の `config.json` を変更する。
2. runtime に対応ワールドの読み込み設定・機能があることを確認する。
3. `world-bundle.yml` を実行し、新しい digest と fingerprint を配備する。

### ロールバック

`update-world-versions.yml` で過去の runtime bundle を指定するか、Git で以前の digest・fingerprint を揃えて戻す。制作 seed と DB、各台の world-edits PVC は保持する。ワールド構造の異なる版への復元は編集内容との整合性を確認して行う。

### 失敗時の挙動

runtime 用の bundle 検証・展開に失敗した場合は initContainer が失敗し、ゲーム本体を起動しない。digest と import 済みワールドを修正して再配備する。

### 入れ替えが停滞したとき

runtime の StatefulSet `lepinoid-runtime-pool` は `OrderedReady` と `RollingUpdate` で更新する。新しい版の Pod が Ready にならないと後続の入れ替えが止まり、旧版の Pod が残る。Flux の適用が成功していても、この状態は自動では直らない。

#### 見分け方

主条件は、非 Ready の Pod の `controller-revision-hash` が StatefulSet の `updateRevision` と違うまま残っていることとする。`currentRevision` と `updateRevision` の一致だけに頼らない。壊れた版から元の template に完全に戻したあとは両者が一致するが、壊れた Pod は残るため。

確認する項目は次のとおり。

- StatefulSet: `status.currentRevision`、`status.updateRevision`、`status.observedGeneration`、`spec.template` の runtime image と annotation `lepinoid.dev/world-bundle-digest`
- Pod: runtime コンテナの image と annotation、label `controller-revision-hash`、Ready、UID、再起動数

読み取りのコマンド例（対象クラスタの context を指定して実行する）:

```sh
kubectl -n lepinoid get sts lepinoid-runtime-pool \
  -o jsonpath='{.metadata.generation}{"\n"}{.status.observedGeneration}{"\n"}{.status.currentRevision}{"\n"}{.status.updateRevision}{"\n"}{.spec.template.spec.containers[?(@.name=="runtime")].image}{"\n"}{.spec.template.metadata.annotations.lepinoid\.dev/world-bundle-digest}{"\n"}'
kubectl -n lepinoid get pods -l app.kubernetes.io/name=lepinoid-runtime-pool -L controller-revision-hash -o wide
kubectl -n lepinoid get pod <pod名> \
  -o jsonpath='{.metadata.uid}{"\n"}{.metadata.annotations.lepinoid\.dev/world-bundle-digest}{"\n"}{.spec.containers[?(@.name=="runtime")].image}{"\n"}{.status.containerStatuses[?(@.name=="runtime")].ready}{"\n"}{.status.containerStatuses[?(@.name=="runtime")].restartCount}{"\n"}'
```

#### 気づき方

配備の commit が main に入ったあと、Flux の `lepinoid-workloads` の `status.lastAppliedRevision` が目的の commit に届く。そこから 10 分（運用上の目安。実測に基づく閾値ではない）たっても、上の主条件に当たる旧版の Pod が残ったままなら停滞を疑う。

`lepinoid-workloads` は `wait` と `healthChecks` を指定していないため、Flux の適用成功だけでは Pod の Ready を判定できない。

```sh
kubectl -n flux-system get kustomization lepinoid-workloads \
  -o jsonpath='{.status.lastAppliedRevision}{"\n"}'
```

#### 復旧手順

Pod の削除はクラスタへの書き込みになるため、操作の前に承認を得る。

1. 新しい構成が正しいことを確かめる。`lepinoid/deployment.yaml` と `lepinoid/velocity.yaml` の image、`lepinoid.dev/world-bundle-digest`、`lepinoid/world-versions.yaml` が目的の版と一致し、Pod が失敗した原因が直っていることを確認する。確認できなければ削除せず、修正を先に配備する。
2. 削除の直前に、承認を得た Pod の UID と `controller-revision-hash` が承認時と同じで、まだ `updateRevision` と違うことを確かめる。そのうえで対象の旧版 Pod を 1 回だけ通常削除する（`kubectl --context <対象の context> -n lepinoid delete pod <pod名>`）。接続中のプレイヤーは切断されるため、承認時に利用状況も確認する。強制削除（`--force`、`--grace-period=0`）、PVC の削除、繰り返しの削除はしない。PVC `world-edits-lepinoid-runtime-pool-<ordinal>` は world の編集内容を保持するため残す。
3. 削除後、新しい UID の Pod ができ、`controller-revision-hash` が `updateRevision` と一致し、Ready になり、image と digest が目的の値であることを確認する。全台が Ready になったことも確認する。
4. 再び失敗したら、追加で削除しない。Pod の events と `kubectl -n lepinoid logs <pod名> -c runtime --previous` で原因を調べる。initContainer（`world-sync` または `select-presence-credentials`）が失敗しているときは、`-c` にその名前を指定する。

#### 更新方式を変えない理由

2027-01-02 に、dev と同じ Kubernetes v1.35.0 の kind で、テスト用の StatefulSet を使って検証した。要点は次のとおり。

- `Parallel` にしても停滞は防げない。v1.35 の `maxUnavailable` の既定は 1 で、非 Ready の Pod があると更新は止まる。
- `podManagementPolicy` は作成後に変更できない。切り替えには StatefulSet の作り直しが要る。
- Velocity は初回に保持した StatefulSet の UID を照合するため、作り直すと proxy の再初期化が要る。
- `maxUnavailable` を上げると、正常な更新でも複数台が同時に止まることを許す。

壊れた版を元に戻したあとも、壊れた Pod の削除が要る点は Kubernetes 公式の [Forced rollback](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/#forced-rollback) に記載がある。

検証の詳細は [Lepinoid/infra#121](https://github.com/Lepinoid/infra/issues/121) のコメントにまとめている。

詳細なセットアップ手順は [BOOTSTRAP.md](BOOTSTRAP.md) を参照。
