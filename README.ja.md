# MemoPier

**判断、根拠、やり残した作業を次のコーディングエージェントへ引き継ぐ。** MemoPier は、Mac 上の Claude Code、Codex、Antigravity 間でプロジェクトメモリとセッションの引き継ぎを共有します。SQLite とローカルの Model Context Protocol (MCP) サーバーで動作します。

[![スタンドアロンチェック](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml)
[![MIT ライセンス](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 以降](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · 日本語 · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![MemoPier が 3 つのコーディングエージェントをローカルのプロジェクトメモリと作業ノートに接続する様子](docs/assets/memopier-hero.jpg)

[デモを実行](#デモを実行) · [プロジェクトを接続](#プロジェクトを接続) · [エージェント対応](#エージェント対応) · [プライバシーと復旧](#プライバシーと復旧)

## 2 部構成の引き継ぎ

メインのテストスイートがデータベースマイグレーションをスキップするリリースを想像してください。次のエージェントには、寿命の異なる 2 種類の情報が必要です。

| 残すべき情報 | 保管場所 | 次のエージェントでの使い方 |
| --- | --- | --- |
| 「リリース前に `make test-db` を実行すること。`BUILD.md` の 1 行目を参照。」 | **プロジェクトメモリ**はバージョン管理された判断とその根拠を保存します。 | `recall` でルールを探し、`expand` で正確なリビジョンを開いて一次情報を確認します。 |
| 「マイグレーション確認は通過。ロールバックテストは未実施。」 | **作業ノート**は直近のセッションの引用付き記録を保持します。 | `pickup` で引き継ぎ内容を取得し、次に検証すべき項目を把握します。 |

エージェントは `remember` を使って気づきを保存し、後から検索できるようにします。起動時のサマリーに入るのは承認済みのリビジョンだけです。承認済みのリビジョンを編集した場合、再びサマリーに表示するには再承認が必要です。

## デモを実行

ソースからビルドするには macOS 14 以降、Swift 6、および `python3` として実行できる Python 3.11 以降が必要です。コンパイル済みの CLI は Python なしで動作します。

```sh
git clone https://github.com/Kilbex/MemoPier.git
cd MemoPier
sh tools/build.sh
.build/release/memopier demo
```

デモはシミュレートされたクライアントから実際のローカル MCP プロセスを起動します。一時プロジェクトを作成してリリース例を一通り実行し、終了時にデータを削除します。コーディングエージェントのインストールやモデルアカウントは不要で、既存の環境設定やトランスクリプトにも一切触れません。

```text
1   Claude Code がプロジェクトルールを保存
2   Antigravity CLI が Claude Code の根拠を確認
3   MemoPier が偽のキーを拒否し、Codex がルールを改訂
4   Codex が Antigravity のサンプル作業ノートを引き継ぐ
5   無関係なフォルダにはツールを一切公開しない
```

詳細な結果を確認するには `.build/release/memopier demo --json` を実行し、サンプルファイルを調べるには `--keep-temp` を追加してください。

## プロジェクトを接続

**1. ローカルツールをインストールする。** MemoPier のチェックアウトからランチャーをインストールし、同梱リソースを検証します。この手順ではエージェントの設定は変更されません。

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
memopier verify-resources
```

**2. 接続内容をプレビューする。** エージェント間で共有したいプロジェクトへ移動します。以下の例では Claude Code と Codex を選んでいます。環境に合わせて `--agents` を調整してください。

```sh
cd /path/to/your/project
memopier init --agents claude-code,codex --dry-run
```

確認が必要なプレビューでは終了コード `2` が返るのが正常です。プロジェクト境界、ユーザー全体の設定への変更案、インポート設定、作業ノートの選択内容を確認してください。モノレポ内の単一ディレクトリを対象にする場合は、両方のコマンドに `--scope folder` を付けます。

**3. 確認した変更を適用する。** 元に戻すためのレシートを保存します。プロジェクトで新しいセッションを開始し、クライアントで対象フックを承認してから接続を確認してください。

```sh
memopier init --agents claude-code,codex
memopier doctor --check-mcp
```

**4. 2 つ目のエージェントから判断を確認する。** 最初のエージェントにファイルと照らし合わせてプロジェクトルールを検証し、根拠付きで保存してもらいます。別のクライアントで同じトピックと正確なリビジョンを尋ね、記載された行を現在のファイルと照合してから利用してください。

作業ノートの自動記録はオプションです。`memopier writer enable` を確認するか、セットアップ時に `--writer` を指定してください。デフォルトのライターはターン終了フックを使用します。[Herdway](https://github.com/Kilbex/Herdway) がライターリースを保持している間、スタンドアロンライターは処理を譲ります。

## エージェント対応

| クライアント | コンテキストの届き方 |
| --- | --- |
| Claude Code | MCP ツールと、サーバー指示文に含まれる承認済みサマリー。 |
| Codex CLI とデスクトップ | ワークスペースにバインドされた MCP ツール。サマリー用に `/hooks` または **Settings → Hooks** でセッション開始フックを確認してください。 |
| Antigravity CLI | MCP が作業フォルダにバインドされます。セッション開始フックでサマリーを提供できます。 |
| Antigravity App | MCP にワークスペースバインディングがない場合でも、ワークスペース対応フックでハイライトを届けられます。オプションの `--app-bridge` で CLI 利用ガイドを追加できます。 |

詳しくは[ホスト設定と制限事項](docs/host-adapters.md)、[サンプルファイル](examples/)、[エージェント API](docs/agent-memory.md) を参照してください。

## プライバシーと復旧

- **ローカル保存。** プロジェクトメモリは Git 共通ディレクトリ配下の SQLite に保存されます（非 Git フォルダでは `.memopier/`）。ワークスペースへのアクセスは端末ローカルのレジストリで制御します。[作業ノート](docs/work-notes.md)には独自の保持期間と除外設定があります。
- **Mac の外に出るデータ。** MemoPier 自体はホスティング型データベースもモデル API も必要としません。ただし、コーディングエージェントが取得した内容をプロバイダーへ送信することがあります。呼び出されたテキストや引き継ぎ内容は信頼できない入力として扱い、機密情報をどちらのストアにも保存しないでください。
- **停止と取り消し。** プロジェクト ID は `memopier project inspect` で確認し、`memopier project disable --project PROJECT_ID` でアクセス権を無効化します。作業ノートの記録と配信を止めるには別途 `memopier worknotes --off` を実行してください。レシートから設定を復元する手順は[復旧と取り消し](docs/connection-recovery.md)を参照してください。

## ローカリゼーション

MemoPier は **英語 (`en`)、簡体字中国語 (`zh-Hans`)、繁体字中国語 (`zh-Hant`)、日本語 (`ja`)、韓国語 (`ko`)、スペイン語 (`es`)、フランス語 (`fr`)、ドイツ語 (`de`)** に対応しています。CLI は既定で `MEMOPIER_LANG`、POSIX ロケール環境変数（`LC_ALL`、`LC_MESSAGES`、`LANG`）、または macOS の言語設定に従います。実行ごとに上書きするには `--lang CODE` を指定してください（例: `memopier demo --lang ja`、`memopier --lang zh-Hans doctor`）。`--json` の出力とエージェント向け MCP ペイロードはロケールを問わずスキーマ互換性を保ちます。翻訳は標準の Apple String Catalog（[Localization/Localizable.xcstrings](Localization/Localizable.xcstrings)）で管理しており、エントリ更新後は `python3 tools/sync-l10n.py` を実行してください。

## 開発

チェックアウト直下で `swift test`、`python3 -B tools/sync-l10n.py --check`、`python3 -B tools/check-hygiene.py` を実行します。オフライン CLI テストや MCP 検証については[コントリビューションガイド](CONTRIBUTING.md)を参照してください。

[はじめに](docs/getting-started.md) · [アーキテクチャ](docs/architecture.md) · [プロジェクトメモリ](docs/project-memory.md) · [エージェントの追加](docs/contributing-agents.md) · [Linux 移植](docs/porting-linux.md) · [セキュリティ](SECURITY.md) · [変更履歴](CHANGELOG.md) · [MIT ライセンス](LICENSE) · [サードパーティ表記](NOTICE)

**関連プロジェクト** · [Herdway](https://github.com/Kilbex/Herdway) は引き継ぎ用のネイティブ Mac インターフェースを提供します。[MCPTare](https://github.com/Kilbex/MCPTare) は MCP ツールスキーマのサイズを測定します。[QuotaPier](https://github.com/Kilbex/QuotaPier) は切り替え前に残りクォータを確認できます。
